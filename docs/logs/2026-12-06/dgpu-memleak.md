# 獨顯 Windows：瀏覽 RAW 時 GPU 專用記憶體持續累積 — 結論

日期：2026-12-06（UTC+8）。機器：Windows 11、RTX 4060 Ti、195 GB RAM。Flutter 3.51.0-1.0.pre-50（585c4cfb06）。

## 現象
瀏覽 Sony ARW（6048×4024，內嵌預覽 1616 px，所以每張都走 ceyx 顯示畫面路徑）時，GPU Dedicated Usage 每張約增加 190 MiB，閒置也不回落，最後顯示卡裝置遺失。Private Bytes 與 GPU Shared 持平，所以只看主記憶體會誤判。有全尺寸預覽的 DNG 和 JPEG 不走這條路徑，不會增加。

## 根因
- 原本設計的釋放機制只靠作業系統低記憶體事件。在 195 GB 的機器上，這個事件要可用實體記憶體低於 64 MB 才觸發，而且看不到 GPU 記憶體，所以從未啟動。
- 實際佔住記憶體的是 Flutter Windows 引擎：每收到一個新的 DXGI 共享貼圖控制代碼，就開一個 ANGLE pbuffer，取消註冊後約 2 張畫面的 GPU 記憶體不歸還（Flutter `external_texture_d3d.cc:84-109`）。
- 排除 ceyx：探針測得原生畫面同時只存在 4–5 個、Halide 記憶體塊持平、Vulkan heap 與 DXGI CurrentUsage 都持平。每個畫面多做 3 次不交給引擎的「建立→匯入→銷毀」，每張增量也不變。

## 修正（分支 `fix/dgpu-surface-leak`，兩個 repo 都未推送）
| Repo | Commit | 內容 |
|---|---|---|
| ceyx | `3a8bbba1` | 顯示畫面重複使用：照片放得進現有畫面時，保留同一張貼圖與控制代碼，只在需要更大時才重建（主修正） |
| halcyon | `95303c7` | 顯示範圍改用固定一組畫面：照片離開時把畫面交給下一張，只在重設或關閉時釋放 |
| ceyx | `fa0d2dee`、`5bbbbdd3` | Halide Vulkan 記憶體池：記憶體塊一變空就銷毀，解碼佇列清空時全部釋放（次要缺陷） |
| ceyx | `b17667fc` | 釋放 D3D11 貼圖後執行 ClearState＋Flush（符合 Microsoft 文件；單獨使用不能解決本問題） |
| ceyx | `05434977`、`8ca77dd7` | 四個平台刪除只擠出記憶體、其實不釋放的冷頁面移交 |
| halcyon | `08deb96` | 四個平台刪除作業系統記憶體壓力觸發點；刪除只會往上調的圖片快取上限 |
| halcyon | `7c60d9a` | 照片在顯示畫面備妥前就離開時，跳過已失效的解碼 |
| halcyon | `12079e7` | `.gitignore` 加入 `/scratch/` |

## 實測（ARW，每 0.2 秒切換一張，typeperf 每秒記錄）
| 建置 | GPU Dedicated |
|---|---|
| 1.0.22（修改前） | 0.86 GB → 37 GB，約 40 秒內，閒置不回落 |
| 只含 Flush | 0.95 GB → 135 GB，約 900 步，約 150 MB/步 |
| 含全部修正（`3a8bbba1` + `95303c7`） | 22 步：0.65 GB → 約 3.3 GB 後停在約 2.9 GB。顯示畫面只建立 4 次、放大 6 次（控制代碼共 10 個）。使用者手動瀏覽確認不再累積 |

其他驗證：Halide 測試 `test_vulkan_block_release` 執行 3 項、失敗 0；`flutter analyze lib test` 在 halcyon 與 ceyx/plugin 都 RC=0；`display_surface_band_test.dart` 通過；`flutter build windows --release` RC=0。

## 未完成與已知限制
- 完整測試套件沒有跑完：`scripts/run_tests.py` 停在 `gen_file_associations --check`（這台電腦 `core.autocrlf=true`，磁碟上是 CRLF）。`flutter test` 有兩個測試在清理暫存資料夾時出現 errno 32：`sidebar_test.dart` TC-374、`app_state_native_reclaim_test.dart`。修改前的基準也會失敗（2 次中 1 次）。
- macOS（Metal）的重複使用路徑沒有編譯驗證。
- 重複使用的畫面在切換時，可能有一格顯示新照片寫到一半的內容。
- 每個畫面第一次會先建 1×1 再放大，引擎會多留一份。最多 4 個畫面，總量固定。
- 保留的固定上限（使用者裁決）：圖片快取 423 MiB、已編碼圖片資料快取 256/384/512 MiB。
- 待決：ARW 高光變紫（白點值取自 LibRaw `color.maximum`，沒有使用 15360）；resize 時舊控制代碼先關閉才 Refresh；`--list-gpus` 裡 RTX 4060 Ti 出現兩次；「停止 5 秒才回收」裡的 Halide 回收一行已經多餘。
