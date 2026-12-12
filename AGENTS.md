# ReplyKit 工作規範

## MemoryKit

MemoryKit 共通協議以 host 注入的 resume 與全域 AGENTS.md 為準；本檔不重複工具清單、scope 名稱或命令。

scope 由 repo root 推導；不確定時依 host 的 MemoryKit 入口確認，不要猜測近似名稱。

## 本地驗證

- 修改後先跑能本地執行的檢查：`swiftc -parse`、`aft_inspect`、相關 Python unittest、`Scripts/check_markdown.py`、UI／DOM 或實機驗證。
- `swiftc -parse` 只代表語法；Apple SDK 型別、Metal、Xcode build 與實機行為仍以 CI／實機為準。
- 本地通過要如實回報，不能說成 CI 通過。

## Push / CI / Release 閘門

- 預設只做本地 commit；不 push、不觸發 CI。
- 只有使用者明確說「push」「跑 CI」「出 Test IPA」才進入 push／CI。
- 同批相關修改先在本地累積與驗證，再一次 push；不要每修一個小點就推一次。
- CI 失敗先讀 log 定位；未定位前不要連續重推。
- Test IPA 必須指定要打包的 commit SHA，不用會移動的 branch 名稱。
- main 的 push／release 視為獨立階段，需先有 Test IPA 與實機驗收。

## 跨 repo 變更同步

- 相關 repo：TTWChatMessageServer、HaishinKit、Oryx、SRS；各自獨立 scope，不合併。
- 動到共享行為前，依全域政策查相關 facts。
- 回到 ReplyKit 時，更新 pin／設定、記錄 consumer impact，再跑本地驗證。
- 不在本檔寫 scope ID、repo 路徑或目前版本。

## 文件與變更

- 變更歷史寫 `Docs/ChangeHistory.md`；長期專案規則寫在這裡或對應的 `Docs/`。
- 不在 AGENTS.md 記錄 branch、CI run、目前版本等 operational state。
