# SwiftFormat pin moves to 0.64.7 and the Makefile downloads the pinned binary locally

The SwiftFormat pin was 0.62.1 while Homebrew locally installed 0.64.x, so `make lint`
reported dozens of violations on a tree CI considered clean and neither result could be
trusted locally. The pin now moves to 0.64.7 (the current release) in
`.github/workflows/ci.yml` and the Makefile, and the tree was reformatted with that
binary in the same change.

Between 0.62.1 and 0.64.7, SwiftFormat added five rules that are enabled by default and
rewrite statement structure rather than layout. Counted on this tree:

- `repeatedGuard` merges consecutive guards that have the same body into one condition
  list (377 hits in 70 files).
- `extensionAttributes` hoists common member attributes onto the extension (24 hits).
- `nestedIf` merges nested `if` statements (11 hits).
- `contentBuilder` changes one SwiftUI result-builder attribute (1 hit).
- `redundantEnumerated` removes `.enumerated()` when the index is unused, so
  `for (_, element) in elements.enumerated()` becomes `for element in elements`. Nothing
  in the tree triggers it today, but it would rewrite new code.

All five are disabled in `.swiftformat`, together with the existing
`wrapIfStatementBodies` and `wrapIfExpressionBodies` exceptions. That follows the
repository's standing choice to keep its established layout until a deliberate migration.

`noForceUnwrapInTests` is different. It was already enabled in 0.62.1 and found nothing in
this tree. The 0.64.7 version reports five force unwraps that 0.62.1 accepted, in
`ExportPDFPageJoinerTests` and `SVGImageValidatorTests`, and rewrites them to use
`XCTUnwrap`. This change disables it too, which changes existing policy: the rule no
longer checks new test code. Keeping it on would have rewritten those two test files in
this change. That rewrite changes how the tests fail rather than how they are laid out,
so it belongs in its own decision.

What remains is formatting only, across 24 files:

- 22 files change only whitespace: continuation indentation, plus one brace moved onto
  its own line.
- 2 files drop 5 redundant `return`s. Four are in the two single-expression
  `#if DEBUG`/`#else` function bodies in `EditorReplaceUIHostedTestSupport`, and one is
  in a switch-expression branch in `IOSWorkspaceSearchTests`.

The structure-rewriting rules, and turning `noForceUnwrapInTests` back on, can each be
reconsidered in later decisions.

Local version drift is removed rather than warned about. `make lint`/`make format` run
the pinned release: when the swiftformat on PATH already reports the pinned version
(CI's install step arranges this) it is used directly, otherwise `make` downloads the
release asset once into `.tools/` (gitignored), verifies the zip against the SHA-256
pinned next to the version — matching GitHub's published asset digest — and checks the
binary's reported version, mirroring the CI install step. The macOS asset is a universal
binary; the x86_64 Linux asset covers CI and Linux development. Homebrew's swiftformat
no longer affects lint results, so `brew upgrade` cannot turn local lint red. SwiftLint
stays on Homebrew locally with the existing drift warning: it only lints, so a version
difference warns rather than rewrites, and it has not caused drift failures.

The `SWIFTFORMAT_COMPAT_FLAGS` detection is gone. The pinned binary always recognizes
every disabled rule, and the disable list now lives in `.swiftformat` where editor
integrations and manual runs pick it up too.

Alternatives considered:

- Keep 0.62.1 and pin local tools down with mise or a Homebrew tap. Rejected: 0.62.1
  ages out of the runners' reach for no benefit, and a second version manager is one
  more tool every contributor must install; the download needs only curl and unzip.
- Accept the structure-rewriting rules and keep `noForceUnwrapInTests` on. Rejected for
  now: 96 files would change instead of 24, including merges of up to seven
  consecutive guards into one condition list. The test force-unwrap rewrite is a choice
  about test style, not formatting. Keeping only `noForceUnwrapInTests` on would change
  26 files.
- Keep the Makefile warning-only. Rejected: the warning did not make local lint
  results agree with CI, which was the defect being fixed.
