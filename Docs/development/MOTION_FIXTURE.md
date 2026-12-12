# Motion Fixture 與 A1／A2 驗收

這是**測試訊號產生器**，不是診斷工具。它只負責讓畫面持續有可辨識的變化，並產生每秒一次的嗶聲；擷取完成後，診斷仍由 `Scripts/verify_content_age.py` 讀取 diagnostic log。

靜態畫面沒有新內容可以落後，不能證明抓幀時間、內容年齡閘門或 A/V 對齊；因此需要這份 motion stimulus。

## 角色

| 檔案 | 角色 |
| ------ | ------ |
| `Scripts/serve_motion_fixture.py` | 啟動本機 HTTP 服務，只負責送出頁面 |
| `Scripts/motion_fixture.html` | 產生時間碼、逐幀計數、移動畫面與嗶聲 |
| `Scripts/verify_content_age.py` | 讀 diagnostic log，檢查 A1／A2、FrameRateRegime、StopTail、ageSkew 與 video callback gap；可輸出 HTML dashboard |

## 啟動

```bash
python Scripts/serve_motion_fixture.py
```

預設開啟：

```text
http://127.0.0.1:8787/motion_fixture.html
```

也可以直接開 `Scripts/motion_fixture.html`；頁面左上角會標示「測試訊號，不是診斷工具」。頁面操作：

```text
點一下      開始
Space       暫停／繼續
F           全螢幕
R           重置
```

頁面包含：

- 左上 `TEST`／`PROFILE`／`TARGET`：標示這次測試與目標長度
- 右上 `TIME`／`FRAME`／`FPS`／`BEEP`／`FLASH`／`ELAPSED`：可直接和錄影／播放端對照
- 每秒變化的背景與移動條紋
- 旋轉方塊與掃描線，用於 frame hold／content lag
- 邊框每秒閃一次，`FLASH` 同步計數
- 每秒一次的 1 kHz 嗶聲，`BEEP` 同步計數
- 右下 legend：TIME ↔ 播放時鐘、FRAME ↔ 畫面更新、BEEP ↔ 音訊、FLASH ↔ 每秒影格

查詢參數：

```text
?id=SCK-20261212-01   自訂 TEST ID
?profile=SCK-90       自訂 PROFILE 標籤
?duration=90          目標秒數，預設 90
?beep=0               關閉嗶聲
```

## 測試步驟

1. 用全螢幕開啟 fixture。
2. 選擇要驗證的來源：

   ```text
   ScreenCaptureKit（主 App）
   ReplayKit（擴展）
   ```

3. 推流或錄影至少 60–120 秒，讓畫面持續有動作。
4. 若要驗證 A2 的內容年齡閾值，搭配背景負載或長場次；單純播放 fixture 不一定會產生超過 200ms 的 stale。
5. 結束後取得診斷 log，再用 `verify_content_age.py` 分析。

## 檢查工具

```bash
# 讓工具自己從 log 找來源
python Scripts/verify_content_age.py <diagnostic.txt>

# 輸出固定 dashboard（重跑會覆寫，不累積歷史檔）
python Scripts/verify_content_age.py <diagnostic.txt> --html

# 需要另存才指定路徑
python Scripts/verify_content_age.py <diagnostic.txt> --html report.html

# 只在要確認「這段真的是 SCK／ReplayKit」時加預期來源
python Scripts/verify_content_age.py <diagnostic.txt> --expect-source sck
python Scripts/verify_content_age.py <diagnostic.txt> --expect-source replaykit
```

`--source` 是 `--expect-source` 的舊別名。來源仍由 `[CaptureSource] backend=` 與 `[FrameRateRegime] source=` 自動判別；同一份 log 同時有 ReplayKit 與 SCK 時，取最後一段切換後的來源，避免混算兩種路徑。

`--html` 省略路徑時固定寫入 `Artifacts/content-age/dashboard.html`，重跑覆寫同一份，不會每份 log 都留一個 HTML 殼；`Artifacts/` 已排除 Git。Dashboard 會用 `PASS`／`WARN`／`FAIL`／`資料不足` 顯示各項；不把缺少資料當成通過。CLI 會列出：

```text
captureTimeSources
captureAge
contentAgeDrop / flush
FrameRateRegime
CaptureStopTail
ageSkew
```

### A1 判讀

```text
SCK                                  ReplayKit
captureTimeSources{displayTime=...}  captureTimeSources{unknown=...}
```

- SCK 應看到 `displayTime` 計數，且理想上 `unknown=0`。
- ReplayKit 目前仍可能是 `unknown`；這代表 `originalTime.presentationTimeStamp` 尚未被證明是真正抓幀時間，不能把 `captureTime=sourcePTS` 當成同步正常。
- `[CaptureClock] hostMinusUptime=...` 用來核對 displayTime 與 `ProcessInfo.systemUptime` 的時鐘差。

### A2 判讀

`[CaptureAge]` 摘要包含：

```text
samples=... contentAgeDropped=... threshold=0.200
lastAge=... maxAge=... clockMissing=... pending=... flushes=...
```

- `contentAgeDropped > 0`：確實有 stale 影格在進入 mailbox／GPU 前被丟棄。
- `maxAge > threshold` 但 `contentAgeDropped = 0`：檢查暖機、判斷路徑或 gate 位置。
- `clockMissing > 0`：該幀沒有可信抓幀時間，不能解讀為新鮮。
- `flush` 只在「先前丟過 stale，之後收到新鮮幀」時出現；單純長 gap 不會產生 flush。

## 通過條件

這是驗收工具，不是 CI 測試。建議共同條件：

```text
FrameRateRegime 維持 normal（或可解釋的 sourceIdle）
CaptureStopTail verdict = withinOneSecond
SCK captureTimeSources 有 displayTime
ageSkew 沒有持續擴大
A/V PTS 差 < 100ms
畫面內容延遲 < 0.5s
音訊沒有中途數位靜音
```

ReplayKit 的 A1 目前只能列為 **A1 未證明**，不能因為 log 有 `sourcePTS` 就判定抓幀時間已驗證。

## 限制

- 這不是 OCR 工具；時間碼與嗶聲主要供人眼／錄影比對。
- 不會自動製造系統負載；A2 閾值需要真實負載或長場次。
- 不能證明 GPU、RTMP 或伺服器端解碼正常。
- 尚未修補 ReplayKit 的抓幀時間來源；此 fixture 只提供可重現的 motion 內容。
