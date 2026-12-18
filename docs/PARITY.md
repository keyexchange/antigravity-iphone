# Feature parity with desktop Antigravity

The phone drives the **same agent** you run on your computer (`agy acp`), so
the agent's abilities are the desktop agent's abilities. What differs is the
**user interface around the agent**: some desktop surfaces have a phone
equivalent, some are partial, and some are not available through the agent's
public interface at all.

This page lists every area we know of. "Supported" means implemented
in the current source. Items that depend on the iOS app actually running are not yet
device-tested (see the README's verification table).

## Summary

| | Count |
|---|---|
| Supported | 24 |
| Partial | 7 |
| Not supported | 13 |

The app does **not** have 100% parity with the desktop app. The biggest gaps:
conversations started in the desktop app are not listed on the phone, there is no
code editor, and plugin side panels, artifacts, and browser recordings are not shown.

## Agent capabilities (what the agent can do for you)

| Capability | Phone | Notes |
|---|---|---|
| Run shell commands | Supported | Runs on the computer. You approve from the phone. |
| Read, create, and edit files | Supported | Edits arrive as tool calls with diffs. |
| Search code and the web | Supported | Agent tools. |
| MCP servers | Partial | The ACP agent uses the CLI's MCP servers (`agy mcp list`), which can differ from the desktop app's. Add missing ones with `agy mcp add`. |
| Rules (`AGENTS.md`, global and project) | Supported | Applied by the agent. |
| Skills | Supported | Listed in slash-command autocomplete from `available_commands_update`. |
| Plugins | Supported | Installed plugins load in the ACP agent; their skills appear in slash-command autocomplete. |
| Slash commands: `/goal`, `/plan`, `/grill-me`, `/schedule`, `/browser`, `/compact`, `/learn` | Supported | The agent advertises them; the phone sends them as prompts. |
| Browser agent | Supported | Runs on the computer. The phone sees its tool calls, not the browser window. |
| Image input | Supported | Photos attached from the library, downscaled to 2048 px. |
| Audio input | Not supported | The agent accepts audio (`promptCapabilities.audio`); the app has no recorder yet. Use the iOS keyboard's dictation instead. |

## Session features

| Feature | Phone | Notes |
|---|---|---|
| Start a session in a workspace | Supported | Workspaces are set on the bridge with `-w`. |
| Streamed replies and thinking | Supported | Thinking is collapsible. |
| Tool calls with live status | Supported | Waiting, Running, Done, Failed. |
| Permission prompts (allow, deny) | Supported | Shows the command and input. First device to answer wins. |
| Plans | Supported | Collapsible checklist with progress. |
| Stop a running turn | Supported | `session/cancel`. |
| Switch mode (Default, Accept edits, Auto, Plan) | Supported | |
| Switch model | Supported | All models the agent lists, including effort variants. |
| Context usage and per-turn tokens | Supported | From `usage_update`. |
| Session title | Supported | From `session_info_update`. |
| Session list, grouped by workspace, searchable | Supported | From `session/list`. |
| Reopen a session with full history | Supported | `session/load`. |
| Fork a session | Supported | Shown when the agent supports `fork`. |
| Close a session | Supported | Swipe action, `session/close`. |
| Several devices on one session | Supported | Prompts, answers, and results sync across devices. |
| Markdown in replies | Partial | Inline styles, lists as text, and fenced code blocks. No tables, images, or Mermaid diagrams. |
| Diffs | Partial | Line diff per file. No side-by-side view, no syntax highlighting. |
| Terminal output | Partial | Output shown when the agent includes it in the tool result. Live terminal streams (ACP `terminal` content) are shown as a placeholder. |
| Send a message while a turn is running | Not supported | Stop the turn first. ACP runs one turn at a time per session. |
| Notifications | Partial | Local notifications while the app is still running in the background. When iOS suspends the app, use the bridge's `--notify-webhook` with a push service of your choice. No push notifications through APNs yet. |
| Sign-in | Partial | The Settings screen can trigger the agent's sign-in methods, but sign-in completes on the computer. |

## Desktop app surfaces

| Surface | Phone | Why |
|---|---|---|
| Conversations started in the desktop app | Not supported | `agy acp` keeps its own conversation store (under `~/.gemini/antigravity-cli`). Conversations created in the desktop app are not returned by `session/list` (confirmed with a live handshake). Sessions started from the phone are saved in the CLI store, not the desktop app's store. |
| Rename, pin, star, archive, tag, group conversations | Not supported | Not part of ACP; Antigravity's ACP server offers no calls for them. |
| Projects | Not supported | Projects are a desktop concept. The phone uses the bridge's workspace folders. |
| Code editor and file explorer | Not supported | Non-goal. The phone is a client for the agent, not an IDE. |
| Artifacts pane (plans, reports, walkthroughs) | Not supported | Artifacts are files the agent writes; the phone shows the tool call, not a rendered artifact. |
| Plugin side panels (sidecars) | Not supported | Desktop web views; not exposed over ACP. |
| Generative UI widgets | Not supported | Desktop-only renderer. |
| Browser recordings and screenshots | Not supported | Stored on the computer; not exposed over ACP. |
| Swarm and Teamwork boards | Not supported | Desktop UI. The agent can still run these modes; you see its tool calls. |
| Plugin and MCP management (install, enable, sign in) | Not supported | Use `agy plugin`, `agy mcp` on the computer. |
| Settings UI | Not supported | Use the desktop app or `agy` on the computer. |
| Quota and usage view | Partial | Send `/usage` in a session (Antigravity CLI 1.5.31 and later) for context use, token counts, and account quota. There is no dedicated screen. |

## Closing the gaps

Most "Not supported" items need an interface the agent does not offer over
ACP today. If Antigravity adds ACP extensions for them, the bridge can relay them
without changes to its security model. The items we can add without new agent
interfaces are listed under "Future work" in [DESIGN.md](DESIGN.md).
