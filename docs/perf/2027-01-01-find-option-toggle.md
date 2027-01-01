# A Find option toggle without the typing wait

- Date: 2027-01-01 (UTC+8)
- Commit: main `b66d5362` plus this change. "Before" is the same source with
  `EditorFindScheduleReason.waitsForTyping` returning true for every reason, which is what main does.
- Environment: Apple M1 Pro, 16 GB, macOS 27.0, arm64. Other builds ran on the Mac at the same time, with
  a one-minute load of 224 to 269.
- Build: Debug configuration with `-O` and whole-module compilation.
- Procedure: a temporary test, not committed, switched Match Case ten times per query through
  `AppState.setEditorFindMatchCase` on `Fixtures/large-1mb.md`, with the production wait. The order was
  before, after, after, before.
- Result: Match Case and Whole Word no longer wait 150 ms. What is left is the search itself, which this
  change does not touch.

## Results

Milliseconds from the toggle to the applied result, as the medians of the two runs. Half of the
toggles turn Match Case on and half turn it off.

| Query in the 1 MB document | Matches | Before | After |
|---|---|---:|---:|
| `plainsong-f2-zero-hit` | none | 158.0, 159.8 | 3.1, 5.0 |
| `generated sections: 1274` | 1 | 175.5, 177.1 | 10.6, 10.8 |
| `section` | 7,645 with Match Case, 10,000 (the limit) without | 231.0, 233.9 | 79.6, 73.9 |

Two earlier runs of the new version under a lower load gave 2.6, 9.7 and 64.1, and 2.5, 9.1 and 74.8.

Typing was not measured. Typing a query and editing the document keep their wait.
