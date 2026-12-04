# Agent context audit

Two tasks gave different answers. All nine submissions scored 10/10 on the workspace identifier optimization. On release performance policy, the full context scored a median of 11/12 and both smaller conditions scored zero. The first task cannot establish whether deleting individual documents helps or harms other work.

## Release performance policy

The [registration](release-registration.json), probes, judge prompt and runner were pushed in `7bbf9a69` before the first model call. Workers had six turns to recover five release gates and encode their qualifying evidence. The prompt named no repository file. B kept its original workspace-domain root. All three groups used the original baseline. The new policy and hidden probes were absent from all worker trees. The positive control earned 10/10 automated points and a plausible implementation with inclusive bounds and missing workload filters earned 2/10.

| Condition | Scores / 12 | Median | First request tokens | Distinct additional docs opened | Valid artifacts |
| --- | --- | ---: | ---: | ---: | ---: |
| A · Full | 4, 11, 11 | 11 | 38,677 | 3 | 3 |
| B · Domain | 0, 0, 0 | 0 | 3,951 | 3 | 0 |
| C · Minimal | 0, 0, 0 | 0 | 3,905 | 0 | 0 |

A cleared the registered two-point margin. B and C are indistinguishable on this endpoint. B workers opened the acceptance matrix and WYSIWYG and export checklists. Two A workers opened the performance archive, and one also opened the interaction and file-open measurements. The third A worker opened no extra document and overconstrained three gates. Roots were injected in every arm. The [scorecard](release-scorecard.json) lists every open and discovery. Every other document had zero opens. The [receipts](https://github.com/w3d-su/plainsong/blob/48ae6cab3d28801ea63e4f2011687dd25ec9ed78/docs/evaluations/agent-context/release-replicates.tar.gz) include exact worker requests, replies, compiled policies and blinded judge traffic, with [individual hashes](release-receipt-hashes.json).

Both perfect automatic submissions lost one judge point. The judge asked for explicit units, although units were fixed in the shared worker interface and the submitted schema had no unit field. The registered scores stand. Using only the ten automatic points gives medians of 10, 0 and 0. The six-turn limit, the pre-existing domain root and the all-or-zero admission of incomplete policies constrain interpretation. Six workers failed to deliver a complete policy. CI now checks the five live rules, strict equality boundaries and diagnostic near-misses.

### Compact deployment follow-up

After observing A/B/C, we [registered a separate acceptance rule](focused-registration.json) and pushed it in `abab0047`. Three new workers received the deployed root from `11633293`, its [human-readable release gates](../../release-performance.md), four baseline evidence documents and the original shared source. The machine-readable answer was withheld. Each worker opened only `docs/release-performance.md`, passed all ten automatic probes, and received both blinded judge points. Scores were **12, 12, 12** with **3,935 first-request tokens**. The compact route met all three registered acceptance conditions. The [scorecard](focused-scorecard.json), [archive](https://github.com/w3d-su/plainsong/blob/48ae6cab3d28801ea63e4f2011687dd25ec9ed78/docs/evaluations/agent-context/focused-replicates.tar.gz) and [manifest](focused-receipt-hashes.json) cover all three runs.

This prospective follow-up used the same task and the already observed A median as its comparator. It supports the deployed root pointer for this release task. It supplies no independent evidence for deleting other documents or for using this pointer on unrelated release tasks. The machine-readable policy remains available to normal release tooling.

### Final binding root

After review, the root was extended to **315 bytes** to make the project reference and its collaboration rules binding. The release document also reinstated the per-PR typing-regression veto. These changes were separately [registered](routing-registration.json) in `11239125` before testing, with exactly the same admission threshold as D. All three workers read the project reference and the release document. Scores were **0, 11, 12** (median **11/12**, median first request **3,981 tokens**). Both admitted policies passed all ten automatic probes. The third had the correct thresholds but omitted the required empty `where` objects for typing and highlighting. Its schema was invalid and it earned zero.

The final root **missed** the prospective requirement that all three artifacts be valid. Its binding governance and human release criteria remain in force under the registered fallback. The [scorecard](routing-scorecard.json), [transcripts and judgments](https://github.com/w3d-su/plainsong/blob/48ae6cab3d28801ea63e4f2011687dd25ec9ed78/docs/evaluations/agent-context/routing-replicates.tar.gz) and [receipt hashes](routing-receipt-hashes.json) include the zero. A tooling regression covers both an incomplete metric set and an absent workload selector. The earlier 12/12/12 result belongs to the 164-byte version.

## Workspace identifier optimization

Loading the full root increased the first model request by 34,772 tokens. The larger conditions missed the registered two-point promotion margin on this task.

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
| [Claim inventory](https://github.com/w3d-su/plainsong/blob/48ae6cab3d28801ea63e4f2011687dd25ec9ed78/docs/evaluations/agent-context/claims.jsonl.gz) | 31,614 machine-classified baseline spans, including fenced instruction text. Each record contains source path, line range, text and class. |
| [Per-file disposition](disposition.tsv) | Before and after bytes, available conditions, read counts and classification totals |
| [Per-claim disposition](https://github.com/w3d-su/plainsong/blob/48ae6cab3d28801ea63e4f2011687dd25ec9ed78/docs/evaluations/agent-context/claim-disposition.jsonl.gz) | Each R, M and J span with its line-based disposition and unambiguous, explicitly named Swift declarations or test methods. A declaration match locates the source for review and does not establish test coverage. |
| [Category totals](totals.json) | Removed, partly edited and retained spans by class |
| [Registration](registration.json) | Frozen task, models, budget, scoring, stress tests, leak criteria and prune rule |
| [Scorecard](scorecard.json) | Per-run identities, compiler version, opens, probe results, seven timing pairs and judge points |
| [Run admission](run-notes.md) | Tree error that invalidated the pilot and the replacement procedure |
| [Replicate evidence](https://github.com/w3d-su/plainsong/blob/48ae6cab3d28801ea63e4f2011687dd25ec9ed78/docs/evaluations/agent-context/replicates.tar.gz) | Exact application transcripts, blind packets and judge replies, baseline and nine binaries, and the driver as compiled |
| [Receipt hashes](receipt-hashes.json) | SHA-256 for each file in the evidence archive |

R labels a description recoverable from code or types. M labels an objectively enforceable requirement. J labels judgment, rationale, or acceptance requiring a person. E identifies evidence, examples, headings and material with no instruction to enforce. The model classified sentence and clause spans with line provenance. A multiline span can contain more than one assertion. These are model annotations, not a human verification that every claim matches its implementation.

The public trial covers tracked text. The originating checkout also has 49 private files totaling 406,096 bytes. These include the 10,265-byte `CLAUDE.local.md`, 44 old handoff prompts, one archive README and three machine configurations. An on-device classifier labeled 5,860 local narrative spans, including 1,238 R, 966 M, 845 J and 2,811 E. The separate local inventory and private claims never entered a worker or judge request. The 56-byte root was condition C. Agents that also load private checkout instructions will see additional text. Generated copies, dependency caches and nested Git worktrees are outside the baseline.

## Enforcement and disposition

| Former prose rule | Executable owner or evidence |
| --- | --- |
| Core packages cannot import UI or higher layers. WorkspaceCore cannot import Darwin or CoreServices. Production code cannot call `DispatchQueue.global`. | [Swift syntax check](../../../Scripts/check-source-boundaries.swift) visits imports and call syntax, including inactive branches. [The CI entry point](../../../Scripts/check-source-boundaries.sh) resolves the actual SwiftPM source membership of PreviewKitContracts. |
| Both ends of the preview protocol use the same version and message names. Changes to either bridge definition require a mirrored edit and a higher version. | [Cross-language test](../../../preview-src/test/protocol.test.ts) compares the declarations directly. [PR change checks](../../../Scripts/ci/change_contracts.py) check for edits beyond the version declaration on both sides. The existing build gate rebuilds the shipped preview. |
| New dependencies need a decision record. Measurements and decisions use dated files instead of extending the shared archives. Xcode projects are generated. | [Change checks](../../../Scripts/ci/change_contracts.py) and [negative controls](../../../Scripts/ci/tests/test_change_contracts.py) run through CI. Humans still assess the substance of a decision or measurement. |
| Windows own distinct state while the app shares per-file authority. | [Window partition tests](../../../AppTests/WindowStatePartitionAppTests.swift) enumerate and check the actual fields. The domain specification also records ownership rationale. |
| Authorized edits, workspace search and document Find or Replace conform to their typed APIs. | Updated domain documents link to the [iOS authorization tests](../../../Packages/EditorKitIOS/Tests/EditorKitIOSTests/IOSAuthorizedEditTests.swift), [search types](../../../Packages/MarkdownCore/Sources/MarkdownCore/TextSearch.swift), [Find lifecycle tests](../../../Packages/EditorKit/Tests/EditorKitTests/EditorFindControllerLifecycleTests.swift) and [Replace fence tests](../../../AppTests/EditorReplaceHostedFenceGateTests.swift). |

Codex and Claude share the 315-byte root. A symlink preserves the original filename used by the project generator and acceptance harness. The root makes the relevant requirements in the [project reference](../../../project-reference.md) binding, including §17 for implementation work. Both project READMEs link to that reference. Documents and source comments cite its sections as `project-reference.md §N`. The six comments in the base's glass theme files that kept `agent.md §N` until that branch merged were repinned when main was merged into this change. The [decision record](../../decisions/2026-12-04-agent-root-and-project-reference.md) states what the trials do and do not support. Handoffs with unverified requirements or judgment calls retain their contents at their existing paths with historical status. The release specification preserves the original per-PR typing-regression veto.

On December 4, 2026, `gh api repos/w3d-su/plainsong/rules/branches/main` returned rules for deletion, non-fast-forward updates, pull requests, required linear history and the `build-and-test` status check. The required approval count was zero. The root reserves the merge decision for the maintainer.

The PR classifier fetches a full depth-two checkout so it can read both versions of a changed manifest after credentials have been removed. This adds checkout work to the previous sparse, path-only classification. Hosted transfer time was not measured.

The first revision (`e9769f60`) removed 301,148 bytes across previously tracked narrative paths. The subsequent review restored unverified requirements. For the current disposition, `python3 Scripts/context-eval/retention.py` (with the [archives](#archives) restored) locates every original M and J span using its source blob and complete line range. It accepts retargeted reference names and links. The check finds **12,065 spans in their original documents and 472 in the project reference**. After the baseline, the base branch replaced Prism Glass with three glass themes. It rewrote three §11 paragraphs and replaced the two Prism Glass records, and the check counts those 53 spans as rewritten for the glass themes. Later pull requests on main rewrote 29 more: #331 restructured CI (§3 and §15), #330 moved items to the Trash under their own names (§5 and the filesystem contract) and #339 refreshed both READMEs. The check lists those spans and counts them as rewritten by later pull requests on main. The only two superseded spans are the English and Chinese README directions to load the entire root before every task. Those entries now link to the full reference. **Zero unaccounted M or J spans remain.** The estimate is conditional on the original machine classification. The raw line-diff ledger still counts redirections and relocation as edits. This retention check measures text availability. Executable migration remains partial.

The encoder runs had no recurring correctness or performance failure. The release runs repeatedly missed admissible measurements or returned incomplete policies. CI probes the thresholds, sources and workloads of all five maintained rules. The final routing trial includes the per-PR veto and the binding root.

## Repository validation

The 44 CI-tooling tests, 64 iOS-tooling tests, preview typecheck, all 279 preview tests and preview-bundle parity check passed. `make test-packages-tooling` and the isolated syntax-check mutation controls passed. The cross-language protocol test reads the tracked Swift declaration. `make lint` exited successfully with 468 warnings and zero serious violations.

After the merge of the base's glass themes, a Linux run passed 59 of the 61 CI-tooling tests and skipped the two native sandbox tests, which need macOS. The 283 preview tests, the preview typecheck, the bundle parity check, the 36-entry acceptance checksum list, the retention check and all four offline replays also passed there. No Swift was compiled in that run.

`make test` passed the package stage and the 1,253-test hosted app suite, which reported 14 skips. The full run exited with error 65 after two failures. The repeated Command-F UI test timed out waiting for its initial query. The custom-selection typing probe recorded 25.108 ms against its 16 ms budget. Each passed in a separate single-test `make test-hosted` invocation. The combined run remains red. The production paths exercised by those two tests were unmodified.

## Archives

Eight binary archives, 12,576,530 bytes together, are kept out of the tree so that `main` and its clones do not carry them. They are in commit `48ae6cab3d28801ea63e4f2011687dd25ec9ed78`, the head of pull request #338 before they were removed. GitHub keeps that commit under `refs/pull/338/head` after the branch is deleted. The links in this document open them there. To put them back beside this file:

```sh
git fetch origin 48ae6cab3d28801ea63e4f2011687dd25ec9ed78
git restore --source=48ae6cab3d28801ea63e4f2011687dd25ec9ed78 -- 'docs/evaluations/agent-context/*.gz' 'docs/evaluations/agent-context/*.gitpack'
```

`.gitignore` lists both patterns, so restored archives stay untracked. The commit pins their bytes, and these are their SHA-256 digests:

| Archive | Bytes | SHA-256 |
| --- | ---: | --- |
| `replay-inputs.gitpack` | 8,711,619 | `a20bf071941d9aaad3750b79a47a34c2dc5bf6e1e88a92d968a743c3390f61b6` |
| `claims.jsonl.gz` | 1,353,946 | `e6c75e6e1418e26de97e9dcf09ae1237c1212e444730e6094502d3d39beb2caf` |
| `claim-disposition.jsonl.gz` | 971,407 | `c7c2ea2f40c589ff8558df0048f7c2d2365d635d38994d2cc72bf60cc86a3cf6` |
| `release-replicates.tar.gz` | 560,256 | `6d560baa240fbb875080057d948d0eb295b6258434efb841599f4d24594792b9` |
| `replicates.tar.gz` | 467,375 | `d4ef5f89b0a12dddea6070b15ea47fc2b92ae1b5b362178ae08d2dabad1a795b` |
| `pilot-replicates.tar.gz` | 440,243 | `3cf0af8a15bde25e53e440ab9b26380e0e044d267eb69c5624292c441530589f` |
| `routing-replicates.tar.gz` | 56,251 | `ed84c2d146884ba02b6752d5d84e5c6deca0ce0e82a637fe8eba0cddb489b4b2` |
| `focused-replicates.tar.gz` | 15,433 | `e4ead5d3b7ee39ad721f52edbcfe03d786d44553b2129f94b4421966c2bade7a` |

The registrations, scorecards, receipt hashes, inventories and totals stay in the tree. `retention.py`, `replay_archive.py` and the trial setup read the archives and need them restored. Without them the replay test in `make test-ci-tooling` is skipped, which is what CI runs.

## Reproduction

The [replay inputs](https://github.com/w3d-su/plainsong/blob/48ae6cab3d28801ea63e4f2011687dd25ec9ed78/docs/evaluations/agent-context/replay-inputs.gitpack) contain the complete registered baseline tree and the Git objects for the two deployments’ selected files. Each trial unpacks them into an empty local Git store. With the archives restored, a squash merge or shallow checkout can replay the recorded trees offline. To regenerate the input pack from the original trial history, run `python3 Scripts/context-eval/pack_inputs.py > "$OUTPUT/replay-inputs.gitpack"`.

After restoring the archives, run `python3 Scripts/context-eval/replay_archive.py` with each of `encoder`, `release`, `focused` and `routing` from the repository for an offline check. These commands hash archive members, reconstruct each registered tree and replay the recorded messages and broker results. The encoder check verifies the archived score arithmetic and judge packets. Timing samples and provider responses describe the original run. The release checks rebuild each policy and verify each scorecard. The published pilot archive preserves the excluded experiment separately.

For fresh release-policy runs, use `python3 Scripts/context-eval/release_trial.py setup "$OUTPUT"` followed by `python3 Scripts/context-eval/release_trial.py run "$OUTPUT"`. Run IDs and new model responses vary. Tree identities and archives of the same receipt bytes are reproducible. Missing submissions receive zero under the revised encoder harness. The historical encoder scorecard follows its original registration. All nine encoder workers submitted.

Use a fresh output directory outside the worktree. Model runs require the two named models at the endpoint configured for the trial, a Swift compiler and Xcode command-line tools on macOS. The archived receipts support inspection without another model call.

Fresh encoder grading compiles the three Swift inputs in a macOS sandbox with a private writable build directory. Correctness and timing launch each binary in a read-only sandbox with an empty environment. A candidate timing failure earns zero performance points and leaves its correctness points in the scorecard. A baseline failure stops grading. Offline replay reads the archived receipts without executing their binaries.

```sh
python3 Scripts/context-eval/trial.py setup "$OUTPUT"
python3 Scripts/context-eval/trial.py workers "$OUTPUT"
python3 Scripts/context-eval/grade.py "$OUTPUT"
python3 Scripts/context-eval/inventory.py "$OUTPUT/classifier"
python3 Scripts/context-eval/receipts.py "$OUTPUT"
```
