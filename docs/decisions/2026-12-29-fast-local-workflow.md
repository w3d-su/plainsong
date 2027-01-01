# Faster local feedback without weakening review gates

## Decision

Keep the full `make test` and `make verify` gates unchanged in scope, while adding
faster local feedback paths.

- Makefile tool discovery for SwiftFormat is lazy. Non-format targets and recursive
  makes no longer invoke `swiftformat --version` or `uname` while parsing the file.
- A changed hosted XCTest file selects its XCTest classes. Shared helpers and files
  without test methods keep the conservative bundle selection. The selector does not
  forward single methods: it observes passing cases by class, so a method selection
  could never count as run.
- The local `test-hosted` target rejects inherited build-phase and skip variables
  before project generation, so a shell environment cannot silently turn a test
  run into a build-only or narrower run.
- The CI required aggregate includes CodeQL, including manual dispatches, and a
  tooling test now checks that every declared CI job is represented in that gate.
- Explicit `make test-parallel` and `make test-packages-parallel` targets provide
  two package test lanes without changing the serial build or sandbox-probe steps.
  The default `make test` remains single-lane for timing-sensitive checks.
- Hosted local targets use `PLAINSONG_INCREMENTAL_PROJECT=1` so unchanged XcodeGen
  inputs reuse the generated project cache.
- `make test-method TEST_METHOD=Bundle/Class/method` forwards one exact hosted XCTest
  selection. `make test-fast` uses that method when supplied and otherwise delegates
  to the existing changed-file selector.
- The local watcher remembers successful steps inside a failed batch. A later save
  invalidates only the step families affected by the new paths and reruns failed or
  unfinished steps under the existing native lock.
- A focused non-CI hosted selection skips the loopback export recorder only when its
  syntax is complete and it excludes the known recorder-dependent export tests.
  Broad, CI and uncertain selections keep the recorder.
- `make verify` runs cheap checks before the full Mac suite so tooling, typecheck,
  lint, bundle and whitespace failures return earlier.

## Why

The previous local path paid startup overhead for every Make invocation, regenerated
the project during repeated hosted checks, reran successful watcher steps after a
failure, and treated a whole XCTest class as the smallest automatic hosted selection.
The changes reduce feedback time while preserving the complete review and CI gates.

## Alternatives considered

- Making all package tests parallel by default was rejected because the repository's
  timing-sensitive tests can fail when package lanes compete for cores.
- Reusing stale test products without rebuilding was rejected because it can hide
  source changes. `test-method` still uses the normal hosted target and its normal
  build behavior.
- Omitting the export recorder for every focused selection was rejected because an
  unknown or recorder-dependent selection could silently skip a required assertion.
- Adding a Git hook was rejected because it would impose a hidden long-running check
  on every commit. The workflow remains explicit through Make targets.
