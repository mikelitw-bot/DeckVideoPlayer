# Fork 設計：繁中介面、中文字幕、WebDAV

## 目的
在自己的 Steam Deck 上看 WebDAV 裡的影片：繁中介面、中文字幕可讀、10-bit 硬解（沿用上游的 VA-API）。

## 做法比較
| 做法 | 取捨 | 結果 |
|---|---|---|
| A. fork Deck Video Player | Deck 手把介面現成；WebDAV、繁中要自己加並跟上游合併 | **已選** |
| B. 裝 Kodi | 內建 WebDAV、繁中；介面複雜，硬解與字型要手動設 | 未選 |
| C. zeclorn/deckplayer、arsikey-dev/deck-player | 輕巧但沒有網路來源 | 未選 |

## 決定
- WebDAV：一台伺服器，寫在 `config.ini` 的 `[webdav]`（url、username、password、name）。
  PROPFIND depth 1 列目錄；播放用 Basic header（不放網址）；續看、已看存本機；同資料夾字幕自動掛上。
- 繁中：`dvp/zh_tw.lua` 字典，在繪字時翻譯（上游字串不動，合併不衝突）。`[interface] language = zh-tw|en`。
- 字型：中文用 SteamOS 內建 Noto Sans CJK TC；字幕 `sub-font` 同。非 UTF-8 字幕靠上游已內建的 uchardet。

## 不做
多台 WebDAV、Digest 驗證、刪除遠端檔案、WebDAV 影片的 ffprobe 詳細資訊（密碼會出現在行程參數）。

## 完成標準
`tests/run.sh` 全過；Deck 上裝好，桌面與 Steam 收藏庫有圖；10-bit HEVC 硬解、WebDAV 播放、Big5 字幕實測通過。
