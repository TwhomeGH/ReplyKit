# 影片尺寸設計：AD / OD

本文整理 ReplyKit 影片尺寸設定的語意，避免把 GPU 中間處理尺寸誤當成最終輸出解析度。

## 欄位語意

| App Group / Socket 欄位 | Extension 狀態 | 用途 |
| --- | --- | --- |
| `dstW` / `dstH` | `ADWidth` / `ADHeight` | GPU 旋轉/縮放的中間處理尺寸 |
| `odstW` / `odstH` | `ODWidth` / `ODHeight` | 明確指定的最終畫布；政策未固定時才作為 encoder 輸出 |
| `streamFramePolicy` | `streamFramePolicy` | 輸出畫布政策（`standard`／`standardFill`／`native`） |

`dstW` / `dstH` 可以依照 ReplayKit 原始畫面比例或裝置特性設成非標準 16:9。  
`odstW` / `odstH` 才是 RTMP metadata、VideoToolbox encoder 與最終輸出影片應該呈現的尺寸。

## 套用規則

### Encoder

ReplayKit 與 ScreenCaptureKit 的 encoder `videoSize` 都使用同一份 `CaptureStreamGeometry`，不再各自判斷：

1. `StreamFramePolicy` 的固定畫布優先；`standard`／`standardFill` 為 1920×1080。
2. 沒有固定畫布時，才使用成對有效的 OD。
3. AD 只作 GPU 中間處理，**不再 fallback 成 encoder 輸出**。
4. OD 或 AD 都必須寬高成對有效，不可混用 `ODWidth + ADHeight` 或 `ADWidth + ODHeight`。

### GPU Rotator

GPU rotator 同時接收兩組尺寸：

- `dstWW` / `dstHH`：GPU 中間處理尺寸，來源是 AD。
- `OutWW` / `OutHH`：最終畫布尺寸，來源是 `CaptureStreamGeometry.encoderSize`。

runtime 更新時必須同時刷新 AD 與 OD，避免 encoder 已經切到新畫布，但 rotator 還停在舊處理尺寸。

## Runtime 同步

`OutW` 與 `OutH` 是兩個獨立 Darwin Notification，但 Extension 端不能只更新單一軸。

資料來源依模式分開：

- socket bridge 啟用時，初始握手的完整 RTMP batch 會由 `applyRTMP()` 統一寫入 `RPConfig.shared.state`；事件處理器只讀 `RPConfig`，不再額外向主 App 發 `requestRTMP` 或 `requestSet`。
- App Group 可用且未啟用 socket bridge 時，才從 `SharedDefaults.group` 讀取尺寸並寫回 `RPConfig`。

取得最新 `RPConfig` 後再原子套用：

- 更新 `ADWidth` / `ADHeight`
- 更新 `ODWidth` / `ODHeight`
- 以 `CaptureStreamGeometry` 解析最終畫布
- 更新 encoder `videoSize`
- 更新 rotator 的中間尺寸與輸出畫布

這樣可以避免 `OutW` 先到、`OutH` 後到時產生 `(新寬度, 舊高度)` 的暫態解析度。

## 開播初始化順序

開播時的正常尺寸資料流是：

1. `broadcastStarted` 建立 socket 並請求 RTMP batch。
2. `SocketClient.applyRTMP()` 將 `dstW` / `dstH` / `odstW` / `odstH` 寫入 `RPConfig.shared.state`。
3. `configureVideo_init()` 在 publish 前用 `CaptureStreamGeometry` 套用 encoder `videoSize`。
4. 第一幀到來時，只用 `needsReplayKitDimensionReport` 回報 ReplayKit 原始尺寸，不重新套用 encoder。

注意：`applyRTMP()` 不應送出 `VideoReconfig`。開播前設定已經完整同步並在 `configureVideo_init()` 套用；若第一幀路徑再重配，就可能把 AD `1552x1080` 反餵成 `1080x1552` 覆蓋正確的 OD `1920x1080`。

`VideoReconfig` 只保留給開播後明確需要重配 encoder 的事件。即使 runtime 重配，也必須沿用 OD 優先規則。

## Preset 對照

| Preset | GPU 處理尺寸 (`dstW` / `dstH`) | 畫布/encoder 輸出尺寸 (`odstW` / `odstH`) |
| --- | --- | --- |
| 720p 16:9 | 1034 x 720 | 1280 x 720 |
| 1080p 16:9 | 1552 x 1080 | 1920 x 1080 |

例如 `1080p 16:9` preset 使用 `1552x1080` 做 GPU 中間處理，但輸出的 RTMP metadata 與影片解析度必須是 `1920x1080`。如果分析工具看到 `1080x1552`，通常代表 `dstW` / `dstH` 被錯套到 encoder，並且又被旋轉資訊轉置。

## 共用幾何

`SharedCapture/StreamGeometry.swift` 是 ReplayKit 與 ScreenCaptureKit 共用的尺寸決策：

- `encoderSize`／`overlayCanvas`：最終畫布，優先序為固定政策畫布 → 明確 OD → 旋轉後來源 → fallback。
- `captureBufferSize`：只在 90／270 度時轉置最終畫布；不再影響 encoder 尺寸。
- `intermediateSize`：AD；只保留給 GPU rotator，不由旋轉改寫，也不參與最終輸出。
- `rotation`：0／90／180／270，決定 mixer 方向與 capture 轉置；不要再用 `default` 猜測交換。
- `outputSource`：標示輸出是 `policy`／`explicitOutput`／`nativeSource`／`fallback`。
- `fillsCanvas`：`standardFill` 時 GPU 使用 `max` scale 與負 offset 裁切；Metal shader 在 fill 模式會 clamp 邊緣座標，letterbox 才寫黑邊。CPU fallback 只複製輸出範圍內的交集。SCK 仍由 `ScreenStreamVideoRotator` 處理 fill。
- 只改 OD 時，應只更新 encoder／overlay／rotator 輸出，不能改 AD 或 capture；這是後續 `outputOnly` transition 的界線。

## 後端差異

- `BufferCount` 是 RTMP／encoder 層的輸入緩衝；ReplayKit 與 ScreenCaptureKit 都使用，不屬於 GPU 畫布。
- `useBic` 是 ReplayKit GPU rotator 的縮放品質；ScreenCaptureKit 不使用，UI 在 SCK 模式不應顯示為可用。
- `videoScalingMode` 是 ReplayKit encoder 的 HaishinKit `ScalingMode`（Letterbox／Trim／Normal）。ScreenCaptureKit 由 `StreamFramePolicy` 與 compositor 決定畫面填充，encoder 固定使用 Normal，避免二次 letterbox。
- E-RTMP 與低延遲都是 RTMPConnection／video settings 層，兩個後端共用；B-Frame 在 ScreenCaptureKit 仍固定關閉。

## 相關實作

- `liveAPP/Setting.swift`：設定頁維護 `dst*` 與 `odst*`。
- `liveAPP/Socket.swift`：把兩組尺寸送到 Broadcast Extension。
- `ReplyKIT/SampleHandler.swift`：讀取完整尺寸並套用 encoder。
- `ReplyKIT/VideoProcess.swift`：同步 rotator 的 AD / OD 尺寸。
- `SharedCapture/StreamGeometry.swift`：兩端共用的幾何解析。
