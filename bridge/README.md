# agm-bridge

The desktop half of [Antigravity Mobile](../README.md). It runs next to the
Antigravity agent (`agy acp`) and lets the iPhone app drive it over HTTPS.

- Node.js 20.10 or newer, **no dependencies**.
- One agent process shared by all your devices: `agy acp`, or any ACP agent.
- Localhost only by default; see [docs/SECURITY.md](../docs/SECURITY.md).

```bash
node bin/agm-bridge.js doctor
node bin/agm-bridge.js serve -w ~/code
node bin/agm-bridge.js pair --url https://<machine>.<tailnet>.ts.net
```

| Command | What it does |
|---|---|
| `serve [options] [-- <command> [args...]]` | Start the bridge. Runs `agy acp`, or the ACP agent command after `--` (`help` lists every option) |
| `pair --url <url> [--name <text>]` | Print the `agm://pair` link for the app |
| `token show` / `token rotate` | Show or replace the pairing token |
| `doctor` | Check Node, `agy`, token permissions, and the ACP handshake |
| `version` | Print the version |

## Source map

| File | Role |
|---|---|
| `bin/agm-bridge.js` | Command line |
| `src/config.js` | Flags, environment, safety checks, pairing link |
| `src/agent.js` | Starts, restarts, and talks to `agy acp` |
| `src/jsonrpc.js` | JSON-RPC 2.0 over newline-delimited JSON |
| `src/hub.js` | Event ring buffer, replay, SSE framing |
| `src/policy.js` | Method allowlist, timeouts, workspace and MCP checks |
| `src/auth.js` | Token storage, constant-time compare, lockout |
| `src/server.js` | HTTP routes, permission relay, audit log, webhook |
| `src/index.js` | Public module exports |
| `src/version.js` | Bridge and protocol version constants |

Protocol reference: [docs/PROTOCOL.md](../docs/PROTOCOL.md).
Tests: `npm test` (unit and end to end), `scripts/live-smoke.mjs` (real agent).
