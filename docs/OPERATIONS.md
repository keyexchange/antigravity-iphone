# Operations

## Logs

| What | Where |
|---|---|
| Bridge output | Terminal, or `~/Library/Logs/agm-bridge.log` (launchd), or `journalctl --user -u agm-bridge` (systemd) |
| Agent stderr | Bridge output when started with `-v` |
| Audit log | `~/.config/agm-bridge/audit.log` (rotated to `audit.log.1` at 10 MB) |

An audit line looks like this:

```json
{"ts":"2026-12-15T03:36:12.120Z","ip":"127.0.0.1","client":"My iPhone (iOS)","route":"POST /v1/rpc","method":"session/prompt","status":200,"ms":8123}
```

It never contains prompts, results, file paths from parameters, or tokens.

## Health checks

```bash
curl -s http://127.0.0.1:8787/v1/health            # {"ok":true,"protocolVersion":1}
curl -s http://127.0.0.1:8787/v1/info -H "Authorization: Bearer $(agm-bridge token show)" | jq .agent
```

`agent.state` should be `ready`. `backoff` means it is restarting; `failed`
means it gave up after 10 failed starts (restart the bridge after fixing the cause).

## Upgrading

1. Read [CHANGELOG.md](../CHANGELOG.md).
2. Replace the `bridge/` folder (or pull the repository) and restart the bridge.
   Open phones reconnect, see a new epoch, and reload their sessions.
3. Update the app from Xcode.

The bridge protocol is versioned (`protocolVersion`, an integer). A bridge and app with
the same `protocolVersion` work together.

## Rotating the token

```bash
agm-bridge token rotate
# restart the bridge, then pair each device again
```

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `could not find the "agy" CLI` | The Antigravity CLI is not installed, or is somewhere unusual | Install it, or pass `--agy /path/to/agy` |
| `could not find the agent command` | The command after `--` is not on `PATH` | Give its full path |
| An MCP server from the desktop app is missing | The ACP agent uses the CLI's MCP list | `agy mcp list`, then `agy mcp add` |
| `refusing to listen on 0.0.0.0 without TLS` | Safety check | Use `tailscale serve`, TLS flags, or `--allow-insecure-lan` |
| `token file ... has permissions 644` | File too open | `chmod 600 ~/.config/agm-bridge/token` |
| App says "The bridge rejected this device's token" | Token rotated or wrong | Pair again |
| App says "Too many failed attempts" | 10 bad tokens from that address | Wait 5 minutes, then pair again |
| App stuck on "Reconnecting" | Bridge down, or URL not reachable from the phone | `curl https://<url>/v1/health` from another device on the same network |
| "outside the bridge's allowed workspaces" | Session folder not under a `-w` folder | Add the folder with `-w` |
| Agent state `failed` | `agy acp` cannot start (often signed out) | `agm-bridge doctor`, then run `agy` to sign in |
| Sessions from the desktop app are missing | Separate stores | Expected; see [PARITY.md](PARITY.md) |
| No alert when the phone is locked | iOS suspended the app | Use `--notify-webhook` |
| A turn shows "running" after a network drop | Result not received yet | It settles from the event stream on reconnect; use **Reload from computer** in the session menu if needed |

## Resource use

- Memory: the replay buffer is capped at 64 MB, and queued SSE output is capped at
  64 MB of live events per device and 256 MB total across all devices (including
  initial replays); typical use is far lower.
- CPU: idle except when relaying events.
- One `agy acp` process per bridge (or one per session with `--process-per-session`).
