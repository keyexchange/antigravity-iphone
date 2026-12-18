# Testing

`make test` runs every check that needs only the Xcode Command Line Tools and Podman.
The Xcode checks (`make xcode-build`, `make xcode-test`, `make ui-test`) need Xcode and
XcodeGen. The live agent test is run by hand.

## What is tested where

| Layer | What runs | Where | Command |
|---|---|---|---|
| Bridge syntax check | `node --check` on the CLI, source, `live-smoke.mjs`, and test files | Host Node | `make lint` |
| Version check | Confirms `VERSION`, `bridge/package.json`, `ios/project.yml`, and the top `CHANGELOG.md` entry match | Host | `make version-check` |
| Bridge unit tests | JSON-RPC peer, event hub and replay, policy and path checks, auth, token file, config | Host Node | `make test-bridge` |
| Bridge end-to-end tests | Real HTTP server, real child process (a test agent that replays messages captured from a real Antigravity agent), real SSE client: approvals, cancel, agent restarts, large events, concurrent history loads, slow and stalled phones, malformed requests, and HTTPS with a self-signed certificate (when `openssl` is installed) | Host Node | `make test-bridge` |
| Bridge CLI tests | The `agm-bridge` command run as a child process: `serve` with another agent after `--`, `pair`, `token`, refusal of unsafe setups, shutdown on SIGTERM | Host Node | `make test-bridge` |
| Oldest supported Node | All bridge tests on Node 20.10.0, in an image with `openssl` (`Containerfile.node20`) | Container | `make test-bridge-node20` |
| AntigravityKit tests | ACP decoding against the real capture, transcript, SSE parser, event ids, lenient decoding, pairing links, backoff, line diff | Linux container, Swift 6.1 | `make test-swift` |
| App model tests | `AppModel` and `SessionModel` against the real bridge process: pairing, approvals, cancel, two devices, concurrent loads, reconnect and replay, bridge and agent restarts, a slow agent start, live updates hidden by another device's load, a device opening a session mid-turn, refused prompts, requests the app cannot show | Linux container, Swift 6.1 and Node | `make test-swift` |
| App build without Xcode | AntigravityKit, AntigravityAppCore, and every SwiftUI file compiled and linked against UIKit, SwiftUI, and PhotosUI for iOS 17 APIs (Mac Catalyst), including code inside `#if os(iOS)` | Mac, Command Line Tools | `make build-ios` |
| Type-check | The same sources in Swift 6 mode against the macOS SDK | Mac, Command Line Tools | `make typecheck` |
| Docs | Every relative link and anchor in the Markdown files | Host Python 3 | `make docs-check` |
| Xcode build | The app, both libraries, and all three test targets, built from `project.yml` for the iOS Simulator and for macOS | Mac, Xcode and XcodeGen | `make xcode-build` |
| Tests in Xcode | The AntigravityKit tests in the iOS Simulator; the AntigravityKit and app model tests on macOS, where the app model tests use Apple's `URLSession` | Mac, Xcode and Node | `make xcode-test` |
| UI test | The app in a fresh iOS Simulator against a bridge that runs the test agent: pair, start a session, send a message, approve the tool call, read the reply | Mac, Xcode and Node | `make ui-test` |
| Live agent | One real turn through the bridge with Antigravity | A machine with `agy` signed in | see below |

The Xcode build, the type-check, and the build without Xcode compile AntigravityKit and
AntigravityAppCore in Swift 6 mode with warnings treated as errors, and the Xcode build
does the same for the app. The Linux tests build the libraries through `Package.swift`
in Swift 5 mode with strict concurrency checking.

### What is not tested

- The app has not run on an iOS Simulator or an iPhone. `make ui-test` has not run to
  completion yet (requires a signed Simulator build). The app and every test target
  build with Xcode without code signing, and the behavior behind the screens is covered
  by the app model tests, which pass on Linux and in Xcode on macOS.
- HTTPS through `tailscale serve` has not been tried; the bridge's own HTTPS is tested.

## The test image

The Swift tests run in a Linux container built from the repository's `Containerfile`
(Swift 6.1 and Node 22), so the app model tests can start the real bridge:

```bash
podman build -t localhost/agm-test:1 -f Containerfile .
podman run --rm -v "$PWD":/repo -w /repo/ios localhost/agm-test:1 swift test --build-path /tmp/b
```

`make test-swift` builds the image if it does not exist and runs exactly this. The app
model tests need `node` on `PATH`.

## Xcode checks

`project.yml` builds AntigravityKit and AntigravityAppCore as framework targets from
the same `Sources/` folders that `Package.swift` uses, so building in Xcode never
compiles or runs a `Package.swift` manifest.

- `make xcode-build` generates the project and builds both schemes for testing
  without code signing: `AntigravityMobile` (the app, AntigravityKit tests for iOS,
  and the UI test) for any iOS Simulator, and `AntigravityMacTests` for macOS.
- `make xcode-test` runs the AntigravityKit tests in the Simulator named by
  `IOS_SIMULATOR` (default `iPhone 18 Pro`), then the `AntigravityMacTests` scheme.
  The app model tests start `node` themselves. Xcode does not pass your shell's
  `PATH` to tests, so they look in `NODE_BINARY`, then `PATH`, then
  `/opt/homebrew/bin`, `/usr/local/bin`, and `/usr/bin`.
- `make ui-test` runs `ios/scripts/ui-test.sh`. It starts the bridge with the test
  agent on `127.0.0.1:8899` and a random token, creates and boots a new Simulator,
  and runs the UI test with Xcode's default signing for the Simulator (Sign to Run
  Locally, no team needed). Screenshots of each step and the logs go to
  `ios/build/ui-test`. The Simulator is deleted afterwards.

## Building without Xcode

On a Mac without Xcode, `make build-ios` checks the app instead. Building for the iOS
Simulator or an iPhone needs the iOS SDK, which ships only with Xcode, but the macOS
SDK in the Command Line Tools includes the Mac Catalyst frameworks: UIKit, SwiftUI,
and PhotosUI built for iOS APIs. Building the Catalyst variant compiles and links
every line of the app with Apple's compiler, including code inside `#if os(iOS)` and
`#if canImport(UIKit)`. The binary is never run.

SwiftUI's `@State` is a macro whose plugin ships only with Xcode, so the build scripts
compile a copy of the screens in which `@State` is a local property wrapper
(`ios/scripts/typecheck-shims/StateShim.swift`). Nothing else is changed.

## Test fixture provenance

`bridge/test/fixtures/acp-capture.jsonl` was captured on 2026-12-14 from a real
`agy acp` session (initialize, `session/new`, `set_model`, one prompt with a
permission prompt, `session/list`). Before it was committed:

- home directory paths were replaced with `/Users/dev`;
- the slash-command list was shortened to six entries;
- one tool call that came from a local user rule was removed;
- account metadata was removed, and model names were replaced with the neutral ids
  `auto` and `model-fast`.

Both the bridge tests (through `fake-agent.js`) and the Swift tests read this one file,
so the client and the bridge are tested against the same real message shapes.
`fake-agent.js` is a test double, used only by tests.

## Live smoke test

Uses a small amount of real quota.

```bash
cd bridge
mkdir -p /tmp/agm-live
node bin/agm-bridge.js serve -w /tmp/agm-live --port 8799 &
AGM_URL=http://127.0.0.1:8799 AGM_TOKEN=$(node bin/agm-bridge.js token show) \
  node scripts/live-smoke.mjs /tmp/agm-live [model-id] [events.jsonl]
```

Pass a model id from `agy models` to use a cheaper model; without one the agent's
default model is used. The script approves every permission prompt in its session. It
passes when the turn ends with `end_turn`, the agent made at least one tool call, the
file the agent was asked to write contains the expected marker, and the session
appears in `session/list`. Every bridge event is saved to the JSONL file.

Last result: see the README's Verification table.

## Manual device checklist

Run these on a real iPhone before calling a release ready:

- [ ] Pair with a link opened from Messages (deep link) and with Paste from clipboard
- [ ] Pair by hand with URL and token; a wrong token shows a clear error
- [ ] Session list loads, groups by workspace, search filters, pull to refresh
- [ ] New session in each mode; first message starts a turn
- [ ] Streaming text, thinking, tool calls, and plan render while the turn runs
- [ ] Approve and deny a permission prompt; the second device's card disappears
- [ ] Stop a running turn
- [ ] Change model and mode from the session menu
- [ ] Attach a photo; the agent can describe it
- [ ] Lock the phone mid-turn for two minutes, unlock: missed output appears
- [ ] Restart the bridge mid-session: the app reconnects and reloads the session
- [ ] Kill `agy acp`: the app shows the restart notice and reloads
- [ ] Fork a session; reopen an old session and see its history once
- [ ] VoiceOver reads message bubbles, tool cards, and buttons sensibly
- [ ] Dynamic Type at the largest size does not clip the composer or cards
- [ ] Light and dark mode; Reduce Motion stops the working indicator
