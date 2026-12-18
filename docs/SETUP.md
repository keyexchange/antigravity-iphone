# Setup guide

This takes about ten minutes the first time.

## What you need

| On the computer | On the phone side |
|---|---|
| macOS or Linux | iPhone or iPad on iOS 17 or later |
| Node.js 20.10 or newer | A Mac with Xcode 16 or later to build the app (builds without code signing, and its library and app model tests pass, with Xcode 27.3) |
| The Antigravity CLI (`agy`), signed in | An Apple ID (free) or developer account for signing |
| Optional: Tailscale | Optional: Tailscale on the phone |

Check the computer side:

```bash
node --version          # v20.10 or newer
agy --help              # the Antigravity CLI
cd bridge && node bin/agm-bridge.js doctor
```

`doctor` checks Node, finds `agy` (on `PATH`, in `$AGM_AGY`, or at
`~/.gemini/bin/agy`), checks the token file permissions, and performs a real ACP
handshake. Expected output:

```text
[ok]   Node.js 26.8.2 (need 20.10 or newer)
[info] No token yet at /Users/me/.config/agm-bridge/token; one is created on first "serve" or "pair".
[ok]   agy CLI /Users/me/.gemini/bin/agy
[ok]   ACP handshake: Antigravity ACP Server 1.5.31 (protocol 1)
       loadSession=true list=true image=true
```

If the handshake fails, run `agy` once in a terminal to sign in.

## 1. Start the bridge

```bash
cd bridge
node bin/agm-bridge.js serve -w ~/code -w ~/notes
```

`-w` sets the folders the phone may open sessions in (repeat it for more than
one). Without `-w` the current folder is used. The bridge listens on
`127.0.0.1:8787`.

Optional: install the command globally with `npm link` (inside `bridge/`), then
use `agm-bridge` anywhere.

## 2. Make it reachable from the phone

### Option A: Tailscale (recommended)

1. Install Tailscale on the computer and the phone, and sign in to the same tailnet.
2. On the computer:

   ```bash
   tailscale serve --bg 8787
   tailscale serve status          # shows https://<machine>.<tailnet>.ts.net
   ```

You get HTTPS with a valid certificate, reachable only from your own devices. Your
tailnet needs MagicDNS and HTTPS certificates turned on (DNS page of the Tailscale
admin console).

### Option B: your own TLS certificate

```bash
node bin/agm-bridge.js serve -w ~/code --host 0.0.0.0 \
  --tls-cert /path/fullchain.pem --tls-key /path/privkey.pem
```

The certificate must be trusted by iOS (a public CA, or a profile you installed).

### Option C: plain HTTP on your home network

```bash
node bin/agm-bridge.js serve -w ~/code --host 0.0.0.0 --allow-insecure-lan
```

iOS allows plain HTTP only to local-network addresses (for example
`http://192.168.1.20:8787`). Traffic, including the token, is not encrypted.
Use this only on a network you trust.

### A remote Linux machine

Keep the bridge on `127.0.0.1` on the remote machine. If you can install Tailscale
there, run `tailscale serve --bg 8787` on it. Otherwise forward the port to a machine
that runs Tailscale:

```bash
ssh -N -L 8787:127.0.0.1:8787 you@remote-host   # on the machine with Tailscale
tailscale serve --bg 8787                       # on the same machine
```

## 3. Pair the phone

```bash
node bin/agm-bridge.js pair --url https://<machine>.<tailnet>.ts.net --name "Work Mac"
```

It prints a link like `agm://pair?u=...&t=...&n=Work+Mac`. Send it to your phone
(AirDrop, Notes, or Messages to yourself) and tap it, or copy it and use
**Paste from clipboard** on the app's pairing screen. The link contains the token;
delete the message afterwards.

You can also enter the address and the token by hand (`agm-bridge token show`).

## 4. Build and install the app

```bash
brew install xcodegen
cd ios
xcodegen                         # creates AntigravityMobile.xcodeproj
open AntigravityMobile.xcodeproj
```

In Xcode:

1. Select the **AntigravityMobile** target, open **Signing & Capabilities**, and choose
   your team. Change the bundle identifier (`dev.agm.AntigravityMobile`) to one you own.
2. Pick your iPhone as the run destination and press Run.
3. On first launch on a device with a free Apple ID, trust the developer profile in
   **Settings > General > VPN & Device Management**.

Run the tests from Xcode with **Product > Test**. The `AntigravityMobile` scheme runs
the AntigravityKit tests in the Simulator; the UI test in that scheme is skipped,
because it needs a bridge. The `AntigravityMacTests` scheme runs the AntigravityKit
and app model tests on macOS. From the repository root:

```bash
make xcode-test   # both schemes from the command line
make ui-test      # starts a bridge and drives the app in a new Simulator
```

See [TESTING.md](TESTING.md) for what each test covers.

## 5. Keep the bridge running

### macOS (launchd)

Edit the paths in `bridge/contrib/dev.agm.bridge.plist`, then:

```bash
cp bridge/contrib/dev.agm.bridge.plist ~/Library/LaunchAgents/
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/dev.agm.bridge.plist
tail -f ~/Library/Logs/agm-bridge.log
```

### Linux (systemd user service)

```bash
mkdir -p ~/.config/systemd/user
cp bridge/contrib/agm-bridge.service ~/.config/systemd/user/
# edit the ExecStart path and workspace
systemctl --user daemon-reload
systemctl --user enable --now agm-bridge
loginctl enable-linger "$USER"
```

## Using another ACP agent

The bridge runs `agy acp` unless you give another ACP agent's command after `--`:

```bash
node bin/agm-bridge.js serve -w ~/code -- /path/to/agent --its-acp-flags
```

Everything after `--` is passed to the agent unchanged. The options that only apply to
`agy` (`--agy`, `--agent`, `--add-dir`, `--sandbox`, `--process-per-session`,
`--dangerously-skip-permissions`) cannot be combined with it. `doctor` checks `agy`
only. This project has been tested with Antigravity only.

## 6. Optional: alerts when the app is closed

iOS suspends background apps after a short time, so the app cannot watch the
stream forever. The bridge can call a webhook when the agent needs approval or a
turn ends:

```bash
node bin/agm-bridge.js serve -w ~/code --notify-webhook https://ntfy.example.com/my-private-topic
```

The payload is JSON with no conversation content:

```json
{ "event": "permission_requested", "bridge": "work-mac", "sessionId": "…", "at": "2026-12-15T03:36:12.000Z" }
```

`event` is `permission_requested` or `turn_ended` (with `stopReason`). Point it at
any push service you trust, such as a self-hosted ntfy server.

## Configuration reference

| Flag | Environment | Default | Purpose |
|---|---|---|---|
| `-w, --workspace` | `AGM_WORKSPACES` (`:`-separated) | current folder | Folders the phone may use |
| `--host` | `AGM_HOST` | `127.0.0.1` | Listen address |
| `--port` | `AGM_PORT` | `8787` | Listen port |
| `--name` | `AGM_NAME` | host name | Name shown in the app |
| `--tls-cert`, `--tls-key` | `AGM_TLS_CERT`, `AGM_TLS_KEY` | none | Serve HTTPS |
| `--allow-insecure-lan` | | off | Permit plain HTTP off localhost |
| `-- <command> [args...]` | | `agy acp` | Run another ACP agent instead of `agy` |
| `--agy` | `AGM_AGY` | auto | Path to `agy` (agy only) |
| `--agent` | | | `agy acp --agent` (agy only) |
| `--add-dir` | | | `agy acp --add-dir`, repeatable (agy only) |
| `--sandbox` | | off | `agy acp --sandbox`, terminal restrictions (agy only) |
| `--process-per-session` | | off | `agy acp --process-per-session` (agy only) |
| `--dangerously-skip-permissions` | | off | Auto-approve all tools; not recommended (agy only) |
| `--allow-client-stdio-mcp` | | off | Let the phone attach stdio MCP servers |
| `--notify-webhook` | `AGM_NOTIFY_WEBHOOK` | none | Content-free alerts |
| `--state-dir` | `AGM_STATE_DIR` | `$XDG_CONFIG_HOME/agm-bridge`, else `~/.config/agm-bridge` | Token and audit log |
| | `AGM_TOKEN` | from file | Use this token instead of the file |
| `--max-body-mb` | | `25` | Request size limit |
| `-v, --verbose` | | off | Log agent stderr and state changes |
