# Bridge protocol (v1)

The bridge exposes a small HTTP API. Calls go up with `POST`; everything the
agent does comes down a Server-Sent Events stream. The agent-facing half is
the [Agent Client Protocol](https://agentclientprotocol.com) (ACP) v1; the
bridge relays ACP method names and payloads unchanged.

- Base URL: whatever the phone can reach, e.g. `https://my-mac.tailnet.ts.net`.
- All bodies are JSON (`Content-Type: application/json`), UTF-8.
- Responses carry `Cache-Control: no-store`.

## Authentication

Every endpoint except `/v1/health` requires:

```http
Authorization: Bearer <token>
```

The token is 32 random bytes, base64url-encoded (43 characters), stored at
`~/.config/agm-bridge/token` with mode `0600`, or supplied in `AGM_TOKEN`
(at least 32 characters, no spaces).

Optional header `X-AGM-Client: <name>` (up to 64 characters) labels the device in
events and in the audit log.

After 10 failed attempts in 5 minutes from one address, further requests with a
wrong token from that address get `429` for 5 minutes. A request with the valid
token is always accepted, so a lockout cannot block your own devices (behind
`tailscale serve` every request comes from `127.0.0.1`).

## Pairing link

```text
agm://pair?u=<url-encoded base URL>&t=<token>&n=<display name>
```

Built with WHATWG `URLSearchParams` (a space in the name is encoded as `+`).
`u` must be `http` or `https` with a host. The app rejects tokens shorter than 32
characters.

## Endpoints

### `GET /v1/health`

No authentication. Reveals nothing beyond liveness.

```json
{ "ok": true, "protocolVersion": 1 }
```

### `GET /v1/info`

```json
{
  "bridge": {
    "name": "my-mac", "version": "0.2.3", "protocolVersion": 1,
    "epoch": "gtsRTpXH", "lastEventId": "gtsRTpXH:42", "connectedClients": 1
  },
  "agent": {
    "state": "ready", "restarts": 0, "startedAt": "2026-12-15T03:36:10.000Z",
    "lastExit": null,
    "agentInfo": { "name": "Antigravity ACP Server", "version": "1.5.30" },
    "initialize": { "protocolVersion": 1, "agentCapabilities": { "...": "..." }, "authMethods": [] }
  },
  "workspaces": [ { "path": "/Users/me/code", "name": "code" } ],
  "pendingAgentRequests": [ { "id": "b7e3c1d2-5f4a-4e8b-9c6d-2a1f0e9d8c7b", "method": "session/request_permission", "params": {}, "receivedAt": "..." } ]
}
```

`agent.state` is one of `stopped`, `starting`, `ready`, `backoff`, `failed`.

### `POST /v1/rpc`

Calls one ACP method on the agent.

```json
{ "method": "session/new", "params": { "cwd": "/Users/me/code", "mcpServers": [] }, "requestId": "optional-client-id" }
```

`requestId` (string, up to 128 characters) is echoed in the `client_prompt` and
`rpc_result` events so a device can match results that arrive over the stream.

Responses:

| Status | Body | Meaning |
|---|---|---|
| `200` | `{ "result": ... }` | The agent answered |
| `200` | `{ "error": { "code": <number>, "message": "..." } }` | The agent returned a JSON-RPC error |
| `202` | `{ "ok": true }` | A notification (`session/cancel`) was forwarded |
| `400` | `{ "error": { "code": -32601 or -32602, ... } }` | Method not allowed, or parameters rejected by the bridge's policy |
| `502` | `{ "error": { "code": -32099, ... } }` | The agent exited while the call was in flight |
| `503` | `{ "error": { "code": -32098, ... } }` | The agent is not running |
| `504` | `{ "error": { "code": -32097, ... } }` | The agent did not answer within the method's timeout |
| `500` | `{ "error": { ... } }` | Unexpected error in the bridge |

#### Allowed methods

| Method | Kind | Timeout | Policy |
|---|---|---|---|
| `initialize` | answered from cache | — | Returns the bridge's handshake result |
| `authenticate` | request | 10 min | Starts sign-in on the computer |
| `logout` | request | 60 s | |
| `session/new` | request | 120 s | `cwd` required and inside a workspace; `additionalDirectories` inside a workspace; no `.` or `..` path segments; the agent receives the resolved paths; `mcpServers` defaults to `[]`; stdio MCP refused unless `--allow-client-stdio-mcp` |
| `session/load` | request | 300 s | Same as `session/new`. Loads of the same session run one at a time, and each load's replayed history is tagged with its own `requestId` (see `replayFor`) |
| `session/resume` | request | 120 s | Same as `session/new` |
| `session/fork` | request | 120 s | Same as `session/new` |
| `session/list` | request | 60 s | Results only include sessions whose `cwd` is inside a workspace |
| `session/close` | request | 60 s | |
| `session/prompt` | request | none | Also publishes `client_prompt` |
| `session/set_mode` | request | 60 s | |
| `session/set_model` | request | 60 s | |
| `session/set_config_option` | request | 60 s | |
| `session/cancel` | notification | — | Answered `202`. The bridge also answers the session's pending permission prompts with `cancelled`, as ACP requires, and any other pending request of that session with error `-32800` |

Anything else returns `400` with code `-32601`. Workspace paths are compared
after resolving symlinks, so a link inside a workspace that points outside it is
rejected. Paths that do not exist yet are checked by resolving their deepest
existing parent, so a symlink part-way along a new path cannot escape either. Paths
with `.` or `..` segments are refused, because the agent would resolve them after
symlinks, and the agent always receives the resolved path.

### `POST /v1/respond`

Answers a request the agent sent to the client. Today that is
`session/request_permission`.

```json
{ "id": "b7e3c1d2-5f4a-4e8b-9c6d-2a1f0e9d8c7b", "result": { "outcome": { "outcome": "selected", "optionId": "allow" } } }
```

or, to dismiss without choosing:

```json
{ "id": "b7e3c1d2-5f4a-4e8b-9c6d-2a1f0e9d8c7b", "result": { "outcome": { "outcome": "cancelled" } } }
```

or a JSON-RPC error: `{ "id": "b7e3c1d2-5f4a-4e8b-9c6d-2a1f0e9d8c7b", "error": { "code": -32000, "message": "..." } }`.

| Status | Meaning |
|---|---|
| `200` | Forwarded to the agent |
| `400` | Malformed, or `optionId` is not one of the options the agent offered |
| `409` | Already answered (by this or another device) or no longer pending |
| `503` | The agent is not running (the request stays pending) |

`id` is the string from the `agent_request` event. The bridge assigns it and maps it to
the agent's own request id; the agent restarts its ids after a restart, so an id from
before a restart gets `409` instead of answering a newer prompt.

### `GET /v1/events`

Server-Sent Events. Send `Last-Event-ID` (header) or `?lastEventId=` (query) to
resume.

Stream layout:

```text
retry: 3000
event: hello
data: { ...same shape as GET /v1/info... }

event: replay_gap            (only if the bridge could not replay)
data: {"reason":"bridge_restarted"}

id: gtsRTpXH:43
data: {"kind":"notification","ts":"2026-12-15T03:36:12.120Z","data":{...}}

: ping                        (every 15 s)
```

`hello` and `replay_gap` carry no `id` and are never replayed. Every other event
has `id: <epoch>:<seq>` and a JSON envelope `{ "kind", "ts", "data" }`.

Events are written with backpressure: when a device's connection is full, its events
wait in a queue. The replay sent on connect is bounded by the replay buffer and counts
only toward the total across devices. A device is disconnected, and replays on reconnect, when more than 64 MB of live
events is queued for it, when more than 256 MB is queued across all devices, or when its
connection is full and has not drained for 60 seconds.

`replay_gap.reason` is `bridge_restarted` (epoch differs), `buffer_overflow`
(events were evicted; all buffered events follow), or `invalid_last_event_id`.
After a gap, reload open sessions with `session/load`.

#### Event kinds

| `kind` | `data` |
|---|---|
| `notification` | `{ method, params, replayFor? }`: an ACP notification, almost always `session/update`. `replayFor` is the `requestId` of an in-flight `session/load` whose history this is. |
| `agent_request` | `{ id, method, params, receivedAt }`: the agent is waiting for an answer via `/v1/respond`. `id` is assigned by the bridge |
| `agent_request_resolved` | `{ id, method, sessionId, result?, error?, client }` |
| `agent_requests_cleared` | `{ ids, reason: "agent_exited" }` |
| `client_prompt` | `{ requestId, sessionId, prompt, client }`: a device sent a prompt. Image, audio, and binary resource data is replaced by an empty string to keep the event small |
| `rpc_result` | `{ requestId, method, sessionId, result? , error? }`: any forwarded call finished |
| `agent_state` | `{ state, restarts, startedAt, lastExit, agentInfo }` |

#### `session/update` kinds seen from Antigravity

From the live capture and the ACP spec:

`agent_message_chunk`, `agent_thought_chunk`, `user_message_chunk` (during
`session/load`), `tool_call`, `tool_call_update`, `plan`,
`available_commands_update`, `current_mode_update`, `config_option_update`,
`session_info_update` (title), and `usage_update`
(`{ used, size, _meta.antigravity.turnUsage }`).

Antigravity adds `name` (tool name, such as `run_command`) and `args` to tool calls.

## Error codes

| Code | Source | Meaning |
|---|---|---|
| `-32700`…`-32603` | JSON-RPC | Standard errors |
| `-32097` | bridge | Timed out waiting for the agent |
| `-32098` | bridge | Agent is not running |
| `-32099` | bridge | Agent exited while the call was in flight |
| `-32800` | bridge, to the agent | A request the agent sent was cancelled by `session/cancel` |
| `unauthorized`, `locked_out`, `not_found`, `invalid_json`, `unsupported_media_type`, `payload_too_large`, `invalid_request`, `invalid_result`, `not_pending`, `agent_unavailable`, `internal` | bridge (string codes) | HTTP-level errors |

## Examples with curl

```bash
T=$(node bin/agm-bridge.js token show)
B=http://127.0.0.1:8787

curl -s $B/v1/info -H "Authorization: Bearer $T" | jq .agent.agentInfo

curl -s $B/v1/rpc -H "Authorization: Bearer $T" -H 'Content-Type: application/json' \
  -d '{"method":"session/new","params":{"cwd":"/Users/me/code"}}' | jq .result.sessionId

curl -N $B/v1/events -H "Authorization: Bearer $T"
```

## Versioning

The protocol version is reported in `/v1/health`, `/v1/info`, and `hello`.
Breaking changes bump it and move to a new path prefix (`/v2/`). New event kinds
and new fields are not breaking; clients must ignore what they do not know.
