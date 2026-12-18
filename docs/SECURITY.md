# Security

Whoever holds a bridge token can ask your agent to do anything your agent can
do on that computer, subject to the agent's own permission prompts. Treat the
token like an SSH key. This page describes the threat model and the controls in
place.

## Assets

1. The computer the agent runs on: files, shell, credentials, network position.
2. The conversation content: prompts, replies, code, command output.
3. The bridge token.

## Trust boundaries

```mermaid
flowchart LR
    Phone["iPhone app\n(token in Keychain)"] -->|"1: network"| Bridge["agm-bridge"]
    Bridge -->|"2: stdio, same user"| Agent["agy acp"]
    Agent -->|"3: agent permissions"| System["Files, shell, MCP, network"]
```

1. **Phone to bridge.** Untrusted network. Needs encryption and authentication.
2. **Bridge to agent.** Same user, same machine, private pipes. Trusted.
3. **Agent to system.** Governed by Antigravity's own permission settings and modes.

## Threats and controls

| Threat | Control |
|---|---|
| Someone on the network reaches the bridge | Listens on `127.0.0.1` by default. Refuses a non-loopback address without TLS unless `--allow-insecure-lan` is passed. Recommended exposure is `tailscale serve` (HTTPS, private to your tailnet). |
| Eavesdropping | HTTPS via Tailscale or `--tls-cert/--tls-key` (TLS 1.2 minimum). iOS App Transport Security blocks plain HTTP except to local-network addresses. |
| Token guessing | 256-bit random token; constant-time comparison; after 10 failures per address in 5 minutes, wrong tokens from that address get `429`. A valid token is always accepted, so the lockout cannot be used to lock out your devices when every request arrives from `127.0.0.1` via `tailscale serve`. |
| Token theft from the phone | Keychain item with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`: not synced to iCloud, not restorable to another device. |
| Token theft from the computer | Token file is created `0600` in a `0700` directory; the bridge refuses to start if the file is group or world readable. |
| Leaked token | `agm-bridge token rotate`, then restart the bridge. All devices must pair again. |
| Phone tries to work outside allowed folders | Every `cwd` and `additionalDirectories` entry must be inside a configured workspace, compared after resolving symlinks (for paths that do not exist yet, the deepest existing parent is resolved). Paths with `.` or `..` segments are refused, and the agent receives the resolved path, so it opens exactly what was checked. |
| Phone lists sessions from other folders | `session/list` results only include sessions inside a configured workspace. |
| Phone chooses which agent runs | The agent command is set by whoever starts the bridge (`serve -- <command>`), never by the phone. |
| Phone tries to start arbitrary programs via MCP | stdio MCP servers in session parameters are refused unless `--allow-client-stdio-mcp`. HTTP and SSE MCP servers are allowed. |
| Phone calls unexpected agent methods | Allowlist of ACP methods. Everything else returns `-32601`. |
| Agent asks the client to read or write files or run terminals | The bridge advertises no `fs` or `terminal` capability and refuses such requests itself; they are never relayed to a phone. |
| A forged or stale permission answer | The answer must use a pending request id and one of the option ids the agent offered. Ids are random per request, so an answer meant for a prompt from before an agent restart cannot answer a newer one. |
| Large uploads exhaust memory | 25 MB request limit (configurable); oversized bodies are drained up to 4x then the socket is closed. |
| Slow or suspended client exhausts memory | Live events queued for a device are capped at 64 MB, and all queued events at 256 MB across devices; a device whose connection is full and has not drained for 60 seconds is dropped. Dropped devices replay on reconnect. The replay buffer is capped at 20,000 events or 64 MB. |
| A malformed request stops the bridge | A request target the server cannot parse gets `400`, and an error while handling any request is answered with `500` without stopping the process. |
| Logs leak content | The audit log records time, address, client label, route, method, status, and duration only. No parameters, results, or tokens. The bridge logs agent stderr only with `--verbose`. |
| Webhook leaks content | Webhook payload is limited to event name, bridge name, session id, time, and (for `turn_ended`) the stop reason. |
| Bridge settings leak to the agent | `AGM_*` variables, including `AGM_TOKEN`, are removed from the agent's environment. The agent runs as the same user, so it can still read the token file; the bridge cannot hide the token from it. |
| Browser-based attacks (CSRF, DNS rebinding) | Every route except health requires the bearer header, which browsers do not attach automatically. No CORS headers are sent. `/v1/health` reveals only liveness and protocol version. |

## Things the bridge does not protect against

- **A compromised computer.** The bridge runs as you, with your permissions.
- **Approving something harmful.** The phone shows the exact command or tool input
  before you approve. Read it. Modes `auto` and `accept-edits`, and the flag
  `--dangerously-skip-permissions`, reduce or remove these prompts.
- **A compromised phone that is unlocked.** Anyone using your unlocked phone can
  use the app.
- **Reading a session by its id.** The bridge does not track which folder a session
  belongs to, so a token holder who knows the id of a session from another folder can
  ask the agent to load it, as long as the `cwd` they pass is an allowed workspace.

## Recommended deployment

1. Run the bridge on localhost and publish it with `tailscale serve`.
2. Give it only the workspaces you want reachable from the phone (`-w` per folder).
3. Keep the agent in `default` mode on the phone unless you are watching it.
4. Leave `--allow-client-stdio-mcp` and `--dangerously-skip-permissions` off.
5. Rotate the token if a device is lost: `agm-bridge token rotate`.
6. Review `~/.config/agm-bridge/audit.log` from time to time.

## Reporting a vulnerability

See [SECURITY.md](../SECURITY.md) in the repository root.
