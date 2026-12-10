-- A WebDAV server as a library source: the address and account come from
-- config.ini ([webdav]), folders are listed with PROPFIND (depth 1) through
-- dvp/http.lua, videos play over plain HTTP(S) with a Basic authorization
-- header (never in the URL). Progress, watched marks and "Recently played"
-- are kept locally in resume.json, like DLNA.
--
-- Same interface as dvp/dlna.lua (dvp/servers.lua), including download_info
-- for dvp/downloads.lua. Subtitle files next to a video are added to it.

local msg = require "mp.msg"
local util = require "dvp.util"
local http = require "dvp.http"
local Resume = require "dvp.resume"
local library = require "dvp.library"
local Dlna = require "dvp.dlna"

local M = {}
M.__index = M

M.ID = "webdav"
M.NAME = "WebDAV"
M.LOCAL_STATE = true

local MACHINE = "main"               -- one server (config.ini)
local LIST_MAX = 8 * 1024 * 1024     -- bytes of one PROPFIND answer
local LIST_TIMEOUT = 20              -- s
local SYNC_TIMEOUT = 8               -- s; the on_load hook waits for this

local PROPFIND_BODY = '<?xml version="1.0" encoding="utf-8"?>'
    .. '<d:propfind xmlns:d="DAV:"><d:prop>'
    .. '<d:resourcetype/><d:getcontentlength/><d:getlastmodified/>'
    .. '</d:prop></d:propfind>'

---------------------------------------------------------------------------
-- Pure helpers (unit-tested)
---------------------------------------------------------------------------

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

function M.base64(s)
    local out = {}
    for i = 1, #s, 3 do
        local a, b, c = s:byte(i, i + 2)
        local n = a * 65536 + (b or 0) * 256 + (c or 0)
        for j = 1, 4 do
            local idx = math.floor(n / 64 ^ (4 - j)) % 64 + 1
            local pad = (j == 3 and not b) or (j == 4 and not c)
            out[#out + 1] = pad and "=" or B64:sub(idx, idx)
        end
    end
    return table.concat(out)
end

function M.decode(s)
    return (tostring(s):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

-- A path with every segment percent-encoded the same way, whatever the
-- server did (some leave spaces or CJK as they are).
function M.encode_path(path)
    return (M.decode(path):gsub("[^%w%-%._~/]", function(c) return string.format("%%%02X", c:byte()) end))
end

local function with_slash(p)
    return p:sub(-1) == "/" and p or (p .. "/")
end

-- config.ini's url -> {origin = "https://host:port", path = "/dir/"}, or nil.
-- A user name or password inside the URL is not accepted.
function M.parse_base(url)
    url = util.trim(tostring(url or ""))
    local scheme, authority, path = url:match("^(%a+)://([^/?#]+)([^?#]*)$")
    if not scheme then return nil end
    scheme = scheme:lower()
    if (scheme ~= "http" and scheme ~= "https") or authority:find("@", 1, true) then return nil end
    return {origin = scheme .. "://" .. authority, path = with_slash(M.encode_path(path == "" and "/" or path))}
end

local MONTHS = {Jan = 1, Feb = 2, Mar = 3, Apr = 4, May = 5, Jun = 6,
                Jul = 7, Aug = 8, Sep = 9, Oct = 10, Nov = 11, Dec = 12}

-- "Tue, 15 Nov 1994 12:45:26 GMT" -> seconds (only used for sorting), or nil.
function M.parse_date(s)
    local d, mon, y, h, mi, sec = tostring(s or ""):match("(%d+) (%a%a%a) (%d%d%d%d) (%d+):(%d+):(%d+)")
    if not d or not MONTHS[mon] then return nil end
    return os.time({year = tonumber(y), month = MONTHS[mon], day = tonumber(d),
                    hour = tonumber(h), min = tonumber(mi), sec = tonumber(sec)})
end

-- The multistatus answer for `folder` (an encoded path ending in "/") ->
-- {{name, path, is_dir, size, mtime}, ...}: its direct children only (the
-- folder itself and anything outside it are left out), or nil when the
-- text is not a multistatus answer.
function M.parse_propfind(xml, folder)
    xml = tostring(xml or ""):gsub("<(/?)[%w_%-]+:", "<%1")
    if not xml:find("<multistatus", 1, true) then return nil end
    local out, seen = {}, {}
    local want = M.decode(folder)
    for block in xml:gmatch("<response[%s>](.-)</response>") do
        block = "<response>" .. block
        local href = Dlna.element_text(block, "href")
        if href then
            -- Some servers answer with a full URL: only its path counts.
            href = href:gsub("^%a+://[^/]*", "")
            local is_dir = block:find("<collection[%s/>]") ~= nil
            local clear = M.decode(href):gsub("/+$", "")
            local parent, name = clear:match("^(.*/)([^/]+)$")
            if parent == want and name ~= "." and name ~= ".." then
                local path = M.encode_path(clear) .. (is_dir and "/" or "")
                if not seen[path] then
                    seen[path] = true
                    out[#out + 1] = {name = name, path = path, is_dir = is_dir,
                                     size = tonumber(Dlna.element_text(block, "getcontentlength")),
                                     mtime = M.parse_date(Dlna.element_text(block, "getlastmodified"))}
                end
            end
        end
    end
    return out
end

-- The folder an item is in ("/a/b/c.mkv" -> "/a/b/").
function M.parent_of(path)
    return path:match("^(.*/)[^/]+/?$") or "/"
end

function M.recent_key(item)
    if not item or item.machine ~= MACHINE or not item.key or item.key:sub(1, 1) ~= "/" then return nil end
    return "webdav://" .. MACHINE .. item.key
end

function M.parse_recent_key(path)
    local key = tostring(path or ""):match("^webdav://" .. MACHINE .. "(/.+)$")
    if key then return MACHINE, key end
    return nil
end

function M.recent_ref(id, key)
    return {backend = M.ID, machine = id, key = key, rating_key = key}
end

---------------------------------------------------------------------------
-- Instance
---------------------------------------------------------------------------

-- cfg: the whole config; opts: resume (local progress).
function M.new(cfg, opts)
    local self = setmetatable({}, M)
    local w = cfg.webdav
    self.cfg = cfg
    self.resume = opts and opts.resume
    self.base = M.parse_base(w.url)
    if w.url ~= "" and not self.base then
        msg.warn("config.ini: [webdav] url must look like https://host:port/folder/ (no user name inside)")
    end
    self.name = w.name ~= "" and w.name or M.NAME
    if w.username ~= "" or w.password ~= "" then
        self.auth = "Basic " .. M.base64(w.username .. ":" .. w.password)
    end
    self.items = {}     -- media URL -> item (for the playback hooks)
    self.folders = {}   -- folder path -> its last listing
    return self
end

function M:servers()
    return self.base and {{id = MACHINE, name = self.name}} or {}
end

function M:server(id)
    return self:servers()[id == MACHINE and 1 or 0]
end

function M:signed_in()
    return self.base ~= nil
end

function M:sources()
    if not self.base then return {} end
    return {{name = self.name, path = "webdav://" .. MACHINE .. "/", kind = M.ID,
             server = {backend = M.ID, machine = MACHINE, key = self.base.path, kind = "container"}}}
end

function M:url(path)
    return self.base.origin .. path
end

function M:headers(extra)
    local h = extra or {}
    h.Authorization = self.auth
    return h
end

function M:connect(_, cb)
    if not self.base then return cb(nil, "No WebDAV server in config.ini") end
    cb({url = self.base.origin, kind = "local"})
end

function M:forget_session() end

function M:forget_token() end

local function propfind_request(self, folder, timeout)
    return {url = self:url(folder), method = "PROPFIND", tag = "webdav", timeout = timeout,
            max_size = LIST_MAX, content_type = 'application/xml; charset="utf-8"',
            headers = self:headers({Depth = "1"}), raw_body = PROPFIND_BODY}
end

local function answer(self, folder, code, body)
    if code == 401 or code == 403 then return nil, "WebDAV sign-in failed (check config.ini)" end
    if code == 404 then return nil, "This folder is no longer on the server" end
    if code ~= 207 or type(body) ~= "string" then
        return nil, code and ("WebDAV server error " .. code) or body
    end
    local items = M.parse_propfind(body, folder)
    if not items then return nil, "The server did not answer as a WebDAV server" end
    self.folders[folder] = items
    return items
end

-- cb(items or nil, err) for one folder.
function M:fetch(folder, cb)
    if not self.base then return cb(nil, "No WebDAV server in config.ini") end
    http.request(propfind_request(self, folder, LIST_TIMEOUT), function(code, body)
        cb(answer(self, folder, code, body))
    end)
end

function M:state_of(item)
    local e = self.resume and self.resume:get(M.recent_key(item) or "")
    if not e then return nil end
    return {pos = e.pos, duration = e.duration, watched = e.watched}
end

-- Browser entries of a listing: folders and video files.
function M:entries_from(folder, items)
    local out = {}
    local clean = self.cfg.interface.clean_names
    for _, it in ipairs(items) do
        local hidden = it.name:sub(1, 1) == "." and not self.cfg.library.show_hidden
        if not hidden and it.is_dir then
            local l = library.display_name(it.name, true, clean)
            out[#out + 1] = {label = l, name = l, is_dir = true, mtime = it.mtime,
                             path = "webdav://" .. MACHINE .. it.path,
                             server = {backend = M.ID, machine = MACHINE, key = it.path, kind = "container"}}
        elseif not hidden and library.is_video(it.name, self.cfg) then
            local l = library.display_name(it.name, false, clean)
            local url = self:url(it.path)
            local item = {backend = M.ID, machine = MACHINE, key = it.path, rating_key = it.path,
                          kind = "movie", title = l, name = util.strip_extension(it.name), file = it.name,
                          url = url, size = it.size, parent = folder}
            self.items[url] = item
            out[#out + 1] = {label = l, name = it.name, sort_name = l, is_dir = false, path = url,
                             size = it.size, mtime = it.mtime, server = item, state = self:state_of(item)}
        end
    end
    return out
end

function M:list(loc, cb)
    self:fetch(loc.key, function(items, err)
        if not items then return cb(nil, err) end
        cb(self:entries_from(loc.key, items))
    end)
end

-- Subtitle files next to an item: {{url, title, lang}, ...}.
function M:subtitles_of(item, items)
    local names, by_name = {}, {}
    for _, it in ipairs(items or {}) do
        if not it.is_dir then
            names[#names + 1] = it.name
            by_name[it.name] = it.path
        end
    end
    local out = {}
    local base = util.strip_extension(item.file)
    for _, n in ipairs(library.sidecar_subtitles(item.file, names)) do
        -- "Film.zh-TW.srt" -> "zh-TW"
        local lang = util.strip_extension(n):sub(#base + 2):match("^([%a][%a%-_]*)")
        out[#out + 1] = {url = self:url(by_name[n]), title = n, lang = lang or ""}
    end
    return out
end

function M:item_for(path)
    return path and self.items[path] or nil
end

-- Before playback (on_load hook): the local position, and the folder's
-- subtitle files (listed now if the folder wasn't).
function M:prepare(item)
    local state = self:state_of(item) or {}
    local pos = state.pos
    if pos and Resume.is_finished(pos, state.duration or 0) then pos = nil end
    local items = self.folders[item.parent]
    if not items then
        local code, body = http.request_sync(propfind_request(self, item.parent, SYNC_TIMEOUT))
        items = answer(self, item.parent, code, body)
        if not items and not code then return {ok = false, unreachable = true, pos = pos, subs = {}} end
    end
    return {ok = true, pos = pos, subs = self:subtitles_of(item, items)}
end

function M:header_fields()
    return self.auth and ("Authorization: " .. self.auth) or ""
end

-- Progress is saved locally by main.lua (resume.json, under recent_key).
function M:report() end

function M:set_watched(item, watched, cb)
    local key = M.recent_key(item)
    if key and self.resume then
        if watched then self.resume:mark_watched(key) else self.resume:mark_unwatched(key) end
        self.resume:flush()
    end
    if cb then cb(key ~= nil) end
end

function M:describe(path)
    if not self.items[path] then return nil end
    return self.name == M.NAME and M.NAME or (M.NAME .. " · " .. self.name)
end

-- Bytes [from, to] of a video to `file` (OpenSubtitles hash). cb(ok).
function M:fetch_range(path, from, to, file, cb)
    if not self.items[path] then return cb(false) end
    http.request({url = path, headers = self:headers({Range = string.format("bytes=%d-%d", from, to)}),
                  output = file, tag = "webdav", timeout = 20, max_size = to - from + 1},
                 function(code) cb(code == 206) end)
end

-- The Video info panel: what the listing knows (ffprobe would need the
-- password on its command line).
function M:video_info(ref, cb)
    local name = ref.file or M.decode(ref.key):match("([^/]+)$")
    cb({file = {name = name, size = ref.size, source = "WebDAV · " .. self.name}, audio = {}, subs = {}})
end

-- cb(entry or nil, err, gone) for one video, from a fresh folder listing.
function M:find(key, cb)
    local folder = M.parent_of(key)
    self:fetch(folder, function(items, err)
        if not items then return cb(nil, err) end
        local entries = self:entries_from(folder, items)
        library.sort_entries(entries, "name")
        for i, e in ipairs(entries) do
            if not e.is_dir and e.server.key == key then return cb(e, nil, false, entries, i) end
        end
        cb(nil, "This video is no longer on the server", true)
    end)
end

function M:download_info(item, cb)
    self:find(item.key, function(entry, err, gone)
        if not entry then return cb(nil, err or "Can't reach the WebDAV server", gone == true) end
        local it = entry.server
        local subs = {}
        for _, s in ipairs(self:subtitles_of(it, self.folders[it.parent])) do
            subs[#subs + 1] = {url = s.url, title = s.title, lang = s.lang,
                               ext = util.extension(s.title)}
        end
        cb({url = it.url, size = it.size, file = it.file, subs = subs, headers = self:headers({}),
            follow = false})
    end)
end

-- A video in "Recently played" ready to play, and (`siblings`) the videos
-- after it in its folder. cb(entry, paths or nil, err).
function M:resolve(_, key, siblings, cb)
    self:find(key, function(entry, err, _, entries, index)
        if not entry then return cb(nil, nil, err) end
        local paths = {entry.path}
        if siblings then
            for i = index + 1, #entries do
                if not entries[i].is_dir then paths[#paths + 1] = entries[i].path end
            end
        end
        cb(entry, paths)
    end)
end

return M
