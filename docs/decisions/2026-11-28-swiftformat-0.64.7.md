# SwiftFormat pin moves to 0.64.7 and the Makefile downloads the pinned binary locally

The SwiftFormat pin was 0.62.1 while Homebrew locally installed 0.64.x, so `make lint`
reported dozens of violations on a tree CI considered clean and neither result could be
trusted locally. The pin now moves to 0.64.7 (the current release) in
`.github/workflows/ci.yml` and the Makefile, and the tree was reformatted with that
binary in the same change.

SwiftFormat 0.63/0.64 added default-enabled rules that rewrite statement structure
rather than layout: `repeatedGuard` (376 hits here, merging runs of same-body guards
into one long condition list), `extensionAttributes` (22), `nestedIf` (11),
`noForceUnwrapInTests` (5, rewriting test force unwraps) and `contentBuilder` (1). They
are disabled in `.swiftformat` alongside the existing `wrapIfStatementBodies` and
`wrapIfExpressionBodies`, following the repository's standing choice to keep its
established layout until a deliberate migration. What remains is pure formatting —
the 0.63 `indent` continuation-alignment change, `wrap` and six redundant-`return`
removals in single-expression closures — across 24 files; of the 21 not entangled with other in-flight work,
19 are token-identical apart from whitespace and the other two differ only by those
redundant-`return` removals. The structure-rewriting rules can be
reconsidered one at a time in later decisions.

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
- Accept the new structure-rewriting rules. Rejected for now: 97 files change instead
  of 24, including merges of up to seven consecutive guards into one condition list,
  and the rewrite of test force unwraps is a semantic style choice, not formatting.
- Keep the Makefile warning-only. Rejected: the warning did not make local lint
  results agree with CI, which was the defect being fixed.
