# CI 新執行取代舊執行

## 行為

- 單元測試、開發索引、tag 工作：同一 workflow／ref 的新執行取消舊執行與舊等待項目；分支與 PR 的 ref 各自獨立。
- DocC **建置**按 ref 分組並可被新執行取消；Pages **部署**另用 `docc-pages-deploy` 序列化，`cancel-in-progress: false`，新部署排隊而不取消正在上傳的舊部署。
- Archive／Release：依上游 workflow_run.head_branch 分組，從測試到建置均可被同分支的新發布執行取代。不是每次 push 立即取消，要等新的上游 tag 工作成功完成並觸發發布。
- 上游失敗或取消的 workflow_run 使用自身 run_id，不會取消正常發布。
- 被呼叫的單元測試使用 unit-tests 前綴，避免與發布父工作共用 concurrency 群組而互相取消。直接 push 的測試與發布前測試仍分開執行。
- Pages 部署 job 有 15 分鐘 job timeout；`actions/deploy-pages` 另有 10 分鐘輪詢 timeout。兩者用來解除卡在 `in_progress` 時對 concurrency 的佔用。
- 已在跑的舊版部署不會套用新的 timeout；若目前卡住，先在 Actions 取消該舊 run。環境 deployment 若仍顯示進行中，需由 repo 管理員在 GitHub 環境／部署 API 標記失敗或 inactive，再重跑部署。

## SwiftPM binaryTarget 下載失敗（504）

`libsrt.xcframework.zip` 等 binaryTarget 由 GitHub Releases 下載時，偶爾會回 `badResponseStatusCode(504)`；artifact 本身仍存在，這是暫態/CDN 問題，不是版本刪除。

`Resolve SwiftPM dependencies` 可能在任何 binaryTarget 下載階段失敗，即使目前 scheme 只使用 RTMP、沒有 link SRT。

CI 的處理：

- `.github/actions/resolve-swiftpm` 以 `Package.resolved` hash 快取 `~/Library/Caches/org.swift.swiftpm` 與 SourcePackages。
- `xcodebuild -resolvePackageDependencies` 最多重試 3 次，失敗間隔 20／40 秒；仍失敗才讓 job 失敗。
- `unit-tests.yml`、`main.yml`、`branch-archive.yml`、`documentation.yml` 共用這個 action，避免四份重複的 resolve 邏輯。

長期若要避免 RTMP-only App 下載 SRT/RTC binary，應把 `SRTHaishinKit`／`RTCHaishinKit` 拆成獨立 package；不要直接把 binary commit 進 HaishinKit repo。

## 限制與驗收

- 這是新執行取代舊執行，不是固定等待幾分鐘的防抖。取消不會回滾已建立的 tag、Release 或已上傳的檔案。
- 舊 commit 手動重跑也屬新執行，concurrency 不會比較 commit 的新舊；需要測舊版時請注意同群組的執行。
- 修改合併後連續推送兩筆，確認舊測試與舊建置顯示 cancelled，最新執行持續；另一分支不受影響。
- 確認取消 tag 工作所產生的 completed 事件不會中斷最新發布；發布呼叫共用測試時父工作不會被子工作取消。
- 本機 YAML 檢查不能替代 GitHub 排程器實跑驗收。

參考：[GitHub workflow concurrency](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#concurrency)。
