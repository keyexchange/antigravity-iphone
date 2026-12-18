# Antigravity Mobile for iOS

The iPhone and iPad half of [Antigravity Mobile](../README.md).

## Layout

| Path | What |
|---|---|
| `Package.swift` | Swift package with two libraries (iOS 17, macOS 14; Linux for tests) |
| `Sources/AntigravityKit/` | ACP types, bridge client, SSE parser, transcript model, line diff |
| `Sources/AntigravityAppCore/` | The app's state: `AppModel` (connection, sessions, agent requests) and `SessionModel` (one per open session) |
| `Tests/AntigravityKitTests/` | Unit tests; they read the real agent capture in `bridge/test/fixtures` |
| `Tests/AntigravityAppCoreTests/` | End-to-end tests of the models against the real bridge process |
| `UITests/` | UI test that drives the app in the iOS Simulator through a full turn |
| `App/` | SwiftUI screens and the app's `Info.plist` |
| `project.yml` | XcodeGen project: the app, both libraries as frameworks for iOS and macOS, and the test targets |
| `scripts/ui-test.sh` | Starts a bridge with the test agent and runs the UI test in a new Simulator |
| `scripts/build-catalyst.sh` | Compiles and links the whole app against UIKit without Xcode |
| `scripts/typecheck.sh` | Type-checks everything in Swift 6 mode without Xcode |

`Package.swift` and `project.yml` build the same `Sources/` folders: the package for
SwiftPM and the Linux tests, the project for Xcode.

## Build

```bash
brew install xcodegen
xcodegen
open AntigravityMobile.xcodeproj
```

Set your signing team and a bundle identifier you own, then run on a device or
simulator. Full steps: [docs/SETUP.md](../docs/SETUP.md).

From the repository root:

```bash
make xcode-build  # build the app and every test target with Xcode
make xcode-test   # tests in the iOS Simulator and on macOS
make ui-test      # drive the app in the iOS Simulator through a full turn
make build-ios    # without Xcode: compile and link the app against UIKit, SwiftUI, PhotosUI
make test-swift   # without Xcode: all Swift tests in a Linux container
```

See [docs/TESTING.md](../docs/TESTING.md) for what each check covers.

## Architecture in one paragraph

`AppModel` owns the paired bridges, the event stream, the session list, and the table
of pending agent requests. Each open session has a `SessionModel` that holds a
`Transcript` (a value type in AntigravityKit) and the actions you can take: send,
stop, change mode or model, reload. Both live in AntigravityAppCore, which has no UI
code, so they are tested end to end against the real bridge. The screens in `App/`
only read and call them. See [docs/ARCHITECTURE.md](../docs/ARCHITECTURE.md).
