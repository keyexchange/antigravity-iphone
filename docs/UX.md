# UI design

## Principles

1. **The conversation is the product.** Everything else is a sheet or a menu.
2. **Approvals are impossible to miss and hard to misread.** Orange card above the
   composer, the exact command in monospace, and the agent's own option names.
3. **Show progress, hide noise.** Tool calls are one line until you tap them.
   Thinking is collapsed. Plans collapse to a progress bar.
4. **Native first.** SwiftUI, SF Symbols, system materials, Dynamic Type,
   VoiceOver labels, light and dark mode.

## Visual language

| Element | Choice |
|---|---|
| Accent | Violet `#6B5BFA` to cyan `#2EC7F5` gradient |
| Surfaces | System materials (`.thinMaterial`, `.regularMaterial`) on the system background |
| Corners | 16 pt continuous for cards, 18 pt for message bubbles |
| Type | System font; monospaced footnote for code, commands, and output |
| Status colors | Orange waiting, cyan running, green done, red failed |
| Motion | Short `snappy` springs for expand and collapse; animated typing dots while a turn runs |
| Haptics | Light tap on send and approve; success on pairing; warning on stop and errors |

## Screens

```mermaid
flowchart LR
    Pair["Pair\nlink or address + token"] --> List
    List["Sessions\nstatus pill, approvals,\nworkspaces, search"] --> Chat
    List --> New["New session\nworkspace, mode, first message"]
    New --> Chat
    List --> Settings["Settings\ncomputers, bridge, workspaces, sign-in, about"]
    Chat["Chat\nplan, messages, tool calls,\napprovals, composer"] --> Menu["Session menu\nmode, model, usage, fork, reload, copy id"]
```

### Sessions

- Connection pill at the top: green "Agent ready 1.5.30", orange while connecting or
  restarting, red when the token is rejected, with a **Retry now** button.
- An "Approval needed" row for each pending prompt, across all sessions; tapping it
  opens that session.
- Sessions grouped by workspace folder, newest first. A running session shows an
  animated waveform icon. Swipe to close.

### Chat

- Your messages: right-aligned gradient bubbles. Agent replies: full-width text with
  Markdown and copyable code blocks.
- Tool calls: a card with an icon for the kind (terminal, pencil, magnifier...), the
  title, and a status label. Tap to see output, diffs, and the raw input.
- Plan: pinned under the navigation bar while it exists.
- Requests the app cannot show, such as a newer kind of agent question, get a card
  with a Dismiss button, so the agent is never left waiting.
- Composer: grows to six lines; typing `/` lists the agent's commands and skills; a
  photo button appears when the agent accepts images; Send becomes Stop while a turn runs.

## Accessibility

- All icons that act as buttons have text labels (`Label` or `accessibilityLabel`).
- Text uses Dynamic Type styles; nothing uses fixed font sizes except decorative icons.
- Color is never the only signal: tool status also has a text label.
- Long commands and output wrap or scroll horizontally instead of truncating silently;
  output over 20,000 characters is cut with a visible note.
- The working indicator stops animating when Reduce Motion is on, and VoiceOver reads it
  as "The agent is working".
