# 過期版本的替換與合併

`main` 在 `c7190300d5956f7668ce1a39a5798f2045f3da47` 已含 #351 與 #343。本次只更動 MarkdownCore 的 `ExactSourceReconciliation.swift`。以相同第一方實作檔計算，該檔從 230 行減至 182 行，全案 665 檔從 115,818 行減至 115,770 行。#351 之前該檔為 370 行，兩次改動合計縮短 50.8%。

## 直接與 main 比較

在同一台 Apple M1 Pro、16 GiB、macOS 27.0（26A428）、Xcode 27.0（27A5194q）上，以 `swiftc -O -whole-module-optimization` 編譯相同輸入。`main` 合併器的 blob 為 `f73b4997aa057ebdbd01419e914b8327937e1da5`，候選為 `dfda2aedf12fcb08d4af00768562bc5b3e3e101c`。`ExactSourceText` 與 C 比較函式在兩版相同。每組每版交錯啟動四次，每次量六筆，保留全部原始資料，統計排除每次的首筆。

| 過期編輯 | main 中位數 | 候選中位數 | 候選 p95 | 加速 |
| --- | ---: | ---: | ---: | ---: |
| 替換 1,000 個碼元 | 28.661 ms | 0.0245 ms | 0.0317 ms | 1,170× |
| 替換 200 個碼元 | 1.3004 ms | 0.00675 ms | 0.0284 ms | 193× |
| 1,000 個碼元中分開修改兩處 | 0.1245 ms | 0.0364 ms | 0.1254 ms | 3.42× |
| 刪除 50,000 個碼元 | 0.3013 ms | 0.2809 ms | 0.3603 ms | 1.07× |

17 組中位數皆下降，2 組超過 100×。這是已有 #351 的 `main` 再向前的差異。以更早的 `2c421fec` 為基準，則有 8 組超過 100×。每組操作均驗證合併結果或拒絕結果。[本次 816 筆樣本](../evidence/2026-12-06-source-reconciliation/main-samples.tsv.gz) · [全 17 組中位數與 p95](../evidence/2026-12-06-source-reconciliation/main-summary.tsv) · [原始基準、額外壓力與正確性測量](2026-12-06-source-reconciliation.md)

## App 的發佈入口

從相同的 `c7190300` 建置兩個 Release App，開啟測試掛鉤，保留 `-O` 最佳化。用兩個視窗的編輯順序建立過期快照，在真實的 `sourceContract.publish` 呼叫兩端計時。每筆核對接受狀態、版本只遞增一次，以及兩個編輯都出現在最後的文字中。四次啟動依 `A B B A` 交錯，每種操作每次量三筆，排除各次的首筆後每版各四筆。

| 過期編輯 | main 中位數 | 候選中位數 | 候選範圍 | 加速 |
| --- | ---: | ---: | ---: | ---: |
| 替換 1,000 個碼元 | 24.637 ms | 0.0580 ms | 0.0543–0.0675 ms | 424× |
| 刪除 50,000 個碼元 | 0.358 ms | 0.311 ms | 0.298–0.320 ms | 1.15× |

兩版各有兩個獨立的測試宿主啟動；改善集中在 #351 後仍然昂貴的替換。這個計時在發佈回傳即結束。[24 筆 App 發佈樣本](../evidence/2026-12-06-source-reconciliation/main-publications.tsv)

## 一般打字

在本 PR 的基準 `c7190300` 上重建兩版 Release App，每次啟動前等待 15 秒，交錯量測 16 輪。基準與候選各八輪，一分鐘負載中位數分別為 20.49 和 18.57。所有輪次均通過宿主斷言。普通輸入中位數由 6.991 降至 6.745 ms，括號輸入由 5.945 降至 5.384 ms，每輪最慢的組字更新由 7.707 降至 7.448 ms。候選的單輪普通輸入最大值為 7.929 ms，基準為 7.711 ms。[本 PR 的 16 輪原始數值](../evidence/2026-12-06-source-reconciliation/main-typing-spaced.tsv)

在以原始基準 `2c421fec` 建置的 Release App 中，只替換合併器，對 1 MiB 文件連續交錯執行 16 輪。基準與候選的一分鐘系統負載中位數為 59.24 與 55.20。普通輸入的中位數由 6.410 升至 7.355 ms，括號輸入由 6.533 升至 8.702 ms，每輪最慢的組字更新由 6.591 升至 8.160 ms。候選有一輪組字達 16.284 ms，該輪 XCTest 失敗，其餘 15 輪通過。這些時間涵蓋 App 編輯器更新。最新版本的普通輸入不呼叫本次修改的合併器。這次受負載影響的樣本尚不足以判定按鍵到畫面的發行門檻。[16 輪原始數值](../evidence/2026-12-06-source-reconciliation/typing-original-frontier.tsv)

另外嘗試記錄送入 App 的按鍵事件到 WindowServer 顯示文字的時間。Release 測試宿主的 `CGPreflightScreenCaptureAccess()` 回傳 `false`，首輪因此略過，取得零筆畫面樣本。按鍵到螢幕的發行門檻仍待驗證。

## 重播

```sh
evidence=docs/evidence/2026-12-06-source-reconciliation
lock=/private/tmp/plainsong-xcodebuild-test.lock
/usr/bin/lockf -k "$lock" sh "$evidence/replay.sh" main
/usr/bin/lockf -k "$lock" bash "$evidence/hosted.sh"
```

`hosted.sh` 輸出基於 `c7190300` 的兩組 Release App 以及 `publications.tsv`。下列指令使用它印出的 `Hosted replay directory` 作為 `hosted_dir`。`typing.sh` 檢查 16 次啟動的文字、版本、普通輸入、括號與組字。

```sh
TYPING_REST_SECONDS=15 /usr/bin/lockf -k "$lock" bash "$evidence/typing.sh" "$hosted_dir"
```
