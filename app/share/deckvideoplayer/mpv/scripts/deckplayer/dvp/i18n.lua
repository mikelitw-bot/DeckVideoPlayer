-- Interface language. The code keeps its English strings; text is translated
-- where it is measured and drawn (dvp/ui.lua), so upstream changes merge
-- without conflicts and an untranslated string simply shows in English.
--
-- A dictionary has `strings` (exact text) and `patterns` ({lua pattern,
-- replacement}; "%1".."%9" take the captures, translated in turn). Text
-- joined with " · " is translated part by part.

local M = {}

local CJK_FONT = "Noto Sans CJK TC"   -- part of SteamOS (host fonts)
-- libass sizes a font by its line height, which is taller in Noto CJK than
-- in Inter: CJK runs are enlarged to match the Latin text around them.
local CJK_SCALE = 1.12

local dict
local cache, cached = {}, 0
local CACHE_MAX = 4000

local function translate(s, depth)
    local hit = dict.strings[s]
    if hit then return hit end
    if depth > 3 or not s:find("%a") then return s end
    for _, p in ipairs(dict.patterns) do
        local c = {s:match(p[1])}
        if #c > 0 then
            return (p[2]:gsub("%%(%d)", function(i)
                return translate(c[tonumber(i)] or "", depth + 1)
            end))
        end
    end
    if s:find(" · ", 1, true) then
        local parts, from = {}, 1
        while true do
            local a, b = s:find(" · ", from, true)
            parts[#parts + 1] = translate(s:sub(from, a and a - 1), depth + 1)
            if not a then break end
            from = b + 1
        end
        return table.concat(parts, " · ")
    end
    return s
end

-- The string in the interface language (unchanged when there is none).
function M.tr(s)
    if not dict or type(s) ~= "string" or s == "" then return s end
    local out = cache[s]
    if not out then
        out = translate(s, 1)
        if cached >= CACHE_MAX then cache, cached = {}, 0 end
        cache[s], cached = out, cached + 1
    end
    return out
end

-- Wraps each run of CJK characters (U+3000 and up) in the CJK font, so
-- they get Traditional Chinese glyph shapes whatever fontconfig would pick.
-- `s` is already ASS-escaped; `font` and `size` are the surrounding ones.
function M.ass_fonts(s, font, size)
    if not dict then return s end
    return (s:gsub("[\227-\239][\128-\191][\128-\191][\227-\239\128-\191]*", function(run)
        return string.format("{\\fn%s\\fs%.1f}%s{\\fn%s\\fs%g}", CJK_FONT, size * CJK_SCALE, run, font, size)
    end))
end

-- language: "zh-tw" or "en".
function M.use(language)
    cache, cached = {}, 0
    dict = language == "zh-tw" and require("dvp.zh_tw") or nil
end

function M.configure(cfg, ui)
    M.use(cfg.interface.language)
    ui.tr, ui.ass_fonts = M.tr, M.ass_fonts
    if dict then mp.set_property("sub-font", CJK_FONT) end
end

return M
