# Architecture

This page explains how the pieces fit together and how they behave when
things go wrong. For the reasoning behind each choice, see [DESIGN.md](DESIGN.md).

## Components

```mermaid
flowchart TB
    subgraph iOS["iPhone app"]
        Views["SwiftUI views\nSessionList, Chat, Composer,\nPermissionCard, ToolCall, Settings"]
        AppModel["AppModel (AntigravityAppCore)\nconnection, sessions, pending prompts"]
        SessionModel["SessionModel (one per open session)"]
        Kit["AntigravityKit\nBridgeClient, SSEParser,\nTranscript, ACP types, LineDiff"]
        Keychain[("Keychain\nbridge tokens")]
        Views --> AppModel
        Views --> SessionModel
        AppModel --> Kit
        SessionModel --> Kit
        AppModel --> Keychain
    end

    subgraph Bridge["agm-bridge"]
        HTTP["HTTP(S) server\nserver.js"]
        Auth["Auth + throttle\nauth.js"]
        Policy["Method allowlist +\nworkspace policy\npolicy.js"]
        Hub["Event hub\nring buffer + SSE fan-out\nhub.js"]
        Sup["Agent supervisor\nagent.js"]
        RPC["JSON-RPC peer\njsonrpc.js"]
        Audit[("audit.log")]
        HTTP --> Auth --> Policy
        HTTP --> Hub
        Policy --> Sup --> RPC
        Sup --> Hub
        HTTP --> Audit
    end

    Agent["agy acp\nor another ACP agent"]
    Kit -->|"HTTPS"| HTTP
    RPC -->|"stdin / stdout\nnewline-delimited JSON-RPC"| Agent
```

## A prompt, end to end

```mermaid
sequenceDiagram
    autonumber
    participant P as iPhone
    participant D as Other device
    participant B as Bridge
    participant A as agy acp

    P->>B: GET /v1/events (Last-Event-ID)
    D->>B: GET /v1/events
    B-->>P: hello (bridge, agent, workspaces, pending)
    P->>B: POST /v1/rpc session/prompt (requestId r1)
    B-->>P: event client_prompt r1
    B-->>D: event client_prompt r1 (shows the user message)
    B->>A: session/prompt
    A-->>B: session/update tool_call (pending)
    B-->>P: event notification
    B-->>D: event notification
    A->>B: session/request_permission (agent's id "1")
    B-->>P: event agent_request (bridge id "u1")
    B-->>D: event agent_request (bridge id "u1")
    P->>B: POST /v1/respond id "u1" allow
    B->>A: result: selected allow
    B-->>D: event agent_request_resolved (card disappears)
    A-->>B: tool_call_update completed, agent_message_chunk ...
    B-->>P: events
    A-->>B: result stopReason end_turn
    B-->>P: HTTP 200 result, and event rpc_result r1
    B-->>D: event rpc_result r1
```

The phone renders the turn's end from either the HTTP response or the
`rpc_result` event, whichever comes first. `SessionModel.finishPrompt` is
idempotent per request id.

## Bridge internals

### Agent supervisor states

```mermaid
stateDiagram-v2
    [*] --> stopped
    stopped --> starting: start()
    starting --> ready: initialize OK
    starting --> backoff: exit or init failure
    ready --> backoff: process exited
    backoff --> starting: after 0.5 s, 1 s, 2 s ... up to 30 s
    backoff --> failed: 10 failed starts in a row
    ready --> stopped: stop()
    failed --> [*]
```

When the agent exits:

- every in-flight call fails with error `-32099` ("agent process exited");
- pending permission prompts are cleared and devices get `agent_requests_cleared`.
  Prompts carry ids the bridge assigns, so an answer to an old prompt cannot reach a
  new one after the restart;
- the supervisor restarts the agent and re-runs `initialize`;
- devices see `agent_state` events and, once `restarts` increases and the state is
  `ready`, reload their open sessions with `session/load`.

### Event hub

- Every published event gets the id `<epoch>:<seq>`. The epoch is random per bridge
  process, so ids never collide across restarts.
- Up to 20,000 events or 64 MB are kept. Older events are evicted first.
- On connect, the bridge sends `hello` (not replayable), then a `replay_gap` if it
  cannot satisfy `Last-Event-ID`, then the missed events, then live events.
- Events are written with backpressure. When a device's connection is full, its events
  wait in a queue. The replay sent on connect counts only toward the total across
  devices. A device is disconnected, and replays on reconnect, when more than 64 MB of
  live events is queued for it, more than 256 MB across all devices, or when its
  connection is full and has not drained for 60 seconds (for example, a suspended phone).
- A comment line (`: ping`) every 15 seconds keeps proxies and NAT mappings open.

### Request handling

1. Authenticate (`Authorization: Bearer`, constant-time compare; after 10 wrong
   tokens in 5 minutes from one address, wrong tokens get `429`; a valid token is
   always accepted).
2. Parse JSON (`application/json`, size limit 25 MB by default, oversized bodies are
   drained up to 4x the limit and answered with `413`).
3. Check the method allowlist and validate parameters: workspace containment (no `.`
   or `..` segments, and the agent receives the resolved path) and MCP server types.
4. `initialize` is answered from the cached handshake. Notifications such as
   `session/cancel` are forwarded and answered `202`; for `session/cancel` the bridge
   also answers that session's pending permission prompts with `cancelled` and any
   other pending requests with error `-32800`. Everything else is forwarded
   with a per-method timeout (none for `session/prompt`).
5. For `session/list`, drop sessions whose `cwd` is outside the workspaces (the phone
   could not open them). Publish `rpc_result` and reply.
6. Append a metadata-only line to the audit log.

## App internals

### Connection loop (`AppModel.startStream`)

```mermaid
stateDiagram-v2
    [*] --> connecting
    connecting --> live: first event received
    live --> reconnecting: stream ended or network error
    connecting --> reconnecting: network error
    reconnecting --> connecting: after 1 s, 2 s, 4 s ... up to 30 s (±20% jitter)
    connecting --> failed: 401 (token rejected)
    reconnecting --> connecting: app returns to foreground
    live --> connecting: app returns from the background
    failed --> connecting: user taps Retry or re-pairs
```

The loop remembers the last event id and sends it on every reconnect. Two details
make this reliable on iOS:

- The stream request times out after 45 seconds without data. The bridge sends a
  comment every 15 seconds, so a silent connection is a dead one.
- After the app has been in the background, the stream is restarted even if it looks
  live, because iOS may have closed the socket without an error.

Each event is handled once: within one epoch an event id must be higher than the last
one handled, so events replayed after a restart are not applied twice.

### Event routing

| Event | Effect in the app |
|---|---|
| `hello` | Store bridge info; replace the pending-prompt table with the snapshot; if the epoch changed, reload open sessions |
| `replay_gap` | Reload open sessions (a session that is already reloading is skipped, so a restart that sends both `hello` and `replay_gap` triggers one reload) |
| `agent_state` | Update the status pill; when the agent is ready, fetch `/v1/info` again (a `hello` sent while the agent was starting has no handshake); if the agent restarted, reload open sessions |
| `notification` | Decode `session/update` and apply it to that session's `Transcript`. History replayed for another device is skipped. ACP does not mark replayed updates, so live updates of a running turn can be skipped with it; the session then reloads once the stream reports that turn's end (the `rpc_result` event comes after all of the turn's updates, unlike the HTTP reply). A device that opened the session mid-turn reloads after that turn for the same reason |
| `agent_request` | Add to pending; show the card in the session and a badge in the list; local notification if in the background |
| `agent_request_resolved` / `agent_requests_cleared` | Remove from pending |
| `client_prompt` | Show another device's message in the session; for this device's own prompt, confirm the bridge received it |
| `rpc_result` (prompt) | End the turn; show a notice for stop reasons other than `end_turn`; refresh the session list |

If sending a prompt fails at the network level and no `client_prompt` for it
arrives within 8 seconds, the app stops the spinner and says the message may not
have been sent. If the confirmation arrives later, the turn is shown as running again.

### Transcript reducer rules

- Consecutive chunks of the same role are merged into one message unless both
  carry different `messageId`s.
- `tool_call` creates an entry; `tool_call_update` replaces only the fields it
  carries (`content` and `locations` are replaced wholesale, as the ACP spec says).
  An update for an unknown id still creates an entry, so a device that joins mid-turn
  shows the work in progress.
- `plan` replaces the whole plan. `config_option_update` also updates the current
  model and mode.
- `resetHistory()` clears entries, tool calls, and the plan before a reload, but keeps
  mode, model, and command lists.

## Failure handling summary

| Failure | What happens |
|---|---|
| Phone loses network mid-turn | Turn continues on the computer. On reconnect the phone replays missed events. |
| iOS suspends the app | Same as above. Optional webhook can alert you when a permission prompt or turn end happens. |
| Agent crashes | In-flight calls fail with `-32099`; supervisor restarts it; phones reload open sessions when the `agent_state` event reports the restart. |
| Agent cannot start | After 10 attempts the state becomes `failed`; calls return `503` with code `-32098`. |
| Bridge restarts | New epoch; phones get `replay_gap` (`bridge_restarted`) and reload open sessions. |
| Two devices answer one prompt | First wins; second gets `409`; both clear the card. |
| Two devices load one session at once | The bridge runs the loads one after another, so each device gets its own complete replay. |
| Token rotated (`agm-bridge token rotate`) | After the bridge restarts with the new token, phones get `401` and show "Pair it again". |
