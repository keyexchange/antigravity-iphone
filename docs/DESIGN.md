# Design doc: Antigravity Mobile

| | |
|---|---|
| **Author** | Prof Ash (ash@keyexchange.org) |
| **Status** | Implemented as 0.2.3 (pre-release). The app and its tests build with Xcode without code signing, and its model layer is tested end to end on Linux and macOS; the app has not run on a simulator or device yet. |
| **Last updated** | 2026-12-15 |
| **Applies to** | `bridge/` 0.2.3, `ios/` 0.2.3, bridge protocol v1, ACP v1 |

## 1. Summary

Antigravity Mobile lets a person drive their Antigravity agent from an iPhone.
The agent keeps running on the person's own computer. A small bridge process
on that computer exposes the agent's Agent Client Protocol (ACP) interface to
the phone over an authenticated HTTPS connection, and a native SwiftUI app
renders sessions, tool calls, plans, and permission prompts.

## 2. Background

Antigravity is a desktop agent. Its value comes from what it can reach: a
shell, the file system, project credentials, MCP servers, plugins, skills,
rules, and a browser. The Antigravity CLI ships an ACP server (`agy acp`) that
speaks JSON-RPC 2.0 over stdio. We confirmed its capabilities with a live
handshake (Antigravity ACP Server 1.5.30, re-tested with 1.5.31):

- Sessions: `session/new`, `load`, `resume`, `list`, `close`, `fork`, and additional directories.
- Prompts with text, images, audio, and embedded resources.
- Streaming updates: message and thought chunks, tool calls and updates, plans,
  available commands, current mode, config options, session title, and context usage
  (with Antigravity per-turn token usage in `_meta`).
- Modes `default`, `accept-edits`, `auto`, `plan`, and a list of selectable models.
- Agent-to-client `session/request_permission` with allow and deny options.

The capture is kept as a test fixture at
`bridge/test/fixtures/acp-capture.jsonl` (sanitized; see [TESTING.md](TESTING.md#test-fixture-provenance)).

## 3. Goals

1. **Same agent, same power.** Anything the desktop agent can do in a session,
   a phone user can ask it to do, because it is the same process with the same
   configuration.
2. **Real-time and multi-device.** Streamed output, tool status, and permission
   prompts reach every connected device within a second on a normal network.
3. **Survive mobile life.** iOS suspends apps, networks change, laptops sleep.
   Nothing the agent does is lost; a phone that reconnects catches up.
4. **Safe by default.** Nothing listens beyond localhost unless the user opts
   in; a phone can never widen what the agent may touch.
5. **Easy to run and audit.** One small dependency-free bridge; one Swift package
   plus a SwiftUI app; readable code; tests that use real protocol shapes.

## 4. Non-goals

- **Running the agent on the phone.** iOS forbids spawning processes and
  restricts JIT and file access. A phone-resident agent would lose the shell, the
  file system, MCP stdio servers, and most tools. Out of scope by design.
- **Replacing the desktop editor.** The phone is not a code editor. It shows diffs
  and output; editing happens through the agent.
- **A hosted relay service.** We do not run servers for users. Reachability comes
  from tools the user already trusts (Tailscale, a VPN, or their own TLS).
- **Push notifications through APNs, for now.** APNs needs a developer account and
  a push provider. The app uses local notifications plus an optional webhook.

## 5. Options considered

### 5.1 Where the agent runs

| Option | Verdict |
|---|---|
| Port the agent into the iOS app | Rejected. Not possible under iOS sandbox rules without losing the tools that make it useful. |
| Phone talks to a cloud-hosted agent | Rejected for now. Changes data residency and needs a service to operate. The CLI's `--remote-agent` flag exists and could be a future target. |
| Extend `agy remote-control` | Rejected. It is part of the Antigravity CLI, reaches the machine through a reverse tunnel that a hosted service brokers, and serves Antigravity only. The README's Q&A gives the full reasoning. |
| **Phone is a client for the agent on the user's computer** | **Chosen.** Full capability, data stays on the user's machine. |

### 5.2 Which agent interface to use

| Option | Verdict |
|---|---|
| Screen-scrape or automate the desktop UI | Rejected. Fragile, slow, and not an interface. |
| The desktop app's internal APIs | Rejected. They are not a public, documented interface. |
| `agy -p` print mode per prompt | Rejected. One process per turn, no interactive permission prompts, no live tool updates. |
| **`agy acp` (Agent Client Protocol)** | **Chosen.** A documented, versioned protocol with sessions, streaming, permissions, modes, and models. |

### 5.3 Phone-to-bridge transport

| Option | Verdict |
|---|---|
| Raw ACP over a WebSocket | Rejected. Needs a WebSocket server (a dependency or a hand-written RFC 6455 stack), and puts multi-client coordination and replay on the phone. |
| gRPC | Rejected. Heavy toolchain for a small surface. |
| **HTTP POST for calls + Server-Sent Events for pushes** | **Chosen.** Built into Node and `URLSession`; `Last-Event-ID` gives replay for free; easy to debug with `curl`; works through `tailscale serve` and ordinary reverse proxies. |

### 5.4 Bridge implementation language

Node.js with no dependencies. It is available on every developer Mac and
Linux workstation, starts fast, has first-class child-process and HTTP support, and a
zero-dependency package has no supply chain to audit. Python was a close second.
Go or Rust would need a build step.

### 5.5 Reachability

| Option | Verdict |
|---|---|
| **Tailscale (`tailscale serve`)** | **Recommended.** HTTPS with a valid certificate, private to the user's devices, no ports opened. |
| Bridge's own TLS (`--tls-cert/--tls-key`) | Supported for users with their own certificates. |
| Plain HTTP on the LAN | Allowed only with `--allow-insecure-lan`; iOS allows it only for local-network addresses. |
| Public port forwarding | Not documented and not recommended. |

## 6. Design

### 6.1 Components

- **`agm-bridge`** (`bridge/`): supervises one ACP agent process (`agy acp`, or any
  ACP agent command given after `--`), performs the ACP handshake, relays allowed
  methods, fans events out to devices, and enforces authentication and workspace
  policy. About 2,100 lines of JavaScript, including comments.
- **AntigravityKit** (`ios/Sources/AntigravityKit`): platform-neutral Swift
  library with ACP types, the bridge client, an SSE parser, a line diff, and the
  `Transcript` reducer that turns updates into renderable state.
- **AntigravityAppCore** (`ios/Sources/AntigravityAppCore`): the app's state, `AppModel`
  and `SessionModel`, with no UI code, so it can be tested end to end against the real
  bridge on Linux.
- **The app** (`ios/App`): SwiftUI screens that read those models.

See [ARCHITECTURE.md](ARCHITECTURE.md) for diagrams and state machines.

### 6.2 Key decisions

1. **One agent process, many devices.** The bridge owns the only ACP
   connection. Devices never speak raw ACP to the agent, so the bridge can
   cache `initialize`, route agent requests, and coordinate answers.
2. **Everything is an event.** Notifications, agent requests, results of calls,
   and even another device's prompt are published to a ring buffer with ids of
   the form `<epoch>:<seq>`. Devices render from events, so a device that missed
   the HTTP response to its own call still sees the result.
3. **Replay, then re-sync.** On reconnect the device sends `Last-Event-ID`. The bridge
   replays what it still has, or reports a gap (`bridge_restarted`,
   `buffer_overflow`), after which the app reloads open sessions with `session/load`.
4. **First answer wins.** Permission prompts are held in a pending table. The first
   valid answer is forwarded to the agent; later answers get `409`; every device
   is told the prompt is resolved.
5. **Policy at the edge.** The bridge only relays an allowlist of ACP methods,
   checks every `cwd` and additional directory against configured workspace roots
   (symlinks resolved), and refuses stdio MCP servers from the phone unless enabled.
6. **No client-side tools.** The bridge declares no `fs` or `terminal` capability,
   so the agent uses its own tools on the computer. Agent requests outside
   `session/*` are refused by the bridge and never reach a phone.
7. **History replay is tagged.** While a `session/load` is in flight, the bridge
   tags that session's notifications with the load's request id, so other devices
   do not append the replayed history a second time.
8. **Any ACP agent.** The bridge depends only on ACP. `serve -- <command>` runs another
   agent; options that only make sense for `agy` are rejected with it. The app treats
   Antigravity extensions (tool names, per-turn usage) as optional and offers only the
   modes and models the agent reports.
9. **The Transcript is a pure reducer.** All merging rules (chunk coalescing by
   message id, field-wise tool call updates, plan replacement) live in one tested
   value type, so the UI stays simple.

### 6.3 Data and privacy

- Prompts, replies, and files stay between the phone, the bridge, and the agent.
- `session/list` results are filtered to sessions inside the configured workspaces.
- The bridge keeps up to 20,000 events (64 MB cap) in memory for replay. Nothing is
  written to disk except the token and a metadata-only audit log.
- The optional webhook sends only an event name, the bridge name, the session id, a
  timestamp, and for finished turns the stop reason. It never sends prompt text, tool titles, or commands.
- The iOS app stores bridge URLs in `UserDefaults` and tokens in the Keychain with
  `AfterFirstUnlockThisDeviceOnly` (not synced, not in backups to other devices).

## 7. Alternatives rejected in detail

- **Answering permissions automatically on the bridge.** Rejected; a human must
  approve, as on the desktop. Users who want it can pass
  `--dangerously-skip-permissions`, which prints a warning.
- **Queueing a new prompt while a turn runs.** ACP runs one turn at a time per session.
  The app disables Send while a turn runs and offers Stop instead, rather than
  guessing at agent behavior.
- **Showing a QR code for pairing.** Deferred. A correct QR encoder would add code we
  could not verify end to end in this release; the `agm://` link travels by AirDrop or
  paste instead.

## 8. Risks

| Risk | Mitigation |
|---|---|
| Other ACP agents behave differently | Only Antigravity is tested. The app uses standard ACP fields and treats Antigravity extensions as optional. |
| ACP is still evolving | Unknown update kinds and enum values decode to `unknown` / `other` instead of failing; tests use captured real messages. |
| Token theft gives agent access | Localhost by default; HTTPS required off-host; token rotation; slow-down for wrong tokens after 10 bad attempts; audit log. |
| iOS suspends the app mid-turn | The turn keeps running on the computer; events replay on return; webhook for push alerts. |
| The bridge restarts and loses its buffer | Epoch change triggers `session/load` re-sync on every device. |
| The app has not run on a device yet | Stated plainly in the README; the core logic is tested on Linux and macOS; the app and its tests build with Xcode without code signing (and as Mac Catalyst without Xcode). |

## 9. Testing plan

See [TESTING.md](TESTING.md). In short: unit tests for every bridge module,
end-to-end tests with a real HTTP server and a child process that replays
captured agent messages, a live smoke test against the real agent, XCTest for
AntigravityKit and of the app's model layer against the real bridge (on Linux and in
Xcode on the iOS Simulator and macOS), an unsigned Xcode build of the app and every
test target, a Mac Catalyst compile and link of the whole app for machines without
Xcode, and a type-check in Swift 6 mode. A UI test drives the app in the iOS Simulator
through a full turn; it has not run to completion yet.

## 10. Future work

- APNs push through a small optional relay, as an alternative to the webhook.
- Voice prompts (ACP accepts audio; the agent advertises `audio: true`).
- QR pairing and Bonjour discovery on the local network.
- `session/resume` for faster re-attach when full history is not needed.
- iPad split view with a session list and chat side by side.
- Optional support for `agy --remote-agent` sessions.
