# 驗證目前提交的合併器

在含有基準提交 `c7190300` 的 macOS checkout 根目錄執行下列指令。需要 Xcode 和 Python 3。

```sh
sh docs/evidence/2026-12-06-source-reconciliation/replay.sh head
```

`head` 從 Git 讀取執行時的 HEAD 中已提交的 `ExactSourceReconciliation.swift`。
兩版都使用 `c7190300` 的 `ExactSourceText.swift` 與 C 比較函式。
輸出會列出 HEAD 提交、暫存目錄及編譯前核對過的兩個 solver blob。
在 #360 的 `e691f236` 上，候選 blob 應為 `6ae336bf16f14c18558b921fec0ced17be0dc06b`。

腳本比對兩版的對齊與預算結果，驗證 65,025 組對齊、41,791 與 26,641 組三方合併，
並檢查 oracle 的 SHA-256。成功結束後，暫存目錄中的 `summary.tsv` 彙整 17 組操作，
`samples.tsv` 保留 816 筆原始時間，`stress.tsv` 記錄 9 組壓力案例的判定與耗時。

## 重播歷史實驗

`main` 使用 `c7190300` 基準，`original`（預設）使用 `2c421fec` 基準。
兩種模式和 `hosted.sh` 都使用 12 月 6 日的候選 blob `dfda2aed`。
實體鍵盤到畫面的 [Release 驗收](../../release-performance.md) 仍待量測。
