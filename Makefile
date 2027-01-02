# Plainsong build entry points.
# Requires: Xcode 16+, Homebrew. Run `make bootstrap` once after cloning.

XCODE_RESULT_BUNDLE ?=
XCODE_DERIVED_DATA ?=
XCODE_ARTIFACT_DIR ?=
XCODE_TEST_TARGETS ?=
XCODE_SKIP_TESTS ?=
SWIFTFORMAT_CACHE ?=
DIFF_BASE ?= origin/main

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
# CI installs exactly these releases (.github/workflows/ci.yml); bump the version,
# the SHA-256s and ci.yml together, and reformat the tree in the same PR when rule
# behavior changed. `make lint`/`make format` run that exact SwiftFormat release:
# an exact-match swiftformat on PATH (which CI's install step arranges) is used
# as-is, otherwise swiftformat-pin downloads the SHA-256-verified release binary
# once into .tools/ (gitignored). Homebrew cannot install a specific version, so
# the download keeps local lint results identical to CI's whatever brew ships.
SWIFTFORMAT_VERSION := 0.64.7
SWIFTLINT_VERSION := 0.65.1

# SHA-256 of the release asset zips, matching GitHub's published asset digests
# (https://github.com/nicklockwood/SwiftFormat/releases/tag/$(SWIFTFORMAT_VERSION)).
# swiftformat.zip is a universal macOS binary; swiftformat_linux.zip is x86_64.
SWIFTFORMAT_MACOS_ZIP_SHA256 := e82e224325cbd3403fc7b68caf6c917926dc106de3af875fca4b87e3c4634038
SWIFTFORMAT_LINUX_ZIP_SHA256 := 819aea026e1c630f46b234ed84481e56d9eb3cfe7024cd51b1af55169c8e13bb

# Keep tool discovery lazy. Non-format targets, including recursive makes, must not
# execute SwiftFormat or inspect the host platform just because make read this file.
# The cache variables are assigned through eval on the first format-related
# recipe expansion and remain compatible with GNU make 3.81.
define resolve-swiftformat
$(if $(SWIFTFORMAT_RESOLVED),,$(eval SWIFTFORMAT_RESOLVED := 1)$(eval SWIFTFORMAT_VALUE := $(shell if [ "$$(swiftformat --version 2>/dev/null)" = "$(SWIFTFORMAT_VERSION)" ]; then printf swiftformat; else printf '.tools/swiftformat-$(SWIFTFORMAT_VERSION)'; fi)))
$(SWIFTFORMAT_VALUE)
endef
SWIFTFORMAT = $(strip $(call resolve-swiftformat))

define resolve-swiftformat-platform
$(if $(SWIFTFORMAT_PLATFORM_RESOLVED),,$(eval SWIFTFORMAT_PLATFORM_RESOLVED := 1)$(eval SWIFTFORMAT_OS := $(shell uname))$(if $(filter Darwin,$(SWIFTFORMAT_OS)),$(eval SWIFTFORMAT_ASSET_VALUE := swiftformat.zip)$(eval SWIFTFORMAT_BINARY_IN_ZIP_VALUE := swiftformat)$(eval SWIFTFORMAT_ZIP_SHA256_VALUE := $(SWIFTFORMAT_MACOS_ZIP_SHA256)),$(eval SWIFTFORMAT_ASSET_VALUE := swiftformat_linux.zip)$(eval SWIFTFORMAT_BINARY_IN_ZIP_VALUE := swiftformat_linux)$(eval SWIFTFORMAT_ZIP_SHA256_VALUE := $(SWIFTFORMAT_LINUX_ZIP_SHA256))))
$(if $(filter asset,$1),$(SWIFTFORMAT_ASSET_VALUE),$(if $(filter binary,$1),$(SWIFTFORMAT_BINARY_IN_ZIP_VALUE),$(SWIFTFORMAT_ZIP_SHA256_VALUE)))
endef
SWIFTFORMAT_ASSET = $(strip $(call resolve-swiftformat-platform,asset))
SWIFTFORMAT_BINARY_IN_ZIP = $(strip $(call resolve-swiftformat-platform,binary))
SWIFTFORMAT_ZIP_SHA256 = $(strip $(call resolve-swiftformat-platform,sha256))

.PHONY: bootstrap generate build test verify test-packages test-packages-tooling test-packages-sandbox test-hosted test-hosted-local-env test-hosted-build test-hosted-shard test-preview test-preview-typecheck test-f2-tooling test-plan test-changed test-watch test-fast test-method diff-check format lint lint-style check-preview-layering preview-bundle release clean swiftformat-pin swiftlint-version-check

# Downloads the pinned release binary unless PATH already has an exact match.
# Verifies the zip against the pinned SHA-256 and the extracted binary's
# reported version, like the CI install step. Extraction goes through a
# temporary directory so a partial download never leaves a runnable binary.
swiftformat-pin:
	@if [ "$(SWIFTFORMAT)" = swiftformat ]; then \
		exit 0; \
	fi; \
	set -e; \
	if [ -x "$(SWIFTFORMAT)" ]; then \
		actual="$$($(SWIFTFORMAT) --version 2>/dev/null || true)"; \
		if [ "$$actual" = "$(SWIFTFORMAT_VERSION)" ]; then \
			exit 0; \
		fi; \
		echo "cached swiftformat reports $$actual, expected $(SWIFTFORMAT_VERSION); replacing it" >&2; \
	fi; \
	if [ "$$(uname)" != Darwin ] && [ "$$(uname -m)" != x86_64 ]; then \
		echo "error: no pinned SwiftFormat asset for $$(uname)/$$(uname -m); install swiftformat $(SWIFTFORMAT_VERSION) onto PATH" >&2; \
		exit 1; \
	fi; \
	mkdir -p .tools; \
	tmp=$$(mktemp -d ".tools/swiftformat-$(SWIFTFORMAT_VERSION).XXXXXX"); \
	trap 'rm -rf "$$tmp"' EXIT; \
	zip="$$tmp/$(SWIFTFORMAT_ASSET)"; \
	echo "downloading SwiftFormat $(SWIFTFORMAT_VERSION) release binary ($(SWIFTFORMAT_ASSET))"; \
	curl -fsSL --retry 3 -o "$$zip" "https://github.com/nicklockwood/SwiftFormat/releases/download/$(SWIFTFORMAT_VERSION)/$(SWIFTFORMAT_ASSET)"; \
	if command -v shasum >/dev/null 2>&1; then \
		echo "$(SWIFTFORMAT_ZIP_SHA256)  $$zip" | shasum -a 256 -c -; \
	else \
		echo "$(SWIFTFORMAT_ZIP_SHA256)  $$zip" | sha256sum -c -; \
	fi; \
	unzip -oq "$$zip" "$(SWIFTFORMAT_BINARY_IN_ZIP)" -d "$$tmp"; \
	binary="$$tmp/$(SWIFTFORMAT_BINARY_IN_ZIP)"; \
	chmod +x "$$binary"; \
	actual="$$("$$binary" --version)"; \
	if [ "$$actual" != "$(SWIFTFORMAT_VERSION)" ]; then \
		echo "error: downloaded swiftformat reports $$actual, expected $(SWIFTFORMAT_VERSION)" >&2; \
		exit 1; \
	fi; \
	mv -f "$$binary" "$(SWIFTFORMAT)"; \
	echo "swiftformat $(SWIFTFORMAT_VERSION) ready at $(SWIFTFORMAT)"

# SwiftLint stays on Homebrew locally (CI runs the pinned Linux binary), so drift
# is still possible there; it changes lint results far less often than SwiftFormat.
swiftlint-version-check:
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

build: export PLAINSONG_INCREMENTAL_PROJECT = 1
build: generate
	xcodebuild -project Plainsong.xcodeproj -scheme Plainsong -configuration Debug -onlyUsePackageVersionsFromResolvedFile $(if $(XCODE_DERIVED_DATA),-derivedDataPath "$(XCODE_DERIVED_DATA)") build

# Run the usual targets with two package test lanes. Export the target-specific
# default so the recursive make for run-package-tests also sees it. A command-line
# TEST_PACKAGES_JOBS still wins. Builds and sandbox probes stay serial.
.PHONY: test-parallel test-packages-parallel
test-parallel test-packages-parallel: export TEST_PACKAGES_JOBS = 2
test-parallel: test
test-packages-parallel: test-packages

# CI runs these groups as parallel jobs (.github/workflows/ci.yml); locally
# `make test` keeps the same three stages in one serialized entry point.
test: test-packages test-hosted test-preview

# Review gate for local Mac changes. This is the one command to run before handing
# work to Claude or opening a PR. It keeps formatting non-mutating by using lint,
# checks the preview TypeScript and committed bundle, then verifies whitespace.
verify:
	+$(MAKE) diff-check
	+$(MAKE) test-ci-tooling
	+$(MAKE) test-ios-tooling
	+$(MAKE) test-preview-typecheck
	+$(MAKE) lint
	+$(MAKE) check-preview-bundle
	+$(MAKE) test

# TypeScript is intentionally separate from Vitest because a type error can leave
# runtime tests green while the shipped preview still fails to compile.
test-preview-typecheck:
	cd preview-src && npm run typecheck

# Local edit loop. The selector maps changed files to their owning package,
# hosted bundle or preview tests. Use TEST_FILE for one area and TEST_BASE to
# include committed changes since a local ref.
test-plan:
	@python3 -B Scripts/local_tests.py --plan

test-changed:
	@python3 -B Scripts/local_tests.py

test-watch:
	@python3 -B Scripts/local_tests.py --watch

# Fastest local entry point. Keep TEST_FILE/TEST_BASE for the focused selector,
# or pass TEST_METHOD with a full XCTest identifier to skip the rest of its class.
test-fast:
	@if [ -n "$(TEST_METHOD)" ]; then \
		$(MAKE) test-method TEST_METHOD="$(TEST_METHOD)"; \
	else \
		$(MAKE) test-changed; \
	fi

# Example: make test-method TEST_METHOD=PlainsongTests/EditorFindHostedGateTests/testHostedFindBarRolesAreObservable
test-method:
	@test -n "$(TEST_METHOD)" || { echo "usage: make test-method TEST_METHOD=Bundle/Class/testMethod" >&2; exit 2; }
	@case "$(TEST_METHOD)" in \
		PlainsongTests/*|PerformanceTests/*|PlainsongUITests/*) ;; \
		*) echo "error: TEST_METHOD must name a macOS hosted XCTest bundle" >&2; exit 2 ;; \
	esac
	+$(MAKE) test-hosted XCODE_TEST_TARGETS="$(TEST_METHOD)"

diff-check:
	DIFF_BASE="$(DIFF_BASE)" python3 -B Scripts/check-diff-whitespace.py

# CI builds the six packages' tests in one workspace. Local SwiftPM builds run
# one package at a time before any test runs (each
# `swift build` already uses all cores, and running three `swift build`s at once hit
# the same SwiftPM `build-delegate` segfault as `swift test` without `--skip-build`),
# then the lanes above run side by side (Scripts/run-test-lanes.py; TEST_PACKAGES_JOBS),
# and then the sandbox probes run serially so no test is timed beside a compiler
# (`swift build`/`swiftc`).
# generate: the sandbox probes sign with the XcodeGen-generated
# App/Plainsong.entitlements.
.PHONY: build-package-tests run-package-tests
build-package-tests: check-test-package-lanes generate
ifeq ($(SHARED_PACKAGE_BUILD),1)
	python3 Scripts/ci/package-workspace.py build $(TEST_PACKAGES)
else
	python3 Scripts/run-test-lanes.py --jobs 1 $(addprefix package-build-,$(TEST_PACKAGES))
endif

test-packages: build-package-tests
	$(MAKE) run-package-tests

# Run build-package-tests first to prepare the test binaries and sandbox entitlements.
run-package-tests:
	python3 Scripts/run-test-lanes.py --jobs $(TEST_PACKAGES_JOBS) $(addprefix test-packages-lane-,$(TEST_LANES))
	$(MAKE) test-packages-sandbox SANDBOX_PROBE_ARGS=$(if $(filter WorkspaceKit,$(laned_packages)),--use-tested-workspacekit) SHARED_PACKAGE_BUILD=$(if $(filter WorkspaceKit,$(laned_packages)),$(SHARED_PACKAGE_BUILD),0)

package-build-%:
	cd Packages/$* && swift build --build-tests

# `--skip-build` runs the test products `package-build-%` already built and skips
# `swift test`'s `Building for debugging...` phase, where `swift-package` segfaulted on CI.
# Run `make package-build-<name>` first when invoking `package-test-<name>` on its own.
package-test-%:
	@echo "==> swift test: $*"
ifeq ($(SHARED_PACKAGE_BUILD),1)
	python3 Scripts/ci/package-workspace.py test $*
else
	cd Packages/$* && swift test --skip-build
endif

# One `$(MAKE) <step>` line per step of the lane.
define newline


endef
test-packages-lane-%:
	@test -n "$(strip $(TEST_LANE_$*))" || { echo "error: unknown test package lane '$*'" >&2; exit 2; }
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
	bash Scripts/check-source-boundaries.sh --self-test
	bash Scripts/check-source-boundaries.sh
	$(MAKE) test-f2-tooling
	python3 Scripts/test-preview-webview-layering.py
	python3 Scripts/test-run-test-lanes.py
	Scripts/check-sparkle-layering.sh
	Scripts/check-shipped-update-configuration.sh --self-test
	Scripts/release-version.sh --self-test

# Needs `make generate` first when run on its own (see test-packages).
test-packages-sandbox:
	python3 -B -m unittest discover -s Scripts/ci/tests -p test_probe_sandbox.py
	Scripts/check-export-sandbox-root.sh $(SANDBOX_PROBE_ARGS)
	Scripts/check-single-file-save-sandbox.sh $(SANDBOX_PROBE_ARGS)

# XCODE_TEST_TARGETS="PlainsongTests" (space-separated bundle, class or method
# identifiers) runs a subset. Incremental generation avoids a full XcodeGen rewrite
# on repeated local hosted-test runs when the project inputs are unchanged.
test-hosted: export PLAINSONG_INCREMENTAL_PROJECT = 1
test-hosted: test-hosted-local-env generate

# TEST_RUNNER_ vars are forwarded by xcodebuild into the xctest process env,
# which does not inherit the shell env; without this, PerformanceTests'
# isContinuousIntegration check never sees CI and hosted-runner WebKit timing
# variance fails budgets that are informational-only on CI (risk R15).
	TEST_RUNNER_CI="$${CI:-}" XCODE_RESULT_BUNDLE="$(XCODE_RESULT_BUNDLE)" \
	    XCODE_DERIVED_DATA="$(XCODE_DERIVED_DATA)" XCODE_ARTIFACT_DIR="$(XCODE_ARTIFACT_DIR)" \
	    XCODE_TEST_TARGETS="$(XCODE_TEST_TARGETS)" \
	    Scripts/run-hosted-tests.sh

test-hosted-local-env:
	@test -z "$(XCODE_TEST_PHASE)" || { echo "error: unset XCODE_TEST_PHASE for local test-hosted" >&2; exit 2; }
	@test -z "$(XCODE_SKIP_TESTS)" || { echo "error: unset XCODE_SKIP_TESTS for local test-hosted" >&2; exit 2; }
	@if [ -n "$(XCODE_TEST_TARGETS)" ] && ! printf '%s\n' "$(MAKEOVERRIDES)" | grep -Eq '(^| )XCODE_TEST_TARGETS='; then \
		echo "error: unset inherited XCODE_TEST_TARGETS for local test-hosted" >&2; exit 2; \
	fi

# CI's two halves of test-hosted: one job builds every bundle, and each shard runs
# XCODE_TEST_TARGETS minus XCODE_SKIP_TESTS from those products, without the project.
test-hosted-build: export PLAINSONG_INCREMENTAL_PROJECT = 1
test-hosted-build: generate
	@test -z "$(XCODE_TEST_TARGETS)" || { echo "error: unset XCODE_TEST_TARGETS for hosted build" >&2; exit 2; }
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

# The app ships the committed App/Resources/preview/, not preview-src/. Build into a
# temporary directory so this check never rewrites the tracked bundle.
.PHONY: check-preview-bundle
check-preview-bundle:
	@set -eu; \
	temporary_dir="$$(mktemp -d "$${TMPDIR:-/tmp}/plainsong-preview-bundle.XXXXXX")"; \
	trap 'rm -rf "$$temporary_dir"' EXIT; \
	(cd preview-src && PREVIEW_BUNDLE_OUTPUT_DIR="$$temporary_dir" npm run build); \
	if diff -ru App/Resources/preview "$$temporary_dir"; then \
		echo "preview bundle is current"; \
	else \
		status=$$?; \
		echo "error: App/Resources/preview differs from the build of preview-src; run 'make preview-bundle' and commit the result" >&2; \
		exit "$$status"; \
	fi

# Signed/notarized DMG (docs/release-engineering-plan.md P1-P3).
# Requires PLAINSONG_SIGNING_IDENTITY and notary credentials; see Scripts/release.sh.
release:
	Scripts/release.sh

# Exercises Scripts/make-appcast.sh with a throwaway key. Needs the Sparkle tools a
# release or test build resolved; SPARKLE_BIN overrides the `make release` location.
.PHONY: test-appcast
test-appcast:
	Scripts/make-appcast.sh --self-test $(if $(SPARKLE_BIN),--sparkle-bin $(SPARKLE_BIN))

format: swiftformat-pin swiftlint-version-check
	$(SWIFTFORMAT) $(SWIFT_FORMAT_PATHS)
	swiftlint --fix --quiet

lint: check-preview-layering lint-style

# The layering check resolves project.yml through xcodegen, so CI runs it on macOS;
# lint-style needs no macOS and CI runs it on Ubuntu.
check-preview-layering:
	python3 Scripts/check-preview-webview-layering.py

lint-style: swiftformat-pin swiftlint-version-check
	$(SWIFTFORMAT) $(SWIFT_FORMAT_PATHS) --lint $(if $(SWIFTFORMAT_CACHE),--cache "$(SWIFTFORMAT_CACHE)")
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
