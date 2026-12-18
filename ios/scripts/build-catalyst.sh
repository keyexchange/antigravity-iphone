#!/usr/bin/env bash
# Copyright 2026 KeyExchange
# SPDX-License-Identifier: Apache-2.0
#
# Compiles and links the whole iOS app (AntigravityKit, AntigravityAppCore, and every file in App/)
# against UIKit, SwiftUI, and PhotosUI for iOS 17 APIs, using only the Xcode
# Command Line Tools. It builds the Mac Catalyst variant of the app, so code
# inside `#if os(iOS)` and `#if canImport(UIKit)` is compiled and linked.
#
# The output binary is never run. Building for the iOS Simulator or a device
# needs the iOS SDK, which ships with Xcode; Xcode builds use project.yml.
#
# SwiftUI's @State is a macro whose plugin ships only with Xcode, so the app
# sources are copied to a temp dir with "@State" renamed to "@TCState", a
# local property wrapper (typecheck-shims/StateShim.swift). Nothing else is
# changed.
set -euo pipefail
cd "$(dirname "$0")/.."

SDK="${SDKROOT:-$(xcrun --show-sdk-path 2>/dev/null || echo /Library/Developer/CommandLineTools/SDKs/MacOSX.sdk)}"
IOS="$SDK/System/iOSSupport"
TARGET="$(uname -m)-apple-ios17.0-macabi"
if [ -n "${1:-}" ]; then
  OUT="$1"
else
  OUT="$(mktemp -d)"
  trap 'rm -rf "$OUT"' EXIT
fi
mkdir -p "$OUT/mods" "$OUT/app"

if [ ! -d "$IOS/System/Library/Frameworks/UIKit.framework" ]; then
  echo "error: $SDK has no Mac Catalyst (iOSSupport) frameworks" >&2
  exit 1
fi

CATALYST=(
  -sdk "$SDK" -target "$TARGET" -swift-version 6
  -Fsystem "$IOS/System/Library/Frameworks"
  -I "$IOS/usr/lib/swift"
  -L "$IOS/usr/lib/swift" -L "$IOS/usr/lib"
)

echo "==> AntigravityKit for $TARGET"
swiftc -emit-module -emit-library -static -module-name AntigravityKit \
  -emit-module-path "$OUT/mods/AntigravityKit.swiftmodule" -o "$OUT/libAntigravityKit.a" \
  -warnings-as-errors "${CATALYST[@]}" Sources/AntigravityKit/*.swift

echo "==> AntigravityAppCore for $TARGET"
swiftc -emit-module -emit-library -static -module-name AntigravityAppCore \
  -emit-module-path "$OUT/mods/AntigravityAppCore.swiftmodule" -o "$OUT/libAntigravityAppCore.a" \
  -I "$OUT/mods" -warnings-as-errors "${CATALYST[@]}" Sources/AntigravityAppCore/*.swift

echo "==> App for $TARGET (compile and link)"
while IFS= read -r f; do
  sed 's/@State /@TCState /g' "$f" > "$OUT/app/$(echo "$f" | tr '/' '_')"
done < <(find App -name '*.swift')
cp scripts/typecheck-shims/StateShim.swift "$OUT/app/"
swiftc -parse-as-library -emit-executable -o "$OUT/AntigravityMobile" \
  -I "$OUT/mods" -L "$OUT" -lAntigravityAppCore -lAntigravityKit "${CATALYST[@]}" "$OUT"/app/*.swift

echo "==> Checks on the linked binary"
LOAD_CMDS="$(otool -l "$OUT/AntigravityMobile")"
BUILD_VER="$(grep -A4 LC_BUILD_VERSION <<<"$LOAD_CMDS")"
grep -q "platform 6" <<<"$BUILD_VER" \
  || { echo "error: binary is not a Mac Catalyst (platform 6) binary" >&2; exit 1; }
LINKED="$(otool -L "$OUT/AntigravityMobile")"
for fw in UIKit SwiftUI PhotosUI UserNotifications Security; do
  grep -q "/$fw.framework/" <<<"$LINKED" \
    || { echo "error: binary does not link $fw" >&2; exit 1; }
done
echo "OK: app compiled and linked for $TARGET ($(du -h "$OUT/AntigravityMobile" | cut -f1))"
