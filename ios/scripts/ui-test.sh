#!/usr/bin/env bash
# Copyright 2026 KeyExchange
# SPDX-License-Identifier: Apache-2.0
#
# Runs the UI test (UITests/) in a fresh iOS Simulator against a real bridge
# that uses the bridge's test agent, then exports the test's screenshots.
#
#   ios/scripts/ui-test.sh [screenshot-dir]
#
# Needs Xcode, XcodeGen, Node.js, and an iOS Simulator runtime.
#
# Logs and the result bundle go to ios/build/ui-test. Build products stay in
# Xcode's default DerivedData folder: some Macs block executables that run
# from temp folders. Xcode signs the app to run locally, which needs no
# development team.
set -euo pipefail
CALLER_DIR="$PWD"
cd "$(dirname "$0")/.."
ROOT="$(cd .. && pwd)"
PORT="${AGM_UITEST_PORT:-8899}"
DEVICE_TYPE="${AGM_UITEST_DEVICE:-iPhone 18 Pro}"
WORK="$PWD/build/ui-test"
rm -rf "$WORK"
mkdir -p "$WORK"
if [ -n "${1:-}" ]; then
  case "$1" in
    /*) SHOTS="$1" ;;
    *) SHOTS="$CALLER_DIR/$1" ;;
  esac
else
  SHOTS="$WORK/screenshots"
fi
TOKEN="ui-test-$(node -e 'process.stdout.write(require("crypto").randomBytes(20).toString("hex"))')"
DEVICE=""
BRIDGE_PID=""

# shellcheck disable=SC2329 # invoked by trap EXIT below
cleanup() {
  if [ -n "$BRIDGE_PID" ]; then
    kill "$BRIDGE_PID" 2>/dev/null || true
    wait "$BRIDGE_PID" 2>/dev/null || true
  fi
  if [ -n "$DEVICE" ]; then
    xcrun simctl shutdown "$DEVICE" >/dev/null 2>&1 || true
    xcrun simctl delete "$DEVICE" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORK/ws" "$WORK/state"
}
trap cleanup EXIT

echo "==> Bridge with the test agent on 127.0.0.1:$PORT"
if curl -s --max-time 2 "http://127.0.0.1:$PORT/v1/health" >/dev/null 2>&1; then
  echo "Port $PORT is already in use. Set AGM_UITEST_PORT to a free port." >&2
  exit 1
fi
mkdir -p "$WORK/ws" "$WORK/state"
AGM_TOKEN="$TOKEN" node "$ROOT/bridge/bin/agm-bridge.js" serve --port "$PORT" -w "$WORK/ws" \
  --state-dir "$WORK/state" --name "UI test" -- node "$ROOT/bridge/test/fixtures/fake-agent.js" \
  >"$WORK/bridge.log" 2>&1 &
BRIDGE_PID=$!
for _ in $(seq 1 50); do
  kill -0 "$BRIDGE_PID" 2>/dev/null || break
  curl -sf --max-time 2 "http://127.0.0.1:$PORT/v1/health" >/dev/null 2>&1 && break
  sleep 0.2
done
if ! kill -0 "$BRIDGE_PID" 2>/dev/null || ! curl -sf --max-time 2 "http://127.0.0.1:$PORT/v1/health" >/dev/null; then
  echo "The bridge did not start:" >&2
  cat "$WORK/bridge.log" >&2
  exit 1
fi
LINK="$(AGM_TOKEN="$TOKEN" node "$ROOT/bridge/bin/agm-bridge.js" pair --url "http://127.0.0.1:$PORT" --name "UI test" 2>/dev/null | grep '^agm://' || true)"
if [ -z "$LINK" ]; then
  echo "agm-bridge pair printed no pairing link." >&2
  exit 1
fi

echo "==> Fresh simulator ($DEVICE_TYPE)"
DEVICE="$(xcrun simctl create "AGM UI test" "$DEVICE_TYPE")"
xcrun simctl boot "$DEVICE"
xcrun simctl bootstatus "$DEVICE" -b >/dev/null

echo "==> Project and UI test"
xcodegen --quiet
set +e
TEST_RUNNER_AGM_UITEST_PAIRING_LINK="$LINK" xcodebuild test \
  -project AntigravityMobile.xcodeproj -scheme AntigravityMobile \
  -destination "id=$DEVICE" -only-testing:AntigravityMobileUITests \
  -resultBundlePath "$WORK/ui.xcresult" \
  >"$WORK/xcodebuild.log" 2>&1
STATUS=$?
set -e
grep -E "Test Case|Executed|error:|TEST (SUCCEEDED|FAILED)" "$WORK/xcodebuild.log" | tail -20 || true
# A skipped test also ends in TEST SUCCEEDED; only a pass counts.
if [ "$STATUS" -eq 0 ] && ! grep -q "testPairStartSessionApproveAndReadTheReply\]' passed" "$WORK/xcodebuild.log"; then
  echo "The UI test did not pass." >&2
  STATUS=1
fi

echo "==> Screenshots to $SHOTS"
mkdir -p "$SHOTS"
xcrun xcresulttool export attachments --path "$WORK/ui.xcresult" --output-path "$SHOTS" >/dev/null 2>&1 || true
ls "$SHOTS"
echo "Logs: $WORK/xcodebuild.log, $WORK/bridge.log; result bundle: $WORK/ui.xcresult"
exit $STATUS
