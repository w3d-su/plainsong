# iOS 效能量測（I3）

日期：2026-11-15。工具：App 內建的 Performance Probe
（`AppIOS/Features/PerformanceProbe`）。設計與限制見
[決策紀錄](../decisions/2026-11-15-ios-performance-probe.md)。

每一項在實機上量過並記錄之前都是 **OPEN**。模擬器的數字只能當診斷。

## 它量什麼

| 指標 | 意義 | [發布效能預算](../release-performance.md) |
|---|---|---|
| Insert | 插入呼叫返回 | — |
| Commit | 主執行緒完成該次編輯的版面、繪製與送出 | 16 ms |
| Refresh | commit 之後第一次螢幕更新 | — |
| Highlight | 該次按鍵的可視範圍上色完成 | 50 ms |
| Preview render | 交給 JavaScript 到 `renderComplete`，不含 150 ms 防抖 | p95 < 100 ms（預覽可見的 100 KB Markdown 文件） |

**Commit 不等於「按鍵到畫面」。** 字實際亮在面板上的時間通常比 Refresh 再晚一次螢幕
更新，App 內部量不到。所以 Commit 的 p95 低於 16 ms 表示 App 沒有拖慢那一格，不能
單獨關閉「按鍵到畫面 16 ms」這個關卡。

沒有量的：注音／拼音的組字過程（工具打的是字母 `x`）、開檔時間。

## 量之前

- 用 Release 建置（驗收包裡的 IPA 就是）。Debug 建置的報告會被標成不可採用。
- 關閉低耗電模式，拔掉充電線後等機器不燙，關掉其他 App。
- 這台 Mac 上若正在跑 Xcode 建置或模擬器，而裝置是接著線的，先等它們結束。
- 只用測試素材的**拷貝**。工具會在文件裡打字再刪掉，檔案會被自動儲存。

## 步驟

每台裝置做一輪，共六次量測：

1. 開啟 `perf-100kb.md`，點一下編輯區讓鍵盤出現。iPad 請用並排版面，讓預覽也在畫面上。
2. Settings → 捲到最下面 → 連點 **Version** 那一列五下 → 出現 **Performance Probe** → 點它。
3. Caret 選 **Start**，按 **Start**。過程約 30–40 秒，期間不要碰螢幕。
4. 結束後按 **Share Report**，把 JSON 存到「檔案」或 AirDrop 到 Mac。
5. 按 **Run Again**，Caret 依序改成 **Middle**、**End** 各做一次。
6. 換開 `large-1mb.md`，重做 3–5。

面板上若出現黃色警告（低耗電、過熱、樣本不足、文件沒有還原），那一次不算，排除原因後
重做。「文件沒有還原」請另外回報，並把那個檔案丟掉換一份新的拷貝。

量 `perf-100kb.md` 且預覽在畫面上時，面板若出現「N preview renders timed out.」，
那一次沒有預覽判定，也要重做。逾時那次的 JSON 請留著一起交回。

## 回報與記錄

把六個 JSON 檔交回來即可，不必自己整理。每個檔已含裝置型號、系統版本、熱狀態、畫面
更新率、文件雜湊與全部原始樣本。

結果記為 `docs/perf/<日期>-ios-device-<裝置>.md`（格式見 `docs/perf-log.md` 開頭），
原始 JSON 放 `docs/ios/evidence/device-pass-<日期>/`，再更新
`docs/release-1.0-scope.md` §3 的 Performance 列。

## 怎麼讀結果

- `budgets` 只列出有樣本且適用預算的指標。p95 必須嚴格低於門檻，等於門檻也算超標。
- `preview render` 以開始量測前的 UTF-8 內容判定工作量。100 KB 指 100,000 bytes，
  也包含專案的 `perf-100kb.md`（91,486 bytes，SHA-256 須與[素材清單](../../IOSAcceptanceTests/Resources/acceptance-resource-manifest.txt)一致）。
  文件必須是 Markdown，拷貝可以改名，但要保留 `.md` 或 `.markdown`。探針暫時插入的字元不計入。
- MDX 沒有預覽判定。MDX 語法錯誤也會送出 `renderComplete`，畫面仍是上一次成功的內容加上錯誤訊息，
  量到的時間不代表轉譯完成。
- `highlightMissing` 是等待時間內沒有上色完成的按鍵數。不為零表示上色慢於等待上限
  （預設 500 ms）或被後續按鍵取代，要看原始樣本。
- 探針在每次預覽取樣前、等待期間與回報完成時檢查窗格。只要有一次隱藏，
  `environment.previewWasVisible` 就是 `false`。iPhone 原始碼模式的預覽仍掛在視窗中，
  也算隱藏。窗格尚未配置版面、面積為零或完全被裁掉時同樣算隱藏。
  舊報告只在結束時檢查視窗掛載，無法據此確認取樣期間的可見性。
- 預覽隱藏、文件是 MDX 或大小不符時，`preview` 原始樣本、`previewRender` 統計和
  `previewTimeouts` 仍供診斷。`budgets` 省略整組預覽判定，輸入與上色照常評估。
  取樣不完整時也一樣。缺少預覽判定時，該關卡仍為 OPEN。
- 取樣不完整指 `preview` 的筆數少於 `configuration.previewSampleCount`（預設 20）。
  逾時的那次預覽沒有樣本，連續三次逾時就停止取樣。少掉的多半是最慢的幾次，只看剩下的
  樣本會偏向通過，所以逾時一次就不判定。
- 每筆預覽樣本還要對上該次暫時插入後的文件 revision。single-flight 中延後或被更新內容取代的舊 `renderComplete` 會留在原始診斷資料之外，不會冒充本次取樣。
- `frameIntervalMilliseconds` 約 16.7 表示這次以 60 Hz 取樣。iPhone 即使是 120 Hz 面板
  也是如此，因為 App 沒有在 Info.plist 要求更高更新率。
- `large-1mb.md` 驗的是內容正確與能否順暢編輯，不套用 100 KB 的預覽預算。
