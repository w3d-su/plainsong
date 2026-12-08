# 兩個視窗同時編輯時，合併過期版本的成本

同一份文件在另一個視窗先收到修改後，原視窗仍可能送出以舊版本為基礎的輸入，例如正在組字的輸入法提交文字。App 在主執行緒上核對寫入權，再嘗試把兩份修改套回共同原稿。此報告量測這段同步工作。

## 量測環境

2026-12-06，Apple M1 Pro，16 GiB，macOS 27.0（26A428），Xcode 27.0（27A5194q），Apple Swift 6.4。基準為 `main` 的 `2c421fec9564edc4613262b1402351709e638080`。`ExactSourceReconciliation.swift` 的 Git blob 從 `9dccfe2be6b8d171ec53abae734432dde6fdcd16` 變更為 `f73b4997aa057ebdbd01419e914b8327937e1da5`，從 370 行降為 230 行（−37.8%）。

## App 端發佈

從相同提交重建兩個 Release App，啟用 `ENABLE_TESTABILITY` 與 `DEBUG` 測試掛鉤，保留 `-O` 最佳化。每個樣本使用新的 `DocumentSession` 及已安裝的寫入者。在 App 將尾端修改送入 session 後，從舊快照提交刪除 50,000 個碼元的編輯。計時涵蓋 `sourceContract.publish` 到回傳。每筆都檢查 App 接受了合併、遞增版本、保留另一端的修改。

按 `A B B A` 啟動四次測試宿主，每次三筆。排除各宿主首筆後，每版四筆。發佈中位數從 **7,222.411 ms** 降到 **0.332 ms**（21,731×）。候選四筆介於 0.330 與 0.344 ms。此路徑從 App 呼叫入口計時，畫面繪製在計時範圍之外。[12 筆 App 發佈樣本](../evidence/2026-12-06-source-reconciliation/publications.tsv)

## 一般輸入與組字

使用相同的 Release App 與 1 MiB 文件，交錯執行 `testHostedPublicEditorCurrentRevisionInputAndMarkedTextStayWithinFrameBudget`。測試檢查編輯器與 session 的文字，並確認最新版本的普通輸入沒有觸發完整來源比較。每組每版各啟動八次，以下為中位數。「組字」先取每輪所有 marked-text 更新的最大值，再跨輪取中位數。

| 啟動節奏 | 一分鐘負載，基準 → 候選 | 普通輸入（ms） | 括號輸入（ms） | 組字（ms） |
| --- | ---: | ---: | ---: | ---: |
| 連續啟動 | 45.61 → 46.00 | 6.676 → 6.662 | 5.903 → 5.890 | 5.813 → 5.741 |
| 每輪等待 15 秒 | 10.64 → 10.51 | 6.230 → 6.124 | 5.630 → 5.477 | 5.583 → 6.292 |

較低負載下，候選的組字指標高了 0.709 ms。較高負載下方向相反。32 輪皆通過宿主的時間檢查，但這些數字只涵蓋編輯器更新。此回合尚未驗證按鍵到螢幕顯示的發行門檻。[連續啟動樣本](../evidence/2026-12-06-source-reconciliation/typing.tsv) · [間隔啟動樣本](../evidence/2026-12-06-source-reconciliation/typing-spaced.tsv)

## 重播

在包含基準提交及候選原始碼的工作區執行以下指令。兩支腳本都會輸出保留結果的目錄。獨立合併器以 `swiftc -O -whole-module-optimization` 編譯兩版相同的 Swift 與 C 相依檔。

```sh
evidence=docs/evidence/2026-12-06-source-reconciliation
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock sh "$evidence/replay.sh"
/usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash "$evidence/hosted.sh"
```

`hosted.sh` 結束時已完成連續啟動組。在它輸出的 `Hosted replay directory` 上再執行 `TYPING_REST_SECONDS=15 /usr/bin/lockf -k /private/tmp/plainsong-xcodebuild-test.lock bash "$evidence/typing.sh" "$hosted_dir"` 可重播間隔啟動組。

每筆合併基準都由 `pA`、重複的 `a` 與 `Zs!` 組成。先將末尾 `!` 改為 `?`，再從原版本插入、刪除、整段取代、改寫兩處或刪除重複字元製造歧義。紀錄從呼叫 `ExactSourceText.reconciling` 到回傳的時間，逐筆核對輸出。表中的長度是中間 `a` 的數量。插入測例最多插入 800 個 `x`。四種長度共 17 組測例，八輪次序為 `A B B A B A A B`，A 為基準。每輪每組六次，全部保留，統計使用後五次，每版每組共 20 筆。p95 為排序後第 19 筆。

## 合併器耗時

| 中段長度與操作 | 基準中位數（ms） | 候選中位數（ms） | 候選 p95（ms） | 中位數加速 |
| --- | ---: | ---: | ---: | ---: |
| 50,000，全段刪除 | 7,162.706 | 0.285 | 0.305 | 25,175× |
| 50,000，插入 800 | 181.658 | 0.451 | 0.499 | 403× |
| 1,000，插入 800 | 182.725 | 0.015 | 0.016 | 12,494× |
| 1,000，全段替換 | 88.106 | 23.963 | 24.369 | 3.68× |
| 1,000，分開改兩處 | 3.622 | 0.120 | 0.125 | 30.3× |
| 1,000，拒絕歧義刪除 | 0.018 | 0.008 | 0.008 | 2.18× |

17 組中位數均縮短，6 組超過 100×。大幅改善集中在單段插入或刪除，整段替換仍須建立距離表。長度 1,000 的替換即使在最佳化組建中仍約 24 ms。[完整中位數與 p95](../evidence/2026-12-06-source-reconciliation/summary.tsv) · [816 筆原始樣本](../evidence/2026-12-06-source-reconciliation/samples.tsv.gz)

## 行為驗證

- 兩字母組成、長度零到七的所有有序字串對，共 65,025 對。固定獨立的尾端修改後，以另一份程式窮舉所有最長匹配的索引序列，判斷每個來源位置能否唯一確定。
- 長度零到四的所有二字母三方組合共 29,791 組，另有固定種子的 12,000 組編輯。字元包含不同 emoji 的共同代理碼元、組合與分解形式、NUL、CR、LF 和中文字。兩個版本各自與獨立計算的確切輸出或拒絕結果比對。
- 工作量邊界涵蓋單段插入 999／1,000 個碼元，以及左右各有 1,200 個相同碼元時整段替換 446／447 個碼元。兩版均接受 999 與 446，並依相同的 4,000,000 格預算拒絕 1,000 與 447。

## 專案測試

`make format` 檢查了 1,355 個 Swift 檔案，兩個變更的 Swift 原始檔通過嚴格 SwiftLint。22 個直接測試合併與代理碼元的案例全數通過。`make test SHARED_PACKAGE_BUILD=1` 的六個套件合計 1,885 個測試，11 個略過、零失敗。31 個 macOS UI 測試通過，48 個 PerformanceTests 中有 8 個略過、零失敗。

首輪 `make test` 在 App 測試階段失敗，多個測試回報磁碟已滿（`ENOSPC` 或 Cocoa 640）。釋出編譯快取後，使用同一批 Debug 測試產物執行 `test-without-building -only-testing:PlainsongTests`，1,241 個通過、16 個略過、零失敗。這包含雙視窗輸入法提交與重疊編輯拒絕後重試的 App 測試。原指令未執行到的 `make test-preview` 已另外完成，27 個檔案共 283 個測試通過。

演算法及拒絕歧義的理由見[設計紀錄](../decisions/2026-12-06-source-reconciliation.md)。[發行門檻](../release-performance.md)另以按鍵到螢幕顯示的時間評估一般打字，合併器的單次耗時無法代替該項量測。
