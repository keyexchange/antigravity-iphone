# Copyright 2026 KeyExchange
# SPDX-License-Identifier: Apache-2.0
#
# `make test` runs every check that needs neither Xcode nor agent quota.
# Swift tests run in a Linux container built from Containerfile (needs Podman).
# The app build and type-check use the Xcode Command Line Tools on a Mac.
# The xcode-* and ui-test targets need Xcode and XcodeGen.

PODMAN ?= podman
TEST_IMAGE ?= localhost/agm-test:1
NODE20_IMAGE ?= localhost/agm-node20:1

.PHONY: test lint test-bridge test-bridge-node20 node20-image test-image test-swift typecheck build-ios docs-check version-check xcode-project xcode-build xcode-test ui-test

IOS_SIMULATOR ?= iPhone 18 Pro
MAC_DESTINATION = platform=macOS,arch=$(shell uname -m)
XCODEBUILD = cd ios && xcodebuild -project AntigravityMobile.xcodeproj

test: lint version-check docs-check test-bridge test-bridge-node20 test-swift typecheck build-ios
	@echo "All checks passed."

lint:
	cd bridge && npm run lint

test-bridge:
	node --version
	cd bridge && npm test

node20-image:
	@$(PODMAN) image exists $(NODE20_IMAGE) || $(PODMAN) build -t $(NODE20_IMAGE) -f Containerfile.node20 .

# The oldest Node the bridge supports.
test-bridge-node20: node20-image
	$(PODMAN) run --rm -v "$(CURDIR)":/repo:ro -w /repo/bridge $(NODE20_IMAGE) sh -c 'node --version && npm test'

test-image:
	@$(PODMAN) image exists $(TEST_IMAGE) || $(PODMAN) build -t $(TEST_IMAGE) -f Containerfile .

# AntigravityKit tests and the app model tests (which start the real bridge).
test-swift: test-image
	$(PODMAN) run --rm -v "$(CURDIR)":/repo -w /repo/ios $(TEST_IMAGE) swift test --build-path /tmp/b

typecheck:
	ios/scripts/typecheck.sh

# Compiles and links the whole app against UIKit, SwiftUI, and PhotosUI (Mac Catalyst).
build-ios:
	ios/scripts/build-catalyst.sh

xcode-project:
	cd ios && xcodegen --quiet

# Compiles and links the app and every test target with Xcode, for the iOS
# Simulator and for macOS, without code signing. The app and the libraries
# treat compiler warnings as errors.
xcode-build: xcode-project
	$(XCODEBUILD) -scheme AntigravityMobile -destination 'generic/platform=iOS Simulator' \
	  CODE_SIGNING_ALLOWED=NO -quiet build-for-testing
	$(XCODEBUILD) -scheme AntigravityMacTests -destination '$(MAC_DESTINATION)' \
	  CODE_SIGNING_ALLOWED=NO -quiet build-for-testing

# AntigravityKit tests in the iOS Simulator, then AntigravityKit and the app
# model tests on macOS.
xcode-test: xcode-project
	$(XCODEBUILD) -scheme AntigravityMobile -destination 'platform=iOS Simulator,name=$(IOS_SIMULATOR)' \
	  -only-testing:AntigravityKitTests_iOS CODE_SIGNING_ALLOWED=NO test
	$(XCODEBUILD) -scheme AntigravityMacTests -destination '$(MAC_DESTINATION)' CODE_SIGNING_ALLOWED=NO test

# Drives the app in a fresh iOS Simulator through a full turn.
ui-test:
	AGM_UITEST_DEVICE='$(IOS_SIMULATOR)' ios/scripts/ui-test.sh

docs-check:
	python3 scripts/check-docs.py .

# Fails if the version numbers in the repository disagree.
version-check:
	@v=$$(cat VERSION); \
	b=$$(node -p "require('./bridge/package.json').version"); \
	i=$$(sed -n 's/.*MARKETING_VERSION: "\(.*\)"/\1/p' ios/project.yml); \
	c=$$(sed -n 's/^## \[\([^]]*\)\].*/\1/p' CHANGELOG.md | head -1); \
	echo "VERSION=$$v bridge=$$b ios=$$i changelog=$$c"; \
	test "$$v" = "$$b" && test "$$v" = "$$i" && test "$$v" = "$$c"
