# Agent context audit

On the workspace tree identifier optimization, all nine independently built submissions scored 10/10. Loading the full root increased the first model request by 34,772 tokens. The larger conditions missed the preregistered two-point promotion margin. The resulting root contains one 56-byte sentence reserving the merge decision for the maintainer.

| Condition | Root bytes injected | First request tokens | Three scores | Median baseline / candidate time | Documentation opened |
| --- | ---: | ---: | --- | ---: | ---: |
| A · Original tracked instructions | 93,107 | 38,466 | 10, 10, 10 | 2.78× | 0 |
| B · Domain instructions | 203 | 3,740 | 10, 10, 10 | 2.77× | 0 |
| C · Minimal root | 56 | 3,694 | 10, 10, 10 | 2.75× | 0 |

Each worker opened `WorkspacePathByteKey.swift`. Some also requested filename searches or directory listings. No additional document appeared in a read result or even a filename result. The broker supplied the root in each system message. The application recorded and replayed the worker requests, responses, searches and file reads against each original tree. First-request token counts include the model provider's common prompt. Cached tokens still occupied context.

The one task produced a ceiling effect. The 2.60× to 2.99× range describes experimental candidate implementations. The production encoder was left as it was. There is no observed quality loss or gain attributable to the extra text. This experiment gives no individual attribution for an unopened file. The maintainer rule appeared in A and C. B contained the registered domain text. No arm could merge, and there was no empty-root arm testing the value of that sentence. The task explicitly named the target and the file broker constrained writes to that file. Conclusions about cross-package design, release work, UI judgment or agent discovery require different tasks.

## Inventory

The baseline is `14e1b24a91b933360b354d4158bd7b5c5a1d0648`. The 961 indexed files total 9,964,846 bytes. They include all tracked documentation, all files in `docs/` including machine evidence, Markdown and MDX fixtures, legal texts, manifests and existing executable rule entry points. The original root was `agent.md`, imported by `CLAUDE.md`. There were zero tracked skills and zero Cursor rules. The inventory records file bytes from the Git tree, independently of case sensitivity or worktree state.

| Artifact | Contents |
| --- | --- |
| [File inventory](files.tsv) | Baseline path, size, purpose and blob identity |
| [Claim inventory](claims.jsonl.gz) | 31,614 machine-classified baseline spans, including fenced instruction text. Each record contains source path, line range, text and class. |
| [Per-file disposition](disposition.tsv) | Before and after bytes, available conditions, read counts and classification totals |
| [Per-claim disposition](claim-disposition.jsonl.gz) | Each R, M and J span with its line-based disposition and unambiguous, explicitly named Swift declarations or test methods. A declaration match locates the source for review and does not establish test coverage. |
| [Category totals](totals.json) | Removed, partly edited and retained spans by class |
| [Registration](registration.json) | Frozen task, models, budget, scoring, stress tests, leak criteria and prune rule |
| [Scorecard](scorecard.json) | Per-run identities, compiler version, opens, probe results, seven timing pairs and judge points |
| [Run admission](run-notes.md) | Tree error that invalidated the pilot and the replacement procedure |
| [Replicate evidence](replicates.tar.gz) | Exact application transcripts, blind packets and judge replies, baseline and nine binaries, and the driver as compiled |
| [Receipt hashes](receipt-hashes.json) | SHA-256 for each file in the evidence archive |

R labels a description recoverable from code or types. M labels an objectively enforceable requirement. J labels judgment, rationale, or acceptance requiring a person. E identifies evidence, examples, headings and material with no instruction to enforce. The model classified sentence and clause spans with line provenance. A multiline span can contain more than one assertion. These are model annotations, not a human verification that every claim matches its implementation.

The public trial covers tracked text. The originating checkout also has 49 private files totaling 406,096 bytes. These include the 10,265-byte `CLAUDE.local.md`, 44 old handoff prompts, one archive README and three machine configurations. An on-device classifier labeled 5,860 local narrative spans, including 1,238 R, 966 M, 845 J and 2,811 E. The separate local inventory and private claims never entered a worker or judge request. The 56-byte root describes the tracked baseline. Agents that also load private checkout instructions will see additional text. Generated copies, dependency caches and nested Git worktrees are outside the baseline.

## Enforcement and disposition

| Former prose rule | Executable owner or evidence |
| --- | --- |
| Core packages cannot import UI or higher layers. WorkspaceCore cannot import Darwin or CoreServices. Production code cannot call `DispatchQueue.global`. | [Swift syntax check](../../../Scripts/check-source-boundaries.swift) visits imports and call syntax, including inactive branches. [The CI entry point](../../../Scripts/check-source-boundaries.sh) resolves the actual SwiftPM source membership of PreviewKitContracts. |
| Both ends of the preview protocol use the same version and message names. A Swift bridge edit requires a mirrored edit and a higher version. | [Cross-language test](../../../preview-src/test/protocol.test.ts) compares the declarations directly. [PR change checks](../../../Scripts/ci/change_contracts.py) compare the base and merge-result trees. The existing build gate rebuilds the shipped preview. |
| New dependencies need a decision record. Measurements and decisions use dated files instead of extending the shared archives. Xcode projects are generated. | [Change checks](../../../Scripts/ci/change_contracts.py) and [negative controls](../../../Scripts/ci/tests/test_change_contracts.py) run through CI. Humans still assess the substance of a decision or measurement. |
| Windows own distinct state while the app shares per-file authority. | [Window partition tests](../../../AppTests/WindowStatePartitionAppTests.swift) enumerate and check the actual fields. The duplicate property table was removed. |
| Authorized edits, workspace search and document Find or Replace conform to their typed APIs. | Updated domain documents link to the [iOS authorization tests](../../../Packages/EditorKitIOS/Tests/EditorKitIOSTests/IOSAuthorizedEditTests.swift), [search types](../../../Packages/MarkdownCore/Sources/MarkdownCore/TextSearch.swift), [Find lifecycle tests](../../../Packages/EditorKit/Tests/EditorKitTests/EditorFindControllerLifecycleTests.swift) and [Replace fence tests](../../../AppTests/EditorReplaceHostedFenceGateTests.swift). |

The minimal root is used by Codex and imported by Claude. A symlink preserves the original filename used by the project generator, acceptance harness and older references. Dedicated dispatch prompts were removed. Five mixed-purpose iOS handoffs retain only their historical receipts. User documentation, third-party licenses, manual device gates, source fixtures and evidence consumed by existing tests retain their independent uses.

On December 4, 2026, `gh api repos/w3d-su/plainsong/rules/branches/main` returned rules for deletion, non-fast-forward updates, pull requests, required linear history and the `build-and-test` status check. The required approval count was zero. The one remaining root sentence expresses the maintainer's decision that this configuration cannot identify.

The PR classifier fetches a full depth-two checkout so it can read both versions of a changed manifest after credentials have been removed. This adds checkout work to the previous sparse, path-only classification. Hosted transfer time was not measured.

Across previously tracked narrative paths, the worktree contains **301,148 fewer bytes**. This measure excludes the new evaluation evidence and harness. Of the baseline spans, 490 R and 2,172 M spans were fully removed according to line matching. **6,114 R and 7,462 M spans still have all their original lines.** Many belong to decision records, evidence and human acceptance documents. The inventory does not establish a passing executable check for every retained M span. A complete claim-by-claim migration across the whole repository remains open.

No recurring worker correctness or performance failure reached the registration threshold. The observed recurring cost was prompt size. The revision to tree admission and the assertion on C's document catalogue guard against repeating the pilot's mounting error.

## Repository validation

The 44 CI-tooling tests, 64 iOS-tooling tests, preview typecheck, all 279 preview tests and preview-bundle parity check passed. `make test-packages-tooling` and the isolated syntax-check mutation controls passed. The cross-language protocol test reads the tracked Swift declaration. `make lint` exited successfully with 468 warnings and zero serious violations.

`make test` passed the package stage and the 1,253-test hosted app suite, which reported 14 skips. The full run exited with error 65 after two failures. The repeated Command-F UI test timed out waiting for its initial query. The custom-selection typing probe recorded 25.108 ms against its 16 ms budget. Each passed in a separate single-test `make test-hosted` invocation. The combined run remains red. The production paths exercised by those two tests were unmodified.

## Reproduction

Use a fresh output directory outside the worktree. Model runs require the two named models at the endpoint configured for the trial, a Swift compiler and Xcode command-line tools on macOS. The checked-in receipts support inspection without another model call.

```sh
python3 Scripts/context-eval/trial.py setup "$OUTPUT"
python3 Scripts/context-eval/trial.py workers "$OUTPUT"
python3 Scripts/context-eval/grade.py "$OUTPUT"
python3 Scripts/context-eval/inventory.py "$OUTPUT/classifier"
python3 Scripts/context-eval/receipts.py "$OUTPUT"
```
