# 大型文件的行內與區塊公式指令

在 `c7190300d5956f7668ce1a39a5798f2045f3da47`，游標位於文末時，「插入行內公式」會把前面每一行建成 `MarkdownLine`，才能判斷目前是否在程式碼或公式區塊。普通段落也會被轉成 UTF-16 陣列並檢查 `$$`。這項工作發生在選單指令執行期間。

候選實作使用現有 Markdown 圍欄掃描器的 UTF-8 或 UTF-16 緩衝區，略過沒有連續標記的文字。每次搜尋最多 1,024 個碼元，標記可跨搜尋邊界。只有可能開啟或關閉區塊的行需要解析。掃描抵達選取末行後，只有尚待判定的開啟區塊需要繼續。顯示公式的段落間距只需檢查每側最多三個 UTF-16 碼元，即可識別兩個實體換行，包括 CRLF。

## 量測結果

2026-12-06，Apple M1 Pro、16 GiB、macOS 27.0（26A428）、Swift 6.4。使用 `swiftc -O -whole-module-optimization`，計時從呼叫實際的 `MathEditing.insertInlineMath` 到取得編輯結果。每筆都檢查插入 `$x$` 並核對選取 `x` 的 UTF-16 位置。表內為每種資料重複 8,192 次，每版四次程序啟動，每次量三筆，扣除首筆後共八筆的中位數。

| 文件內容及游標位置 | 基準（ms） | 候選（ms） | 加速 |
| --- | ---: | ---: | ---: |
| ASCII 段落，LF，文末 | 7.024 | 0.00856 | 820× |
| 中文與 emoji 段落，CRLF，文末 | 11.956 | 0.01013 | 1,181× |
| 中文、組合符號與三種換行，文末 | 29.792 | 0.01410 | 2,112× |
| 每行含行內程式碼及金額符號，文末 | 18.539 | 0.453 | 40.9× |
| 每三行含一對 `~~~math`，ASCII，文末 | 7.998 | 5.871 | 1.36× |
| 每三行含一對 `~~~math`，中文，文末 | 25.301 | 5.885 | 4.30× |
| 中文段落，游標在文首 | 0.00306 | 0.00167 | 1.84× |

九種資料、四個長度的 36 組量測中有 15 組達到 100×。每行都有真正圍欄或游標在文首時，基準與候選需處理的工作量較接近。八輪順序為 `A B B A B A A B`。資料準備在計時前完成；測量不包含選單派送、畫面更新或預覽排版。[完整結果](../evidence/2026-12-06-math-command-scan/summary.tsv) · [864 筆原始樣本](../evidence/2026-12-06-math-command-scan/samples.tsv.gz)

## Release App 的公式指令

2026-12-07 在同一台 Mac 以 Release 組態建置兩版 App。兩版均啟用 `ENABLE_TESTABILITY` 和測試所需的 `DEBUG` 條件，依 `A B B A` 順序各啟動兩次。每輪在真實編輯器視窗的文末選取 `target`，計時從 `NSApp.sendAction` 派送到文字編輯器，直到指令返回。每次另外核對編輯器和工作階段文字、版本只增加一次，以及選取仍涵蓋 `target`。每個組合每輪三筆，排除首筆後每版各四筆。計時範圍涵蓋同步編輯與發佈，選單展開與螢幕繪製在範圍之外。

| 文件 | 指令 | 基準中位數（ms） | 候選中位數（ms） | 加速 |
| --- | --- | ---: | ---: | ---: |
| 8,192 行中文與 emoji，CRLF | 行內公式 | 14.56 | 6.44 | 2.26× |
| 同一份中文文件 | 區塊公式 | 13.93 | 5.77 | 2.41× |
| `Fixtures/large-1mb.md` | 行內公式 | 104.63 | 69.36 | 1.51× |
| 同一份 1 MiB 文件 | 區塊公式 | 105.63 | 69.15 | 1.53× |

1 MiB 行內公式的四筆暖樣本，基準範圍為 99.91–217.57 ms，候選為 68.17–69.94 ms。四組的候選中位數均較低，兩個大型文件指令仍各花約 69 ms。[48 筆 App 樣本](../evidence/2026-12-06-math-command-scan/menu-samples.tsv)

另外針對版本庫內四份未修改的 Markdown，在文首、正中和文末各執行行內與區塊指令。八輪共 768 筆，逐筆比對是否拒絕、替換範圍、替換字串的 SHA-256 和新選取範圍，結果完全一致。每輪四筆取後三筆，每版每組共十二筆。文末行內公式在 `math-dense-100kb.md` 為 3.749 → 0.481 ms（7.79×），`perf-500kb.md` 為 11.915 → 0.087 ms（136.7×），`large-1mb.md` 為 29.900 → 1.865 ms（16.04×）。這些計時止於核心函式傳回編輯結果。[768 筆文件樣本](../evidence/2026-12-06-math-command-scan/corpus/samples.tsv.gz)

### 一般輸入

沿用同兩版 Release App 的 1 MiB 編輯器測試 `testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget`。依 `A B B A B A A B B A A B A B B A` 啟動 16 次，每輪前等 12 秒。每版八次的中位數分別為一般輸入 6.429 → 6.140 ms、自動補全成對符號 5.560 → 5.386 ms、當輪最慢的組字更新 8.118 → 7.811 ms。16 次測試均通過；一分鐘系統負載中位數為 15.98 和 19.39。計時包含輸入處理、排定的 SwiftUI 更新與宿主視窗排版。按鍵到螢幕實際顯示的 16 ms 發行門檻仍待量測。[各輪輸入時間與系統負載](../evidence/2026-12-06-math-command-scan/typing.tsv)

## 邊界與重播

基準以 Swift `Character` 檢查行內公式的選取文字。CRLF 是單一字元，ASCII `$` 加組合重音也形成單一字元，原本兩者都能被誤包入 `$…$`。候選改用字面的 ASCII 碼元判斷；全形 `＄` 仍可包入公式。同樣以字面反引號判斷開啟圍欄的資訊字串。測試特別涵蓋跨越 1,024 邊界的 `$$`，以及混合換行的公式內容範圍。

另外，在 350 個固定種子的文件上，對每個 UTF-16 位置比較兩版的行內與區塊指令判定，共 82,110 筆。以不同換行、非 ASCII 文字及字串邊界組合，核對 322,624 筆顯示公式輸出與選取位置。兩組比較結果逐筆相同。已修正的行內選取另有基準與候選的預期輸出。兩個正式實作檔合計從 456 行減至 434 行。

```sh
evidence=docs/evidence/2026-12-06-math-command-scan
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash "$evidence/replay.sh"
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash "$evidence/replay.sh" corpus
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash "$evidence/host.sh"
swift test --package-path Packages/MarkdownCore --filter 'MathEditingTests|MathInsertionContextTests|FrontmatterDetectorParityTests'
```

重播腳本從固定 Git 物件建立兩版、比對行為與雜湊，並在輸出的目錄保留新樣本。一般按鍵到畫面的發行門檻沿用[發行效能規範](../release-performance.md)；此處量測兩個明確執行的公式指令。
