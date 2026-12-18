# Contributing

Thanks for helping. This project is small on purpose; please keep it that way.

## Ground rules

- **No new dependencies** in the bridge or AntigravityKit without a design note in the
  pull request explaining why the standard library is not enough.
- **Tests with every change.** Bridge changes need `node:test` coverage; protocol or
  model changes need XCTest coverage in AntigravityKit.
- **Real shapes only.** Protocol fixtures must come from a real agent capture, with
  personal paths removed. Never invent message shapes.
- **Plain language** in UI text and docs. Say what happens, in sentence case.
- **Versioning.** Semantic Versioning: patch for fixes, minor for compatible features,
  major for breaking changes. Update `VERSION`, `bridge/package.json`,
  `ios/project.yml` (`MARKETING_VERSION`), and `CHANGELOG.md` together;
  `make version-check` compares them.

## Development

```bash
make test        # every check that needs neither Xcode nor agent quota (needs Podman)
make test-bridge # bridge tests on this machine's Node
make test-swift  # Swift tests in a Linux container
make build-ios   # compile and link the whole app against UIKit (Mac Catalyst)
make xcode-build # build the app and every test target with Xcode (needs XcodeGen)
make xcode-test  # tests in the iOS Simulator and on macOS
make ui-test     # drive the app in the iOS Simulator through a full turn
```

See [docs/TESTING.md](docs/TESTING.md) for the live smoke test and the device checklist.

## Code style

- JavaScript: ES modules, `node:` imports, no transpilers. Two-space indent, single
  quotes, semicolons.
- Swift: Swift 6 language mode, strict concurrency, four-space indent, `swift-format`
  defaults.
- Every source file starts with the copyright line and
  `SPDX-License-Identifier: Apache-2.0`.

## Pull requests

1. Describe the user-visible change and how you tested it.
2. Keep each pull request to one change.
3. Update the docs in `docs/` when behavior or the protocol changes.

## Community guidelines

This project follows its [code of conduct](CODE_OF_CONDUCT.md).
