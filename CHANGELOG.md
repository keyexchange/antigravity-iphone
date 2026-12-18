# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.2.3] - 2026-12-15

Fixes from a full-scope independent verification of the bridge, iOS app, Xcode setup,
tests, and documentation.

### Security

- Bridge: `canonical()` in `policy.js` now fails closed on dangling symlinks, symlink
  loops, unreadable symlink targets, and embedded NUL bytes (previously it swallowed
  resolution errors and returned the unresolved path).
- Bridge: `RequestPolicy.validate()` now rejects `snake_case` `additional_directories`
  and `mcp_servers` on session-path methods, and requires remote (`http`/`sse`) MCP
  entries to use an `http:` or `https:` URL with no `command` or `args`.
- Bridge: `agm-bridge doctor` now strips `AGM_*` variables (including `AGM_TOKEN`)
  before running `agy acp`, matching `serve`, and `AgentSupervisor` strips them by
  default when no explicit `env` is supplied.
- Bridge: `writeToken()` now writes to an exclusive `0600` temp file and renames it
  into place instead of following symlinks, and `loadOrCreateToken()` refuses symlinks
  and non-regular files.

### Fixed

- Bridge: `bridge.start()` now starts the agent only after `server.listen()` succeeds,
  so a bind failure (`EADDRINUSE`) no longer leaves an orphaned agent process.
- Bridge: the audit log now creates a missing `stateDir` (`0700`) when `AGM_TOKEN` is
  set via the environment, and serializes rotation and appends.
- Bridge: `session/load` now clears `inflightLoads` and publishes `rpc_result`
  synchronously when the response line is handled, so a live notification in the same
  stdout chunk is neither tagged with `replayFor` nor published ahead of `rpc_result`.
- Bridge: `AgentSupervisor` cancels any pending backoff timer on `start()`, avoids an
  unbounded 500 ms hot-loop when the agent crashes right after `initialize`, rejects
  pending `waitUntilReady()` callers on `stop()`, guards `#peer` after awaiting ready,
  and escalates `initialize` timeouts from `SIGTERM` to `SIGKILL`.
- Bridge: `server.headersTimeout` is set to 66 s (above `keepAliveTimeout` of 65 s);
  `429` responses include `Retry-After`; invalid `--notify-webhook` URLs are rejected
  at startup; `hello` reports `connectedClients` including the newly connected client;
  SSE cap accounting includes the first overflowing frame, cleans up synchronously on
  drop, and evicts the largest queued client first.
- Bridge CLI: empty `AGM_WORKSPACES` and invalid `pair`/`token`/`doctor` flags (such as
  short `AGM_TOKEN` or missing `--url` values) now exit cleanly with status 2 instead
  of throwing uncaught errors; IPv6 listen addresses print in brackets.
- Bridge tests: all three test files now remove their `agm-*` temporary directories on
  exit instead of leaking 42 directories per run.
- App (`SessionModel`): the 8-second acknowledgement timeout after a network or 5xx
  error no longer inserts `requestId` into `settledRequestIds`, so a late
  `client_prompt` can resume the turn and a late `rpc_result` can settle it and clear
  the timeout error. `markIdle()` and pre-publish bridge RPC errors now reset
  `turnOverOnStream`.
- App (`AppModel`): `resyncOpenSessions` only appends the restart/missed-updates notice
  when `load()` actually starts, preventing a duplicate mid-reload notice on `hello` +
  `replay_gap`. `epochChanged` clears `lastEventId`; `close()` and `resolve()` check
  the active client after `await`; `pair()` normalizes trailing slashes; `refreshSessions()`
  guards against repeating pagination cursors.
- App UI: `PairingView` manual entry now uses the same trimmed URL/scheme/host/token
  validation as pairing links (rejecting empty hosts such as `https:///foo`);
  `ComposerView` checks `model.connection.isLive` in `onSubmit`, removes matching
  `PhotosPickerItem` entries when deleting a draft photo, and guards against
  out-of-order image loads; `SessionListView` disables the empty-state `New session`
  button while offline, sorts pending requests, and drops its force-unwrap;
  `NewSessionView` populates the default workspace when `model.info` arrives after
  appear; `SettingsView` avoids re-activating the active endpoint, drops a trailing
  space when the agent version is absent, and shows `restarting` for `backoff`; added
  missing accessibility labels on remove-attachment, attach-photo, session options, and
  copy-code controls.
- App tests: `BridgeProcess` deletes its `agm-appcore-*` temp directory in `deinit`,
  clears `readabilityHandler` on EOF, and stops the child if startup fails;
  `AppCoreIntegrationTests` uses an in-memory `UserDefaults` subclass so macOS never
  writes temporary `.plist` files into `~/Library/Preferences`.
- Scripts: `ios/scripts/ui-test.sh` resolves relative screenshot paths against the
  caller's working directory and waits on `$BRIDGE_PID` during cleanup;
  `ios/scripts/build-catalyst.sh` avoids the `pipefail` + `grep -q` SIGPIPE race and
  uses `uname -m`; `scripts/check-docs.py` skips `.git`/`.jj`/build dirs, strips inline
  code spans and `~~~` fences, and fails closed when no Markdown files are found;
  `make lint` includes `bridge/scripts/live-smoke.mjs`; `make version-check` also
  checks the top `CHANGELOG.md` heading; `make test-bridge-node20` mounts the repo
  read-only.
- Docs: aligned `README.md`, `docs/SETUP.md`, `docs/DESIGN.md`, `docs/OPERATIONS.md`,
  `docs/ARCHITECTURE.md`, `docs/TESTING.md`, and `bridge/README.md` with the current
  build and test behavior.

## [0.2.2] - 2026-12-15

The app and all of its tests now build with Xcode, the library and app model tests pass
in Xcode, and a UI test covers a full turn. The UI test has not run to completion yet;
see the README's Verification table.

### Added

- A UI test (`ios/UITests`) that drives the app in a new iOS Simulator against a bridge
  running the test agent: pair, start a session, send a message, approve the tool call,
  and read the reply. `make ui-test` runs it through `ios/scripts/ui-test.sh`, which
  fails unless the test passes. Run from Xcode without a bridge, the test is skipped.
- `make xcode-build`, `make xcode-test`, and `make ui-test`.
- Accessibility identifiers on the pairing link field, the Connect button, the message
  field, and the New session button of the empty session list.

### Changed

- `ios/project.yml` builds AntigravityKit and AntigravityAppCore as framework targets
  for iOS and macOS from `Sources/`, instead of depending on the Swift package, and adds
  test targets for both libraries and the UI test. In Xcode the app and both libraries
  treat compiler warnings as errors.
- The app model tests look for `node` in `NODE_BINARY` and common install folders as
  well as on `PATH`, because Xcode does not pass the shell's `PATH` to tests.

### Fixed

- The app model tests failed on macOS. Their helper resolved the workspace path with
  Foundation's `resolvingSymlinksInPath()`, which drops the leading `/private` of
  `/private/var/folders`, while the bridge reports the real path. Found by the first
  run in Xcode; the helper now uses `realpath(3)`.

## [0.2.1] - 2026-12-14

Fixes from a second round of independent review, and builds and tests for the app
that do not need Xcode.

### Security

- A symlink followed by `..` (for example `workspace/link/..`) could escape a
  workspace, because the bridge resolved `..` before symlinks and the agent after.
  Paths with `.` or `..` segments are now refused, and the agent receives the resolved
  path.
- One request with a malformed target, such as `GET http://a:99999/`, stopped the
  bridge. Such requests now get 400, and request errors can no longer stop the process.
- Method names such as `constructor` and `__proto__` passed the allowlist.
- After an agent restart, an answer meant for an old permission prompt could approve a
  new one, because the agent reuses its request ids. The bridge now assigns its own ids.
- All `AGM_*` variables, not only the token, are removed from the agent's environment.

### Fixed

- Bridge: events larger than 8 MB, such as a long prompt, were never delivered, so
  phones reconnected in a loop. Events are now written with backpressure, and a device
  is dropped only when 64 MB is queued for it. Image and audio data are left out of
  `client_prompt` events.
- Bridge: `session/cancel` left the session's permission prompts pending. They are now
  answered with `cancelled`, as ACP requires.
- Bridge: HTTP statuses now match the protocol doc: errors returned by the agent are
  200, and the bridge's "agent exited" error is 502.
- Bridge: the `127.` loopback check, port and token validation, folders whose names
  start with `..`, and `session/fork` without `cwd`.
- App: after a reconnect the app dropped the bridge's `hello` event (a regression in
  0.2.0), so it could stay "connecting" and miss restarts and pending prompts.
- App: history could appear twice after leaving and reopening a session; a session
  opened from an approval right after launch could never load; a proxy error on a long
  prompt stopped the spinner while the agent kept working; photos were resized at
  screen scale, up to three times too large; requests the app cannot show left the
  agent waiting; approvals could queue behind running prompts over plain HTTP; the
  working indicator did not animate.
- Project: XcodeGen no longer rewrites the Info.plist, and the test target that could
  not be signed was removed; tests run from the Swift package.
- Bridge: two devices loading the same session at once could get each other's history
  replay, so one showed nothing and the other showed it twice. Loads of a session now
  run one at a time, each with its own replay.
- Bridge: a reconnect that needed the whole replay buffer could be cut off by the
  per-device limit. The replay sent on connect no longer counts toward it; live events
  are also capped at 256 MB across devices, and a connection that makes no progress for
  60 seconds is dropped.
- Bridge: `session/cancel` now also answers the session's other pending requests,
  with error `-32800`.
- Bridge: workspace paths are resolved once and that same value is checked and passed on.
- App: a session opened from an approval while its folder is still unknown now opens
  anyway, so the approval can be answered.
- App: each bridge client releases its connection pool when it is no longer used.
- Bridge: stall detection now counts a drained connection as progress, so a slow phone
  that keeps reading is no longer dropped; replayed events count toward the total cap.
- App: when the bridge's `hello` arrives before the agent has started, the app fetches
  the agent's capabilities once it is ready, so photo attachments and forking appear.
- App: while another device loads a session's history, live updates from a running
  turn can be hidden with the replay (ACP does not mark replayed updates); the session
  now reloads once the event stream reports that turn's end. A device that opens a
  session mid-turn does the same.

### Added

- AntigravityAppCore: the app's model layer as a Swift package target, with end-to-end
  tests against the real bridge process.
- `ios/scripts/build-catalyst.sh`: compiles and links the whole app against UIKit
  without Xcode.
- `make test` runs every check without Xcode; Swift tests run in a Linux container
  built from the new `Containerfile`, and the Node 20 tests in one built from
  `Containerfile.node20`.
- Tests for HTTPS with a self-signed certificate, concurrent loads, and slow phones.

### Changed

- Sanitized the test fixture to use neutral model ids.
- Docs: corrections from review, including Remote Control details, the parity counts,
  and setup steps.

## [0.2.0] - 2026-12-14

### Added

- `agm-bridge serve -- <command> [args...]` runs any ACP agent instead of `agy acp`.
  Options that only apply to `agy` are rejected with it.
- CLI tests that run the `agm-bridge` command as a child process.
- README questions and answers, including why this project does not extend
  `agy remote-control`.

### Changed

- `session/list` results only include sessions inside the configured workspaces, so
  the phone no longer lists sessions it cannot open.
- The New session screen offers the modes the agent reports instead of a fixed list,
  and the app only requests modes and models the agent offers.
- Docs: MCP servers come from the CLI's configuration, not the desktop app's
  (feature parity changed from Supported to Partial). Setup instructions no longer
  assume a particular remote machine.

### Fixed

- Bridge tests failed on Node 20.10, the oldest supported version: a request timer
  that did not keep the process alive. They now pass on Node 20.10.0 and 26.8.2.
- App: after time in the background the event stream could look live while the
  socket was gone. It is now restarted on return and times out after 45 seconds
  without data.
- App: a restarted event stream could apply a replayed event twice.
- App: sign-in errors in Settings were ignored; they are now shown.

## [0.1.1] - 2026-12-14

Fixes from an independent review of 0.1.0.

### Security

- Workspace check: a symlink part-way along a path that does not exist yet could
  point outside a workspace. Paths are now checked by resolving the deepest existing
  parent.
- Lockout: behind `tailscale serve` all requests come from `127.0.0.1`, so ten wrong
  tokens could lock out every paired device. A valid token is now always accepted;
  the lockout only applies to wrong tokens.
- `AGM_TOKEN` is no longer passed to the agent's environment.

### Fixed

- App: a prompt refused by the bridge (for example too large, or locked out) left the
  session stuck as running.
- App: a bridge restart could start two reloads of the same session at once.
- Bridge: if forwarding a permission answer failed, the prompt was dropped instead of
  staying answerable.
- App: the agent-restart notice no longer claims a reload that happens later.
- Docs: listed the `agent_unavailable` and `internal` error codes and the webhook's
  `stopReason` field. LICENSE file mode is now 0644.

## [0.1.0] - 2026-12-14

First pre-release.

### Added

- `agm-bridge` 0.1.0: supervises `agy acp`, relays an allowlist of ACP methods over
  `POST /v1/rpc`, streams events over Server-Sent Events with `Last-Event-ID` replay,
  relays permission prompts with first-answer-wins, bearer-token auth with lockout,
  workspace containment with symlink resolution, refusal of phone-supplied stdio MCP
  servers, content-free webhook alerts, metadata-only audit log, automatic agent
  restart with backoff, and `serve`, `pair`, `token`, and `doctor` commands.
- AntigravityKit 0.1.0: ACP v1 types checked against Antigravity ACP Server 1.5.30,
  bridge client, WHATWG-conformant SSE parser, Transcript reducer, line diff, pairing
  links, and reconnect backoff.
- iOS app 0.1.0 (SwiftUI, iOS 17+): pairing by link or by hand, session list,
  new session, live chat with tool calls, diffs, plans, approvals, model and mode
  switching, slash-command autocomplete, image attachments, fork, reload, multi-device
  sync, local notifications, and Keychain token storage.
- Documentation: README, design doc, architecture, protocol, security, parity, setup,
  operations, testing, and UI design.

### Known limitations

- The iOS app has not been built in Xcode or run on a device yet.
- Conversations created in the desktop app are not listed (separate store).
- See [docs/PARITY.md](docs/PARITY.md) for the full list.
