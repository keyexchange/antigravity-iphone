#!/usr/bin/env bash
# Copyright 2026 KeyExchange
# SPDX-License-Identifier: Apache-2.0
#
# Type-checks AntigravityKit, AntigravityAppCore, and the SwiftUI app with only the Xcode Command
# Line Tools (no Xcode, no iOS SDK). It checks against the macOS SDK, so code
# inside `#if os(iOS)` is NOT checked here; build in Xcode for full coverage.
#
# Recent SDKs declare SwiftUI's @State as a macro whose plugin ships only with
# Xcode, so the app sources are copied to a temp dir with "@State" renamed to
# "@TCState" (see typecheck-shims/StateShim.swift). Nothing else is changed.
set -euo pipefail
cd "$(dirname "$0")/.."
SDK="${SDKROOT:-$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)}"
TARGET="arm64-apple-macosx14.0"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "==> AntigravityKit (Swift 6 language mode)"
swiftc -emit-module -module-name AntigravityKit -emit-module-path "$WORK/mods/AntigravityKit.swiftmodule" \
  -sdk "$SDK" -target "$TARGET" -swift-version 6 -warnings-as-errors Sources/AntigravityKit/*.swift

echo "==> AntigravityAppCore (Swift 6 language mode)"
swiftc -emit-module -module-name AntigravityAppCore -emit-module-path "$WORK/mods/AntigravityAppCore.swiftmodule" \
  -I "$WORK/mods" -sdk "$SDK" -target "$TARGET" -swift-version 6 -warnings-as-errors Sources/AntigravityAppCore/*.swift

echo "==> App (Swift 6 language mode)"
mkdir -p "$WORK/app"
while IFS= read -r f; do
  out="$WORK/app/$(echo "$f" | tr '/' '_')"
  sed 's/@State /@TCState /g' "$f" > "$out"
done < <(find App -name '*.swift')
cp scripts/typecheck-shims/StateShim.swift "$WORK/app/"
swiftc -typecheck -I "$WORK/mods" -sdk "$SDK" -target "$TARGET" -swift-version 6 "$WORK"/app/*.swift
echo "OK: AntigravityKit, AntigravityAppCore, and App type-check against the macOS SDK"
