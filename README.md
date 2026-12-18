<div align="center">

# Antigravity Mobile

**Use your Antigravity agent from your iPhone.**

Start sessions, follow the agent's work live, approve commands, and review diffs
from your phone while the agent keeps running on your own computer.

![License](https://img.shields.io/badge/license-Apache--2.0-blue)
![iOS](https://img.shields.io/badge/iOS-17%2B-black)
![Node](https://img.shields.io/badge/node-%E2%89%A520.10-339933)
![Protocol](https://img.shields.io/badge/ACP-v1-2ec7f5)

[Quick start](#quick-start) · [How it works](#how-it-works) · [Q&A](#questions-and-answers) · [Setup](docs/SETUP.md) · [Design](docs/DESIGN.md) · [Security](docs/SECURITY.md) · [Feature parity](docs/PARITY.md)

</div>

Antigravity also has built-in remote access, `agy remote-control`. See
[how this project differs](#why-not-extend-agy-remote-control).

## How it works

The agent keeps running on your computer, where it has your shell, files, credentials,
and tools. A small bridge on the same computer exposes it to your phone over an
authenticated connection, and the app is a native client for it.

```mermaid
flowchart LR
    subgraph Phone["iPhone"]
        App["Antigravity Mobile app\nSwiftUI + AntigravityKit"]
    end
    subgraph Computer["Your Mac or Linux machine"]
        Bridge["agm-bridge\nNode.js, no dependencies"]
        Agent["agy acp\nor another ACP agent"]
        Tools["Shell, files, MCP,\nskills, plugins"]
    end
    App -->|"HTTPS: POST /v1/rpc\nSSE: GET /v1/events"| Bridge
    Bridge -->|"JSON-RPC over stdio\n(Agent Client Protocol v1)"| Agent
    Agent --> Tools
```

1. `agm-bridge serve` starts the agent and performs the ACP handshake once.
2. The app calls agent methods with `POST /v1/rpc`: start a session, send a prompt,
   change the model.
3. Everything the agent emits, such as streamed text, tool calls, plans, and permission
   prompts, reaches every connected device over Server-Sent Events. A device that was
   asleep catches up on what it missed.
4. When the agent asks for permission, any paired device can answer. The first answer
   wins, and the prompt disappears on the other devices.

## Features

| Feature | What you get |
|---|---|
| Live sessions | Streamed replies, thinking, tool calls with live status, and plans |
| Approvals | Allow or deny each command or edit, with the exact command and its input |
| Diffs and output | Line diffs for file edits, command output, and raw tool input |
| Models and modes | Every model and mode the agent offers; for Antigravity, Default, Accept edits, Auto, and Plan |
| Slash commands and skills | Autocomplete for the commands and skills the agent advertises, such as `/goal` and `/plan` |
| Images | Photos attached to a prompt, downscaled on the phone first |
| History | Sessions grouped by workspace, full history when you reopen one, and forking |
| Several devices | Prompts, approvals, and results stay in sync across your phone and iPad |
| Reconnects | Automatic reconnect with backoff, replay of missed events, and recovery after agent or bridge restarts |
| Private by default | Bridge listens on localhost only, token in the iOS Keychain, audit log without content |

What the phone does not do compared with the desktop app is listed in
[feature parity](docs/PARITY.md).

## Quick start

On the computer (macOS or Linux) you need Node.js 20.10 or newer and the Antigravity
CLI (`agy`), signed in. To build the app you need Xcode 16 or newer; the app builds
without code signing, and its library and app model tests pass, with Xcode 27.3.

**1. Start the bridge**, from the repository root:

```bash
cd bridge
node bin/agm-bridge.js doctor            # checks Node, agy, and the ACP handshake
node bin/agm-bridge.js serve -w ~/code   # -w: a folder the phone may work in
```

**2. Make it reachable over HTTPS.** With [Tailscale](https://tailscale.com) on the
computer and the phone, run this in a second terminal:

```bash
tailscale serve --bg 8787                # serves https://<machine>.<tailnet>.ts.net
```

Other options, including your own TLS certificate, are in the
[setup guide](docs/SETUP.md#2-make-it-reachable-from-the-phone).

**3. Pair your phone**, in the second terminal from `bridge/`:

```bash
node bin/agm-bridge.js pair --url https://<machine>.<tailnet>.ts.net
```

Send the `agm://pair?...` link it prints to your phone and tap it, or paste it into
the app. The app checks the bridge and stores the token in the Keychain.

**4. Build the app**, from the repository root:

```bash
brew install xcodegen
cd ios && xcodegen && open AntigravityMobile.xcodeproj
```

In Xcode, choose your signing team, change the bundle identifier to one you own, select
your iPhone, and run.

## Questions and answers

### Why not extend `agy remote-control`?

Remote Control is built into the Antigravity CLI and runs either as a background
service (`agy remote-control start`) or inside a CLI session (`--remote-control`). It
keeps a reverse tunnel open so its browser view, which also works on phones, can reach
your machine from anywhere, and it uses a direct WebRTC connection when it can. If you
only use Antigravity and want the least setup, use it.

This project is for needs that extending Remote Control would not meet:

1. **It builds on a public contract.** The bridge depends only on the Agent Client
   Protocol (ACP), a documented, versioned protocol that Antigravity ships as `agy acp`.
   Antigravity can change Remote Control without breaking this project. Extending
   Remote Control would mean changing Antigravity itself.
2. **No hosted service required.** The bridge registers with nothing. You decide how
   your phone reaches it: your local network, your own TLS endpoint, or a VPN you
   already use, such as Tailscale. Remote Control's reverse tunnel depends on a hosted
   service.
3. **It is not tied to one agent.** The bridge speaks plain ACP and can start any ACP
   agent with `agm-bridge serve -- <command>`. Remote Control serves Antigravity only.
   So far this project has been tested with Antigravity only.
4. **The app is yours to change.** It is a native SwiftUI app with the token in the
   Keychain, haptics, system notifications, and photo attachments, and you can modify
   and build it yourself.
5. **It is small enough to audit.** The bridge is about 2,100 lines of JavaScript,
   including comments, with no dependencies.

<sub>Remote Control details come from `agy --help`, `agy remote-control --help`, and the Antigravity CLI changelog (1.5.31).</sub>

### Does the agent run on the phone?

No. The agent needs a shell, your files, your credentials, and tools such as MCP
servers, and iOS apps cannot start other programs. The agent keeps running on your
computer and the phone drives it. It uses your rules, skills, and plugins. MCP servers
come from the CLI's configuration (`agy mcp list`), which can differ from the desktop
app's.

### Can I see conversations from the desktop app?

No. `agy acp` keeps its own conversation store, separate from the desktop app's. The
phone lists the ACP agent's sessions in your workspaces, and the desktop app does not
show them.

### What happens if my phone loses its connection?

The agent keeps working on your computer. When the app reconnects, the bridge replays
the events it missed (it keeps up to 20,000), or the app reloads the session if the
bridge restarted. Permission prompts wait on the bridge until a device answers.

### Is it safe to expose my agent this way?

The bridge listens only on localhost unless you configure it otherwise, refuses plain
HTTP off localhost by default, and requires a secret token (256 random bits unless you
supply your own) on every request except a health check. Sessions only run in folders
you allow. Read the [security model](docs/SECURITY.md), including its limitations,
before exposing it.

## Documentation

| Document | What it covers |
|---|---|
| [Setup guide](docs/SETUP.md) | Install, pair, Tailscale or TLS, other ACP agents, running at login |
| [Design doc](docs/DESIGN.md) | Goals, non-goals, options considered, and decisions |
| [Architecture](docs/ARCHITECTURE.md) | Components, data flow, state machines, and failure handling |
| [Bridge protocol](docs/PROTOCOL.md) | Every endpoint, event, and error, with examples |
| [Security](docs/SECURITY.md) | Threat model, controls, limitations, and safe deployment |
| [Feature parity](docs/PARITY.md) | What matches the desktop app, what does not, and why |
| [Operations](docs/OPERATIONS.md) | Logs, audit trail, upgrades, and troubleshooting |
| [Testing](docs/TESTING.md) | What each check covers and how to run it |
| [UI design](docs/UX.md) | Screens, visual language, and accessibility |

## Repository layout

```text
antigravity-mobile/
├── bridge/                         Desktop bridge (Node.js 20.10+, no dependencies)
│   ├── bin/agm-bridge.js           Command line: serve, pair, token, doctor
│   ├── src/                        Agent supervisor, JSON-RPC, event hub, policy, auth, HTTP
│   ├── test/                       Unit, end-to-end, and CLI tests; fixtures from a real agent
│   ├── scripts/live-smoke.mjs      Live test against the real agent
│   └── contrib/                    launchd and systemd service files
├── ios/
│   ├── Package.swift               Swift package: AntigravityKit and AntigravityAppCore
│   ├── Sources/AntigravityKit/     Protocol types, SSE parser, transcript model, client
│   ├── Sources/AntigravityAppCore/ App state: connection, sessions, agent requests
│   ├── Tests/                      Unit tests and end-to-end tests against the bridge
│   ├── UITests/                    UI test that drives the app in the iOS Simulator
│   ├── App/                        SwiftUI screens and Info.plist
│   ├── project.yml                 XcodeGen project
│   └── scripts/                    UI test runner; build and type-check without Xcode
├── docs/                           Design, architecture, protocol, security, and the rest
├── scripts/check-docs.py           Link and anchor check for the docs
├── Containerfile                   Linux test image: Swift 6.1 and Node
├── Containerfile.node20            Node 20.10 test image with openssl
└── Makefile                        make test (no Xcode needed) and the Xcode checks
```

## Contributing

Contributions are welcome. Read [CONTRIBUTING.md](CONTRIBUTING.md) and the
[code of conduct](CODE_OF_CONDUCT.md). Report security issues as described in
[SECURITY.md](SECURITY.md).

## License

Copyright 2026 KeyExchange. Licensed under the [Apache License, Version 2.0](LICENSE).
See [NOTICE](NOTICE).

This is an unofficial, independent open-source project and is not affiliated with or
endorsed by Google. "Antigravity" is a Google product name, used here only to say what
this software connects to.

Author: Prof Ash (ash@keyexchange.org)
