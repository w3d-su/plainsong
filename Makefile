# Plainsong build entry points (agent.md §15).
# Requires: Xcode 16+, Homebrew. Run `make bootstrap` once after cloning.

XCODE_RESULT_BUNDLE ?=
XCODE_DERIVED_DATA ?=
XCODE_ARTIFACT_DIR ?=
XCODE_TEST_TARGETS ?=
XCODE_SKIP_TESTS ?=
SWIFTFORMAT_CACHE ?=

PACKAGES := MarkdownCore EditorKit PreviewKit WorkspaceKit
PORTABLE_PACKAGES := SyntaxKit WorkspaceCore
TEST_PACKAGES := $(PACKAGES) $(PORTABLE_PACKAGES)
# How many test lanes `make test-packages` runs at once. 1 runs everything in order
# with live output. CI passes 3, one per runner core (.github/workflows/ci.yml).
# Above 1, the wall-clock budgets that fail a test off CI
# (PerformanceBudgetAssertion) are measured while the other lanes run.
TEST_PACKAGES_JOBS ?= 1
# The test lanes of `make test-packages`. A lane runs its steps in the order written,
# and lanes may run side by side. The sandbox probes compile inside WorkspaceKit's
# .build and run serially after every lane finishes so no timed test runs beside a
# compiler.
TEST_LANES := preview editor core
TEST_LANE_preview := package-test-PreviewKit
TEST_LANE_editor := package-test-EditorKit test-packages-tooling
TEST_LANE_core := package-test-MarkdownCore package-test-WorkspaceKit \
	package-test-SyntaxKit package-test-WorkspaceCore
# IOSAcceptanceTests is lane 11's dir and does not exist yet; wildcard keeps the
# list valid before it lands and picks it up automatically once it does.
SWIFT_FORMAT_PATHS := App AppTests AppIOS AppIOSTests Packages PerformanceTests PlainsongUITests Scripts $(wildcard IOSAcceptanceTests)
# SwiftFormat 0.62 enabled these wrapping rules by default. Keep the repository's
# existing 0.61 layout until a deliberate repo-wide migration, without breaking
# older SwiftFormat versions that do not recognize the rule names.
SWIFTFORMAT_COMPAT_FLAGS := $(shell swiftformat --rules 2>/dev/null | grep -q wrapIfStatementBodies && echo --disable wrapIfStatementBodies,wrapIfExpressionBodies)
# CI installs exactly these releases (.github/workflows/ci.yml). Local Homebrew
# installs cannot pin, so `make lint`/`make format` only warn on drift; treat CI as
# authoritative when local and CI lint results disagree.
SWIFTFORMAT_VERSION := 0.62.1
SWIFTLINT_VERSION := 0.65.1

.PHONY: bootstrap generate build test test-packages test-packages-tooling test-packages-sandbox test-hosted test-hosted-build test-hosted-shard test-preview test-f2-tooling format lint lint-style check-preview-layering preview-bundle release clean swiftformat-version-check

swiftformat-version-check:
	@actual="$$(swiftformat --version 2>/dev/null || echo missing)"; \
	if [ "$$actual" != "$(SWIFTFORMAT_VERSION)" ]; then \
		echo "warning: local swiftformat is $$actual; CI pins $(SWIFTFORMAT_VERSION), so lint results may differ from CI" >&2; \
	fi
	@actual="$$(swiftlint --version 2>/dev/null || echo missing)"; \
	if [ "$$actual" != "$(SWIFTLINT_VERSION)" ]; then \
		echo "warning: local swiftlint is $$actual; CI pins $(SWIFTLINT_VERSION), so lint results may differ from CI" >&2; \
	fi

bootstrap:
	brew install xcodegen swiftformat swiftlint node
	cd preview-src && npm ci

# Also installs the committed package pins (Package.resolved) into the project.
generate:
	Scripts/generate-project.sh

build: generate
	xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug $(if $(XCODE_DERIVED_DATA),-derivedDataPath "$(XCODE_DERIVED_DATA)") build

# CI runs these groups as parallel jobs (.github/workflows/ci.yml); locally
# `make test` still runs all of them in sequence.
test: test-packages test-hosted test-preview

# Every package's tests are built one package at a time before any test runs (each
# `swift build` already uses all cores, and running three `swift build`s at once hit
# the same SwiftPM `build-delegate` segfault as `swift test` without `--skip-build`),
# then the lanes above run side by side (Scripts/run-test-lanes.py; TEST_PACKAGES_JOBS),
# and then the sandbox probes run serially so no test is timed beside a compiler
# (`swift build`/`swiftc`).
# generate: the sandbox probes sign with the XcodeGen-generated
# App/Plainsong.entitlements.
test-packages: check-test-package-lanes generate
	python3 Scripts/run-test-lanes.py --jobs 1 $(addprefix package-build-,$(TEST_PACKAGES))
	python3 Scripts/run-test-lanes.py --jobs $(TEST_PACKAGES_JOBS) $(addprefix test-packages-lane-,$(TEST_LANES))
	$(MAKE) test-packages-sandbox

package-build-%:
	cd Packages/$* && swift build --build-tests

# `--skip-build` runs the test products `package-build-%` already built and skips
# `swift test`'s `Building for debugging...` phase, where `swift-package` segfaulted on CI.
# Run `make package-build-<name>` first when invoking `package-test-<name>` on its own.
package-test-%:
	@echo "==> swift test: $*"
	cd Packages/$* && swift test --skip-build

# One `$(MAKE) <step>` line per step of the lane.
define newline


endef
test-packages-lane-%:
	$(foreach step,$(TEST_LANE_$*),$(MAKE) $(step)$(newline))

# A package that no lane tests would be built and never run.
laned_packages := $(patsubst package-test-%,%,$(filter package-test-%,$(foreach lane,$(TEST_LANES),$(TEST_LANE_$(lane)))))
laned_tooling := $(filter test-packages-tooling,$(foreach lane,$(TEST_LANES),$(TEST_LANE_$(lane))))
.PHONY: check-test-package-lanes
check-test-package-lanes:
ifneq ($(sort $(laned_packages)),$(sort $(TEST_PACKAGES)))
	$(error TEST_LANE_* must name package-test-<package> for each of: $(TEST_PACKAGES). Found: $(laned_packages))
endif
ifneq ($(words $(laned_packages)),$(words $(TEST_PACKAGES)))
	$(error A package is in two test lanes: $(laned_packages))
endif
ifneq ($(words $(laned_tooling)),1)
	$(error TEST_LANE_* must include test-packages-tooling exactly once. Found: $(laned_tooling))
endif

test-packages-tooling:
	$(MAKE) test-f2-tooling
	python3 Scripts/test-preview-webview-layering.py
	python3 Scripts/test-run-test-lanes.py
	Scripts/check-sparkle-layering.sh
	Scripts/check-shipped-update-configuration.sh --self-test
	Scripts/release-version.sh --self-test

# Needs `make generate` first when run on its own (see test-packages).
test-packages-sandbox:
	Scripts/check-export-sandbox-root.sh
	Scripts/check-single-file-save-sandbox.sh

# XCODE_TEST_TARGETS="PlainsongTests" (space-separated bundle names) runs a subset.
test-hosted: generate
# TEST_RUNNER_ vars are forwarded by xcodebuild into the xctest process env,
# which does not inherit the shell env; without this, PerformanceTests'
# isContinuousIntegration check never sees CI and hosted-runner WebKit timing
# variance fails budgets that are informational-only on CI (risk R15).
	TEST_RUNNER_CI="$${CI:-}" XCODE_RESULT_BUNDLE="$(XCODE_RESULT_BUNDLE)" \
	    XCODE_DERIVED_DATA="$(XCODE_DERIVED_DATA)" XCODE_ARTIFACT_DIR="$(XCODE_ARTIFACT_DIR)" \
	    XCODE_TEST_TARGETS="$(XCODE_TEST_TARGETS)" \
	    Scripts/run-hosted-tests.sh

# CI's two halves of test-hosted: one job builds every bundle, and each shard runs
# XCODE_TEST_TARGETS minus XCODE_SKIP_TESTS from those products, without the project.
test-hosted-build: generate
	XCODE_TEST_PHASE=build XCODE_DERIVED_DATA="$(XCODE_DERIVED_DATA)" XCODE_ARTIFACT_DIR="$(XCODE_ARTIFACT_DIR)" \
	    Scripts/run-hosted-tests.sh

test-hosted-shard:
	XCODE_TEST_PHASE=test TEST_RUNNER_CI="$${CI:-}" XCODE_RESULT_BUNDLE="$(XCODE_RESULT_BUNDLE)" \
	    XCODE_DERIVED_DATA="$(XCODE_DERIVED_DATA)" XCODE_ARTIFACT_DIR="$(XCODE_ARTIFACT_DIR)" \
	    XCODE_TEST_TARGETS="$(XCODE_TEST_TARGETS)" XCODE_SKIP_TESTS="$(XCODE_SKIP_TESTS)" \
	    Scripts/run-hosted-tests.sh

test-preview:
	cd preview-src && npm test

test-f2-tooling:
	/usr/bin/env PYTHONPATH=Scripts /usr/bin/python3 -m unittest discover -s Scripts/editor_find_f2_evidence_tests -t Scripts -p 'test_*.py' -v
	Scripts/check-editor-find-f2-tooling-inventory.py
	Scripts/check-editor-find-f2-retained-evidence.py $(CURDIR)/docs/evidence/editor-find-f2-c871ddf-retained-pack --allow-partial --expected-inventory-sha256 23d3ec514e1a99f65093dede22af190dece22a936d56e999c2bf0740b5bb50bd

preview-bundle:
	cd preview-src && npm run build

# The app ships the committed App/Resources/preview/, not preview-src/. Fails when a
# rebuild from preview-src/ (after `npm ci`) differs from what is committed.
.PHONY: check-preview-bundle
check-preview-bundle: preview-bundle
	@changed="$$(git status --porcelain -- App/Resources/preview)"; \
	if [ -n "$$changed" ]; then \
		echo "error: App/Resources/preview is not the build of preview-src; run 'make preview-bundle' and commit the result:" >&2; \
		echo "$$changed" >&2; \
		exit 1; \
	fi; \
	echo "preview bundle is current"

# Signed/notarized DMG (docs/release-engineering-plan.md P1-P3).
# Requires PLAINSONG_SIGNING_IDENTITY and notary credentials; see Scripts/release.sh.
release:
	Scripts/release.sh

# Exercises Scripts/make-appcast.sh with a throwaway key. Needs the Sparkle tools a
# release or test build resolved; SPARKLE_BIN overrides the `make release` location.
.PHONY: test-appcast
test-appcast:
	Scripts/make-appcast.sh --self-test $(if $(SPARKLE_BIN),--sparkle-bin $(SPARKLE_BIN))

format: swiftformat-version-check
	swiftformat $(SWIFT_FORMAT_PATHS) $(SWIFTFORMAT_COMPAT_FLAGS)
	swiftlint --fix --quiet

lint: check-preview-layering lint-style

# The layering check resolves project.yml through xcodegen, so CI runs it on macOS;
# lint-style needs no macOS and CI runs it on Ubuntu.
check-preview-layering:
	python3 Scripts/check-preview-webview-layering.py

lint-style: swiftformat-version-check
	swiftformat $(SWIFT_FORMAT_PATHS) --lint $(SWIFTFORMAT_COMPAT_FLAGS) $(if $(SWIFTFORMAT_CACHE),--cache "$(SWIFTFORMAT_CACHE)")
	swiftlint

clean:
	rm -rf Plainsong.xcodeproj
	rm -rf build Packages/*/.build Packages/*/build

# C0-only bootstrap (kept so the PR #157 reproduction commands stay valid);
# superseded by the fixed ios-* entries below.
.PHONY: ios-c0-build ios-c0-test
ios-c0-build:
	Scripts/ios/c0.sh build

ios-c0-test:
	Scripts/ios/c0.sh test

# ── iOS lane-12 entries (docs/ios/build-and-ipa.md) ──────────────────────────
# Fixed, isolated entry points: every runner holds the shared lock
# (/private/tmp/plainsong-xcodebuild-test.lock) for its whole run and writes
# evidence under IOS_OUTPUT_ROOT. These never run from `make build`/`test`/
# `release`, and iOS-only packages never join the Mac `swift test` loop above.
#
#   make ios-build   [IOS_DESTINATION='platform=iOS Simulator,id=<uuid>']
#   make ios-test    IOS_DESTINATION='platform=iOS Simulator,id=<installed-uuid>'
#   make ios-preview IOS_DESTINATION='platform=iOS Simulator,id=<installed-uuid>'
#   make ios-acceptance IOS_DESTINATION='platform=iOS Simulator,id=<installed-uuid>'
#   make ios-acceptance-components
#   make ios-archive [IOS_OUTPUT_ROOT=/private/tmp/plainsong-ios-release]
#   make ios-ipa     [IOS_OUTPUT_ROOT=/private/tmp/plainsong-ios-release]
# ios-acceptance checks the production Files/Open launch UI only. It is not part of
# `make test` or `make ios-test`. ios-acceptance-components is the Mac
# package suite and is also outside those loops.
IOS_OUTPUT_ROOT ?= /private/tmp/plainsong-ios-release

.PHONY: ios-build ios-test ios-preview ios-acceptance ios-acceptance-components ios-archive ios-ipa
ios-build:
	Scripts/ios/run-ios-build.sh "$(IOS_OUTPUT_ROOT)"

ios-test:
	IOS_SCHEME=PlainsongIOS Scripts/ios/run-ios-tests.sh "$(IOS_OUTPUT_ROOT)"

ios-preview:
	IOS_SCHEME=IOSPreview Scripts/ios/run-ios-tests.sh "$(IOS_OUTPUT_ROOT)"

ios-acceptance:
	IOS_SCHEME=IOSAcceptance Scripts/ios/run-ios-tests.sh "$(IOS_OUTPUT_ROOT)"

ios-acceptance-components:
	Scripts/ios/run-ios-acceptance-components.sh "$(IOS_OUTPUT_ROOT)"

ios-archive:
	Scripts/ios/run-ios-archive.sh "$(IOS_OUTPUT_ROOT)"

ios-ipa:
	Scripts/ios/run-ios-ipa.sh "$(IOS_OUTPUT_ROOT)"

.PHONY: test-portable-core
test-portable-core:
	@set -e; for pkg in $(PORTABLE_PACKAGES); do \
		echo "==> portable swift test: $$pkg"; \
		(cd Packages/$$pkg && swift test); \
	done

# Workflow and release tooling checks (Scripts/ci). Needs only python3, git and
# bash, so CI runs it on Linux in the lint job.
.PHONY: test-ci-tooling
test-ci-tooling:
	PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s Scripts/ci/tests -p 'test_*.py' -v

.PHONY: test-ios-tooling
test-ios-tooling:
	PYTHONDONTWRITEBYTECODE=1 /usr/bin/python3 -m unittest discover -s Scripts/ios/tests -p 'test_*.py' -v
