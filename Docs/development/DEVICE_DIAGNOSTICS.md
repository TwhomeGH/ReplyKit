# 設備資訊：來源管線、網路流量與報告單位

## 兩種來源的共同入口

設備資訊的 Video Pipeline／Audio Pipeline 卡片讀取 `StreamDiagnosticsModel`，同時支援 ReplayKit 與 ScreenCaptureKit。

- ReplayKit：擴展每五秒透過 Socket 傳送 `StreamDiagnosticsSnapshot`。
- ScreenCaptureKit：每五秒直接更新同一模型；推流與本地可控錄製共用 Mixer 探針，推流停止而錄製繼續時仍回報。
- 系統直接錄製（SCRecordingOutput）未經 Mixer，不提供這組 Mixer 指標。畫面可能保留前次擷取的最後快照，應查看取樣狀態與時間。
- ReplayKit 原本的來源、丟幀、佇列等詳細資料保留在「ReplayKit 影片／音訊進階診斷」，不能當作 ScreenCaptureKit 的資料。

### 可選快照欄位

| 欄位 | 意義 |
| --- | --- |
| `mixerVideoFrames` | Mixer 已交付影格累計，編碼前 |
| `mixerAudioBuffers` | 混音 PCM buffer 累計，不是 AAC 封包 |
| `mixerAudioFrames` | PCM sample frames 累計，不乘聲道數 |
| `sampledUptime` | 同一 session 的單調時鐘取樣秒數 |
| `encoding` | 可選 RTMPEncodingDiagnostics，實際壓縮格式與輸出活動 |
| `encoderHealth` | VT 狀態與 pending frames；舊端為 nil |
| `encoderPressure` | 送交／回呼／交付、VT pending、編碼前佇列與延遲的組合判讀；舊端為 nil |
| `encoderInput` | 編碼前原始影格佇列；與 VT pending、RTMP 待送 bytes 不同 |
| `audioTracks[].inputFormat` | 單一音軌在 Mixer 前的來源格式（含取樣率、聲道、聲道排列） |
| `audioTracks[].outputFormat` | 該軌經 AVAudioConverter 後交付 Mixer 的格式；不是最終 AAC |

`schemaVersion` 維持 1，舊端未提供時解碼為 nil。速率使用相鄰快照差分，每來源最多 60 筆。首次取樣、session 改變、計數倒退、間隔超過 15 秒均不推算速率；缺值不補零。停止後保留最後資料，不繼續追加假樣本。

`encoderPressure` 的 `outstandingSubmissions`／`undeliveredCallbacks` 是事件累計差值，跨編碼器 session 重建可能被放大；目前積壓以 `pendingFrames`、`queued` 與 `oldestAgeSeconds` 為準，`unavailable` 不可當成零壓力。

影片 FPS 是混合輸出速率；PCM sample frames/s 是交付速率，與格式宣告的取樣率不同。這些都不代表 RTMP 已傳送或伺服器成功解碼。

音訊設備資訊分成三層，不能只看單一「取樣率」：`audioTracks[].inputFormat` 是 App／Mic 各自的來源格式，`audioTracks[].outputFormat` 是該軌轉換後交付 Mixer 的格式，Mixer 輸出格式與 `mixerAudioSampleRate` 則是混合後、AAC 編碼前的格式。ReplayKit 可能出現 App 44.1k、Mic 48k；SCK 目前兩軌多為 48k，但聲道與 Float32／Int16 仍可能不同。

### 實際編碼格式入口

Mixer 的 BGRA 是編碼前 RGB 像素排列，其格式不區分 YUV Full／Video，YCbCr matrix 對這個 RGB buffer 不適用。缺少 primaries／transfer 附件時保留「未提供」，不能推定為 BT.709 或 HDR，也不能推斷編碼後的色彩範圍。

使用 `await stream.encodingDiagnostics()` 取得值型別快照。底層從壓縮樣本更新，不以設定值或文字日誌代替。首次樣本與格式改變時讀取格式附件；後續只更新計數與最近輸出時間，不保留媒體 buffer。

影片提供 codec、寬高、可選色彩附件／Full Range；H.264 有 avcC 時顯示如 `avc1.64002A` 的實際設定識別碼。音訊提供 codec、Hz、聲道與每封包 sample frames。沒有附件保留未知，不能推定 BT.709。

session 為 RTMPStream 實例，generation 為發布工作世代。重連、停止、重建管線時清空；格式 revision 只是觀測到的格式變更次數，不是硬體編碼器 session ID。格式未變也持續更新最近輸出時間，兩個時間在設備頁分開顯示。

影片樣本／音訊 packet 與 payload bytes 在 RTMP 封裝前計數，不表示已入列或送達。停止後 App 保留最後快照，欄位標示「取樣時」狀態。系統直接錄製／純本地 Mixer 沒有 RTMP 快照，仍為 nil。

依賴底層 revision `7ce4304bed640df2335b312f449405b5f1d4e254`；使用者於 2026-10-20 確認底層前置工作完成，主 App 已鎖定此版本。App CI 與實機驗收進度統一記錄於 [主待辦](../../TODO.md)。

## 網路介面流量

設備頁沿用每秒前景取樣，讀取活動 `en*`／`pdp_ip*` 的 AF_LINK 位元組計數，分別顯示上行、下行的 Mbps 與容量／秒。

- 包含同一介面上其他 App 的流量，不能當作本 App 或推流獨占量。
- 不是網速測試；活動介面也不一定是 RTMP 使用的路由。
- 不加總 VPN／虛擬通道，避免與實體介面重複計算。
- 回前景重設基準；首次、介面消失重現、計數重設／回繞顯示等待取樣。
- 讀取失敗顯示錯誤，不把未知值顯示為零。頁面不可見時停止取樣。

## MetricKit 容量顯示

報告列表摘要與詳細頁預設自動換算容量；詳細頁可以切回原始單位。十進位 KB／MB／GB／TB 以 1,000 為進位，原報告的 KiB／MiB／GiB／TiB 先按 1,024 換算。時間、次數、未知單位維持原文，分享 JSON 不變。

## 系統壓力與主執行緒

`[IdleResources]` 週期摘要包含：

| 欄位 | 意義 |
| --- | --- |
| `thermal` | `ProcessInfo.thermalState`；`serious`／`critical` 代表熱降頻風險 |
| `lowPower` | 低耗電模式；會影響背景工作與 GPU 排程 |
| `load` | 系統 1/5/15 分鐘 load average，不是 CPU 百分比 |
| `avail` | 距 jetsam 上限的可用記憶體 |

`MainThreadWatchdog` 每秒在主執行緒打一次心跳；若下一次 tick 延遲 ≥2 秒且 ≤30 秒，記 `[MainThread] event=stall gap=... app=...`。超過 30 秒可能是 App 背景暫停，不視為 stall。

`RecordingSegmentTiming` 的 `append` 另外提供：

```text
over50ms / over100ms / over500ms
```

`maxMs` 只能看到一次最長卡頓；`over100ms`／`over500ms` 才能看出卡頓是否持續。`append` 變慢但 `poolExhausted=0` 時，應先查 writer／磁碟／media engine，而不是 capture pool。

## App 與 mic 基準差

`[CaptureAudioPipeline]` 的 `interTrack` 直接比較 track 0（app）與 track 1（mic）：

```text
interTrack{firstPTSDelta=0.111945 contentDelta=-0.110000 lastEndDelta=-0.001944}
```

- `firstPTSDelta = mic.firstPTS - app.firstPTS`；正值代表 mic 起點較晚。
- `contentDelta = mic.contentSeconds - app.contentSeconds`；不是口型偏移。
- `lastEndDelta` 是兩軌最後結束 PTS 差。
- 若 `firstPTSDelta` 明顯大於 0，但 `alignDrop/Insert/Fire` 都是 0，代表兩軌仍各自沿用自己的基準，不能當成已對齊。
- `[CaptureAudioSettings]` 一併記錄 `mainTrack`、`outputFormatTrack`、`aec`、`aecReference`；`aec=false` 時不要期待物理回音被消除。

## 驗收

- 兩種來源分別推流，確認同一組卡片收到新 session 的速率。
- ScreenCaptureKit 本地可控錄製、推流失敗後繼續錄製仍更新 Mixer；停止後不追加資料。
- 切出設備頁、回前景、切換 Wi-Fi／行動網路，首次無速率，下一筆才顯示差分。
- MetricKit 的 `117404 kB` 顯示 `117.40 MB`，切回原始單位仍為 `117404 kB`。
- Windows 可驗證純資料邏輯與 Swift 語法；Apple framework 型別檢查與實機取樣需由 Xcode CI／裝置驗收。
