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

`noForceUnwrapInTests` stays on. It is not new: 0.62.1 already enabled it, and it found
nothing in this tree. The 0.64.7 version checks more, and finds four force unwraps that
0.62.1 accepted. It rewrites them to `try XCTUnwrap(...)`:

- three `CGDataProvider(...)!` in `ExportPDFPageJoinerTests`;
- one `"<svg/>".data(using: .utf16)!` in `SVGImageValidatorTests`, which also makes that
  test `throws`.

Lint reports five lines, because the added `throws` counts as one. Turning the rule off
would have changed existing policy, since new test code would no longer be checked. The
rewrite also fails better: a nil value now fails that single test with a message, where
a force unwrap crashed the test process and the rest of the bundle did not run.

The change touches 26 files:

- 22 files change only whitespace: continuation indentation, plus one brace moved onto
  its own line.
- 2 files drop 5 redundant `return`s. Four are in the two single-expression
  `#if DEBUG`/`#else` function bodies in `EditorReplaceUIHostedTestSupport`, and one is
  in a switch-expression branch in `IOSWorkspaceSearchTests`.
- 2 test files replace force unwraps as described above.

The structure-rewriting rules can each be reconsidered in a later decision.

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
- Accept the structure-rewriting rules too. Rejected for now: 96 files would change
  instead of 26, including merges of up to seven consecutive guards into one condition
  list.
- Disable `noForceUnwrapInTests` and keep the two test files unchanged (24 files).
  Rejected: it turns off a rule 0.62.1 already enforced, and the force unwraps it
  replaces crash the test process when they fail.
- Keep the Makefile warning-only. Rejected: the warning did not make local lint
  results agree with CI, which was the defect being fixed.
