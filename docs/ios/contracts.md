# IOS-C0-v1 — 共用契約與變更規則

本頁記錄 2026-10-08 的 IOS-C0-v1 契約。現行介面見 §9 的 Swift 宣告，整合結果與待驗收項目見[整合台帳](integration-ledger.md)。

2026-10-26 review 僅清理 Swift 註解中的 lane 指派，未變更 declarations／語意；目前 full-file hashes 與原始凍結 inventory 的對照見 [review receipt](evidence/lane-13/review-20261026.md)。已發布的 `ios-c0-v1` tag 保持不變。

## 1. 層次與 manifest

[套件依賴測試](../../Packages/EditorKit/Tests/EditorKitTests/EditorReplaceLayeringTests.swift)驗證各套件與 iOS target 的依賴。[原始碼分層檢查](../../Scripts/check-source-boundaries.swift)檢查可攜層的 framework imports。

## 2. 文件、selection、write authority（13 宣告，04／05 實作）

[文件識別與版本型別](../../Packages/MarkdownCore/Sources/MarkdownCore/IOSDocumentContracts.swift)和[編輯授權協定](../../Packages/EditorKitIOS/Sources/EditorKitIOS/Contracts.swift)定義交換資料。[授權測試](../../Packages/EditorKitIOS/Tests/EditorKitIOSTests/IOSAuthorizedEditTests.swift)涵蓋拒絕寫入的情況。

`apply` 是同步 MainActor final check + 單次 native insertion，不在驗證與寫入中間 await。04 在原生 writer 完成後發布 session；08／09／10 不可先改 `DocumentSession.text`。reveal 只選取／捲動並遞增 selection generation，不製造 source edit；marked text 時拒絕侵入式動作。generation 防止 A→B→A 被錯認為未改動。`bindingID` 每次 attach 由 13 指派新的 UUID；舊安裝的 proposal 即使 document/version/generation 恰好相同也必須拒絕。04 同步驗證 scene command focus ownership；`isFocused` 不是單純 UITextView.isFirstResponder。13 經帶 expected document/binding 的 `setCommandFocus`／`updateCommandFocus` 維持 route，owned authoring form 可保留原 editor route；切到別的文件/scene 則失效，不能改投另一個 editor。

04 實作 document attach／detach、snapshot/event observation 的 adapter；13 在 C0 同一個 frozen file 定義 consumer 需要的 callback 名称。觀察者只消費不可變 snapshot，不能繞過 writer。05 的 read-only／conflict／grant 失效必須先更新 access generation；所有 toolbar／image／replace 寫入都依此拒絕。

## 3. 共用 syntax（02 provider，04 consumer）

[SyntaxKit 契約](../../Packages/SyntaxKit/Sources/SyntaxKit/Contracts.swift)定義帶版本的語法請求及解析結果。

provider 擁有 parser 隔離，off-main parse；consumer 還要檢查自己的 document identity／viewport／request generation。requestID／version 並不是 file authority。取消後已產生的结果仍須丟棄。Mac fold API 必須保留全既有 pure model／parser extension 語意及 tests；不能只抽 source tokens 然後讓 WYSIWYG 損壞。

## 4. 工作區 model 與 grant（03 values，06 provider）

[WorkspaceCore 契約](../../Packages/WorkspaceCore/Sources/WorkspaceCore/Contracts.swift)定義 grant、entry 與 snapshot。

保留 path 的原始 Unicode／byte 拼法；拒絕 absolute path、越界 parent traversal 與 root 外 symlink。展示字串／Foundation canonical equality 不可以取代路徑授權。未知 provider 狀態不能直接視為檔案不存在。

WorkspaceKitIOS frozen `Contracts.swift` 中：

- `IOSWorkspaceGrant`：workspaceID、rootURL、accessGeneration、singleFile／directory scope；僅由 06 授出。
- `IOSWorkspaceAccessLease`：grant-bound、可持有至 async operation 完成，idempotent release；start／stop 正確配對。
- `IOSWorkspaceAccessProviding`：open／restore grant、acquire lease、invalidate generation、觀察 root snapshot。bookmark opaque data 不寫入 logs／repository；recent 預設 10 筆。
- `IOSCoordinatedFileAccess`：在指定 location + lease 下讀取、create new leaf、取得 directory snapshot／外部事件的 async seam。成功回傳包含實際協調後位置與 generation；操作前後驗證 grant，失效取消／拒絕。05 的既有文件儲存由 UIDocument 擔任唯一 writer，不透過另一個通用 overwrite API。

06 同時實作 PreviewKit 的 `PreviewAssetReading` adapter 與 image staging writer。consumer 不能自行 new grant、只檢查字串 prefix，或以 copy-to-app-container 冒充 in-place editing。File Provider 無法證明安全讀寫時回傳 typed failure，保留原稿。

## 5. 文件 persistence（05 provider）

`@MainActor IOSDocumentStore` 是 UIDocument-backed 服務，不依賴 EditorKitIOS concrete text view。最小能力為 `open(location)`、`save(identity)`、`close(identity)`、`saveCopy(identity,destination)`、`resolveExternal(identity,choice)`，以及 snapshot／state／events。13 在 C0 為這些能力落實唯一 Swift declaration，05 不再 invent 第二個 FileDocument store。

固定狀態／事件名稱：`IOSDocumentState`、`IOSDocumentEvent`、`IOSSaveAcknowledgement`。必備語意：

- state 區分 opening／ready／saving／conflict／unavailable／closed，公開可寫狀態與 access generation；waiting/download failure 是 failure／loading，不能用空白 source 頂替。
- save acknowledgement 帶 document identity、captured saved version／text、location／operation ID；不可只有 Bool 成功。
- 每個實際 resource 唯一序列 writer；同檔重複 open 由 store registry 收斂，不能讓兩個 UUID writer 各自覆寫。
- save 完成後先驗 document／location／operation 順序，再用既有 `rebaseSavedText(to:)` 更新保存基準。**對舊快照呼叫 `markSaved(text:url:)` 會改 live source，禁止。**
- 開檔或建立新檔期間若收到外部修改通知，先協調重讀最新內容才開放寫入；此期間的寫入權限以最後通知為準。補讀最多三次；若檔案持續被寫入而仍有未讀通知，以最後讀到的內容發布 session，並以一般外部觀察作為寫入屏障，直到之後的讀取相符或編輯器接受 Reload；該觀察讀取若在 session 改動或其他封鎖取代它之前失敗，視同補讀失敗，保留未改動的唯讀快照。補讀失敗時保留唯讀快照，已排隊的外部通知，以及開檔期間送達且最後仍為可寫的權限通知，會在 session 發布後重讀；之後新的檔案或可寫通知也可重讀；未改動即可關閉，且關閉不等候仍在驗證的權限補讀；provider close 成功後取消該驗證，若 close 失敗則繼續有效。快照若再被封鎖（檔案刪除、移動或版本衝突）即不再視為未改動，關閉時保留為 recovery 草稿；補讀或驗證讀取回報檔案不存在（`notFound`）時，即使 file presenter 尚未通知刪除，也視同刪除：快照不算未改動，先前暫時性失敗留下的未改動狀態也一併取消；已封鎖文件的關閉不等候已發出的讀取，但仍保留 Reload 提案時會等候，因為較新的讀取可能作廢該提案。寫入結果不明時保留草稿並封鎖原檔寫入。重新選檔或接受衝突的 Reload 後，依最新檔案權限決定是否開放寫入。
- 關檔後立即釋放文件內容與 writer。每個 store 可查詢最近 128 個關閉工作階段的 closed 狀態及 access generation；更舊的識別碼回傳 nil。store 分不出已清除的舊識別碼與從未登記的識別碼，對兩者要求釋放 writer 都直接完成、不回報錯誤。
- 外部 clean reload 只在 capture revision 仍有效且 native 非 composing 時套用；dirty conflict 先保存本地 recovery snapshot、阻擋 overwrite，顯示 reload／save-copy 選項。
- recovery 在 app-private storage 以 operation/document IDs 定位，記錄 source、identity、captured version、原因。儲存／授權失敗不丟 dirty session；background flush 是 best effort，已持久化 recovery 才可聲稱可恢復。

05 直接依賴 MarkdownCore + WorkspaceCore + 06 seams；04 attach 同一個 DocumentSession。source 與 dirty truth 唯一份，不同 module 不建立 shadow editable String。

## 6. 預覽資源介面（07 宣告／消費，06 provider）

[PreviewAssetReading](../../Packages/PreviewKit/Sources/PreviewKit/PreviewAssetReading.swift) 定義資源讀取介面。

request 帶 requestID、resolved URL、allowedRoot URL、opaque root token、grant identity/access generation、10 MiB byte limit；result 原樣回傳 requestID 及完整 access context，另帶實際協調 URL、bytes；不能只比較 generation 而忘記 root/grant identity。UIKit／WorkspaceKitIOS 具體型別不滲進 PreviewKit。Mac default reader 維持既有 policy；App 注入 06 reader。

07 的 handler 保留 MIME allowlist（PNG／JPEG／GIF／WebP）、size、path/symlink containment、CSP／remote-image policy，並在 read 後與每次發送前檢查 stopped task、current root token、grant generation。request A 開始後切到 root B，A bytes 不得送進 B。07 定義 checker seam，使不依賴 WorkspaceKitIOS 的 consumer 能詢問 grant 是否仍有效；C0 同時凍結該 checker declaration。

[協定相容性測試](../../preview-src/test/protocol.test.ts)比對原生與預覽端的版本及訊息名稱。

## 7. Authoring 與圖片（08／09 consumer）

08 擁有 `IOSAuthoringAction` descriptors（format／find／replace）、frontmatter／find UI state；10 安裝它們到 toolbar／目前 scene 的鍵盤命令。04 只擁有原生 typing behaviors 與 Undo／Redo routing。commands 不作用到未聚焦或另一文件的 editor。

Frontmatter／Replace 一律從當下 immutable snapshot 使用既有 pure planners 準備 `MarkdownEditResult`，交給 `IOSSourceEditorControlling.apply`。Find 是現有 literal semantics，匹配範圍 UTF-16；沒有 regex 或 Replace All。Malformed YAML 不自動重寫。

06 提供 `IOSWorkspaceAssetWriting`，09 消費。`IOSStagedImageAsset` 有 operation ID、target location、relative path、owned-file identity、grant generation 與 commit／rollback token。此處 staged 指「檔案已保存、仍由 operation 擁有」：回傳的 relativePath 必須已指向成功持久化的最終 image leaf。commit 只終結／轉移 ownership，不得把實際 image publication 延到 source insertion 之後。

固定交易：capture editor → 用明確 directory grant 協調保存唯一 asset → 驗證 capture/context → 單次 native source insertion → commit asset ownership。source refusal／cancel／grant change 呼叫 rollback，只刪該 operation 可證明擁有的 leaf；cleanup indeterminate 留 receipt，不刪其他資產。不能先插 Markdown 再寫圖片，也不能把成功保存資產當作成功插入 source。

## 8. App 接線、測試與變更

10 UI 只需要 editor/doc/workspace/preview capability facade；mock factories 僅在 preview／test support。13 擁有 `AppIOS/Composition` production factories 及 scene state。12 擁有 target／resource wiring。11 的 tests 消費同一契約，不能擴張 API 來繞過拒絕路徑。

C0 要列出每個 protocol 的 actor、async／sync、取消、typed errors、identity/generation、observer ownership，並使用兩個獨立 fake consumer 編譯確認；尚無 provider 的能力明確 unavailable，不能回傳假成功。

任何欄位／隔離／authority／回傳語意變更：consumer 提交 diff + failure case 給 13 → 13 更新 frozen declarations／本檔與 Decision Log → 公布新 IOS_BASE_SHA → 所有相關線 additive merge 該基準。不各自升版本，不 force-push，不讓交付包帶兩套同名介面。


## 9. C0 唯一宣告索引與精確 seams

以下來源是 IOS-C0-v1 的唯一 Swift declaration；表內方法的完整參數／payload／initializer 以連結中的宣告為準。每個 public model 是 immutable Sendable value（session handles、binding 和 observation token 留 MainActor），range 均為完整來源 UTF-16。Swift 5 mode 的 `throws` 並非 typed-throws syntax，下表約束 provider 實際可拋出的錯誤類型。

| Protocol / facade | 隔離與呼叫 | 失敗、取消、observer ownership | 唯一來源 |
|---|---|---|---|
| `IOSObservation` | MainActor；同步 cancel | subscriber 保留 token；切檔/detach 前 idempotent cancel，後續 callback 已被 fence | [MarkdownCore](../../Packages/MarkdownCore/Sources/MarkdownCore/IOSDocumentContracts.swift) |
| `MarkdownSyntaxTokenizing` | Sendable provider；async tokens | SyntaxFailure / CancellationError；parser off-main 串行；consumer 對 requestID/revision/viewport 重驗 | [SyntaxKit](../../Packages/SyntaxKit/Sources/SyntaxKit/Contracts.swift) |
| `IOSSourceEditorControlling` | MainActor；capture/apply/reveal/undo/redo 全同步 | IOSEditOutcome / IOSEditRefusal；apply 最後檢查與 native insertion 中间不 await，拒絕零效果 | [EditorKitIOS](../../Packages/EditorKitIOS/Sources/EditorKitIOS/Contracts.swift) |
| `IOSSourceEditorBinding` | MainActor；attach/detach/updateAccess/updateCommandFocus/installExternalReload/observe | bindingID 每次安裝換新；detach/updateAccess/updateCommandFocus 也比對 expected binding；immutable snapshot event；subscriber owns token；reload deferred 保留舊 source/Undo | [EditorKitIOS](../../Packages/EditorKitIOS/Sources/EditorKitIOS/Contracts.swift) |
| `IOSWorkspaceAccessLease` | MainActor + Sendable reference；grant/isReleased/release 同步 | operation 持有至 provider safe drain；release 只釋放自己、可重複呼叫 | [WorkspaceKitIOS access](../../Packages/WorkspaceKitIOS/Sources/WorkspaceKitIOS/Contracts.swift) |
| `IOSWorkspaceAccessProviding` | MainActor；open/restore/refresh async；acquire/invalidate/snapshot/observe 同步 | IOSWorkspaceFailure / CancellationError；invalidate 先同步提升 generation；subscriber owns token | 同上 |
| `IOSCoordinatedFileAccess` | Sendable provider；read/createNewLeaf/directorySnapshot/events async | IOSWorkspaceFailure / CancellationError；before/after lease/root/generation validation；events stream termination 只取消觀察 | 同上 |
| `IOSDocumentStore` | MainActor；open/create/save/close/saveCopy/resolveExternal/flush async；state/snapshot/observe/acknowledgeExternalReload 同步 | IOSDocumentFailure / CancellationError；store retains session/lease through safe drain；immutable events；subscriber owns token | [Document contracts](../../Packages/WorkspaceKitIOS/Sources/WorkspaceKitIOS/DocumentContracts.swift) |
| `IOSWorkspaceAssetWriting` | Sendable provider；stage/validate/commit/rollback async | stage 拋 IOSAssetStageFailure / CancellationError，validate 拋 IOSWorkspaceFailure / CancellationError；terminal action safe-drain、idempotent，回 committed/removed 或 retained receipt | [Image contracts](../../Packages/WorkspaceKitIOS/Sources/WorkspaceKitIOS/ImageContracts.swift) |
| `PreviewAssetReading` | Sendable provider；async read | PreviewAssetReadFailure / CancellationError；06 持 lease 至 read 完成；result 帶實際協調 URL 與原 access context | [Preview reader](../../Packages/PreviewKit/Sources/PreviewKit/PreviewAssetReading.swift) |
| `PreviewAssetAccessChecking` | MainActor；isCurrent 同步 | 07 在每次 callback 前檢查 rootToken/grantIdentity/generation；checker 不得自行授權 | 同上 |
| `IOSPreviewControlling` | MainActor；render/setRemoteImagesAllowed/scrollToLine/invalidate/observe 同步 | immutable events；subscriber owns token；nil assetAccess 禁用 sibling reads | [Preview facade](../../Packages/PreviewKit/Sources/PreviewKit/PreviewContracts.swift) |
| `IOSAppSceneControlling` | MainActor；open/create/save/resolve/flush async；snapshot/capabilities/observe 同步 | 傳遞 document/access typed failures；state 沒有 shadow source；subscriber owns token | [App state](../../AppIOS/State/Contracts.swift) |
| `IOSAuthoringActionProviding` | MainActor；actions/isEnabled/perform 同步 | 08 建立 descriptors/handlers，10 安裝；04 最後仍 guard；sheet capture 不改投 current editor | [Feature seams](../../AppIOS/State/FeatureContracts.swift) |
| `IOSImageInsertionControlling` | MainActor；captureContext/cancel 同步，insert async | picker 前 capture；outcome 區分 inserted/refused/failed/retained/cancelled；source 拒絕不能當圖片插入成功 | 同上 |

`IOSDocumentReloadProposal` 包含 operationID、capturedRevision、accessGeneration、external source/fileKind/fileURL/precomputed statistics。05 發 `externalReloadRequested`，13 在同一 MainActor turn 呼叫 04 `installExternalReload`，再同步 05 `acknowledgeExternalReload`；中間不 await。composing/busy 回 deferred；過期 revision/root/operation 拒絕。只有已 guard 的 external reconciliation 能安裝來源，沒有新 user edit/Undo；save completion 永遠不使用這條路徑。

`IOSSaveAcknowledgement.revision` 是 captured document/version、`savedText` 是真正持久化的 bytes，location 帶 workspace/generation，operationID 供 store 排序。`saveCopy` receipt 指向 destination，不能拿來標記 original clean。只有 05 驗完原 resource、generation、operation order 後可用 `rebaseSavedText(to:)` 推進原保存基準；不以 receipt 到達時間判斷 live source。

`IOSImageAssetRequest.destination` 是 Markdown document location。06 在 directory grant 中保存 document-parent-relative assets；`IOSStagedImageAsset.targetLocation` 是 root-relative I/O descriptor，`relativePath` 是已持久化 image leaf 相對 Markdown parent 的插入字串。stage return 前圖片必須存在，commit 只轉移 ownership；unknown cleanup 保留 typed receipt。

stage 失敗若仍可能留下已持久化 leaf，必須回 `IOSAssetStageFailure.retained(receipt)` 或返回 staged asset 供 caller terminal cleanup；只在沒有 operation-owned leaf 留下時才能 throw CancellationError。source accepted 後的 image outcome 為 `inserted(revision, ownership: IOSAssetCommitOutcome)`，因此 commit ownership retained 不會被 UI 誤認為 source 未插入，更不能在這時 rollback 已被 source 引用的圖片。source 未插入且 cleanup indeterminate 才用 `IOSImageInsertionOutcome.retained`。


Lane 08 的 #155 dependency request 已由 C0 接受：`IOSAuthoringAction` 包含穩定 action id、title、accessibilityLabel、可空 keyboardInput、純值 modifiers 和 `placement`（toolbar / toolbarGroup(String) / formatMenu / find）；沒有 UIKit key-command 安裝行為。08 填 descriptors/handlers，10 安裝一次。`PlainsongIOSTests` hosted target 遞迴納入 `AppIOSTests/**`，`PlainsongIOS` 遞迴納入 `AppIOS/**`；08 不必改 global manifest 或新增 planner API。


C0 `PlainsongIOS` scheme 選取 12 個 contract smoke cases：App 兩個獨立 consumers/不可用 composition/preview resource（6），MarkdownCore IOSDocumentContractTests（2），SyntaxKit、WorkspaceCore、EditorKitIOS、WorkspaceKitIOS Contracts 各 1。整個 test target 仍編譯；既有 MarkdownCore fixture/performance tests 在 Mac `make test` 全跑，C0 iOS smoke 不執行依赖 Mac source-file path 的 unrelated fixture case。12/11 正式 iOS 驗收另提供實際 bundled fixtures，不得把這個 C0 smoke 改稱完整驗收。


05 的 `state(for:)` / `IOSDocumentEvent.stateChanged` 可在尚無 source 的 opening/unavailable 階段發布狀態；`snapshot(for:)` 仍回 nil，`IOSAppSceneSnapshot.documentState` 表達 loading/failure。不能為了產生 snapshot/event 先建立空白 DocumentSession；真實來源成功開啟後才提供 handle/DocumentSnapshot。
