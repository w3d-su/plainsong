# Share macOS package test builds and admit two hosted shards on main

A push to `main` admits two of the four hosted shards at a time. PRs admit four.
Dispatches accept the `serial_hosted` and `main_pacing` settings from PR #331.
The `changes` job compares the push event's before and after trees, or the PR
merge tree and its first parent. An entirely documentary diff goes straight to
the required gate. Moving a file counts both paths. Missing history and empty
diffs run the suite. Performance logs, retained evidence, third-party licenses
and `agent.md` are build or test inputs.

The packages job previously compiled `MarkdownCore` separately under all six
packages. `make test-packages SHARED_PACKAGE_BUILD=1` creates a disposable Xcode
workspace from the original packages. Each manifest supplies its declared products
and test targets. The scheme also builds regular and executable targets outside
those products, including private modules with no consumers and implicit CLI products.
If an unrelated product and an internal target share a name, Xcode resolves the
scheme entry to the product. SwiftPM builds that individual target by name.
The macOS packages job checks these cases with real compiler errors, then rebuilds
each corrected fixture. The packages' committed lockfiles supply the external
revisions. Conflicting pins, ambiguous test targets, a missing test binary or a
mismatch with the generated `.xctestrun` fail the build. Existing
lanes each select their own test targets with `test-without-building`, and each
package has its own results directory. The runner forwards the package tests'
opt-in diagnostics and measurement parameters into XCTest. Both signed probes
link the same products.
The WorkspaceKit lane covers the export probe's filtered XCTest prerequisite.
Running the export probe independently still executes its filtered tests.

CI restores package checkouts and compiles the workspace once per runner. Local
standalone `swift test` and the default `make test-packages` remain available.
A local shared build can place `PACKAGE_TEST_OUTPUT` under `/private/tmp` when
Xcode's test process cannot load a bundle located inside Documents.

Separate concurrent SwiftPM builds had crashed on the hosted runners. A
multi-root SwiftPM experiment also serialized test lanes on the shared scratch
lock. Xcode's workspace and test plan let the six packages retain their own
target definitions and run each lane against the same build.
