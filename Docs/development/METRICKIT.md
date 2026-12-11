# MetricKit 本機效能報告

## 使用方式

設備資訊 → 系統效能報告 → MetricKit 歷史報告。可以查看收到時間、報告涵蓋期間、內容分類、指標解讀與原始 JSON，也可以分享單份報告。

主 App 啟動時由 `MetricReports.shared.start()` 訂閱一次，視窗建立與銷毀不重複註冊。使用相容舊 iOS 的 MXMetricManagerSubscriber API；新版 SDK 可能提示此 API 已被新版 MetricManager 取代。

## 資料與限制

- 效能報告通常涵蓋前 24 小時，系統依來源最多每日提供一次；診斷報告另行交付。不是即時採樣，也不能保證每次異常都有報告。
- 僅接主 App，不能把此處報告當作 ReplayKit 擴展監控。
- `Documents/MetricReports` 以 `<digest>.report.json` 保存原始 MetricKit payload，另以 `<digest>.meta.json` 保存 schemaVersion、kind、receivedAt、buildInfoAtReceipt、摘要與報告檔名。舊版 schemaVersion 1 envelope 仍可讀取。
- buildInfoAtReceipt 是接收報告時的產物資料；事件版本仍應依原始 report 的 metadata 判斷，避免跨更新歸因錯誤。
- 依原始 JSON 的 SHA256 去重，最多保留最近 30 份、總量 20 MB；每份上限 5 MB。較舊或超限的檔案會自動移除。保存失敗會顯示錯誤。
- 不自動上傳。重新整理只讀取已保存報告，不能要求系統立即提供新報告。
- 長期保存摘要，詳細 JSON 開啟時才讀取；檔案 I/O 在專用串行 queue 執行。

## 程式入口

- `MetricReports`：訂閱、去重、保存、保留上限與列表更新。
- `MetricReportsView`：報告列表、分類指標、裝置容量圖與 JSON 查看／分享。
- `MetricReportAnalysis.parse(_:)`：支援原始 MetricKit JSON 與舊版 schemaVersion 1 封裝；解析前先檢查 JSON 深度，過深時保留原文、不嘗試剖析。未知單位不畫圖，巢狀分布與事件堆疊保留在原文。
- `liveAPPApp.init`：App 生命週期註冊入口。

## 驗收

須在 Xcode／實機驗證收到 MetricKit 報告、多視窗不重複訂閱、JSON 分享、重啟載入及保留上限。Windows 語法檢查不等於 Apple SDK 型別檢查。

參考：[MetricKit](https://developer.apple.com/documentation/metrickit)、[MXMetricManager](https://developer.apple.com/documentation/metrickit/mxmetricmanager)。

## 解讀範圍

- 詳細頁預設顯示分類指標、說明、原始單位及版本資訊，原始 JSON 為獨立入口。
- 裝置容量圖只使用 totalDiskSpaceUsedSize / totalDiskSpaceCapacity，不能當作 App 或 RAM 占用；未知單位、零容量或已用超過總量不顯示圖表。
- 異常事件顯示分類筆數；沒有診斷欄位不表示沒有異常。尚未提供堆疊符號化或巢狀分布圖。
- 記憶體、CPU、異常診斷未提供時明確提示，不補零、不產生健康評分；單份磁碟報告無法定位記憶體洩漏。
