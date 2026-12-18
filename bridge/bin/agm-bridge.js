#!/usr/bin/env node
// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import { existsSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { parseArgs } from 'node:util';
import { AgentSupervisor } from '../src/agent.js';
import { defaultStateDir, generateToken, loadOrCreateToken, writeToken } from '../src/auth.js';
import { buildConfig, pairingLink, resolveAgy, stripBridgeEnv } from '../src/config.js';
import { createBridge } from '../src/server.js';
import { BRIDGE_VERSION } from '../src/version.js';

const HELP = `agm-bridge ${BRIDGE_VERSION} - use your coding agent from your iPhone

Usage:
  agm-bridge serve [options] [-- <command> [args...]]
                                    Start the bridge. It runs "agy acp", or the
                                    ACP agent command given after "--"
  agm-bridge pair --url <url> [--name <text>]
                                    Print the pairing link for the iPhone app
  agm-bridge token show|rotate      Show or replace the pairing token
  agm-bridge doctor                 Check Node, agy, and the ACP handshake
  agm-bridge version

Serve options:
  -w, --workspace <dir>             Folder the phone may open sessions in (repeatable; default: cwd)
      --host <addr>                 Listen address (default 127.0.0.1)
      --port <n>                    Listen port (default 8787)
      --name <text>                 Name shown in the app (default: host name)
      --tls-cert <file> --tls-key <file>
                                    Serve HTTPS directly
      --allow-insecure-lan          Allow plain HTTP on a non-loopback address
      --allow-client-stdio-mcp      Let the phone attach stdio MCP servers
      --notify-webhook <url>        POST a content-free JSON event on permission prompts and finished turns
      --state-dir <dir>             Where the token and audit log live (default ~/.config/agm-bridge)
      --max-body-mb <n>             Max request size, for image attachments (default 25)
  -v, --verbose                     Log agent stderr and state changes

Options for agy only (not allowed with "--"):
      --agy <path>                  Path to the agy CLI
      --agent <name>                Passed to "agy acp --agent"
      --add-dir <dir>               Passed to "agy acp --add-dir" (repeatable)
      --sandbox                     Run the agent with terminal restrictions
      --process-per-session         Isolate each session in its own agent worker
      --dangerously-skip-permissions
                                    Auto-approve every tool call (not recommended)

Environment: AGM_HOST, AGM_PORT, AGM_WORKSPACES, AGM_NAME, AGM_AGY, AGM_TOKEN,
AGM_TLS_CERT, AGM_TLS_KEY, AGM_NOTIFY_WEBHOOK, AGM_STATE_DIR.
Docs: docs/SETUP.md and docs/PROTOCOL.md in the repository.`;

function parseSubcommandArgs(argv, options) {
  try {
    const { values } = parseArgs({ args: argv, options: { 'state-dir': { type: 'string' }, ...options }, strict: true, allowPositionals: false });
    return { stateDir: values['state-dir'] ?? process.env.AGM_STATE_DIR ?? defaultStateDir(), values };
  } catch (err) {
    console.error(`agm-bridge: ${err.message}`);
    process.exit(2);
  }
}

async function serve(argv) {
  let config;
  try {
    config = buildConfig(argv);
  } catch (err) {
    console.error(`agm-bridge: ${err.message}`);
    process.exit(2);
  }
  if (config.help) {
    console.log(HELP);
    return;
  }
  if (config.dangerouslySkipPermissions) {
    console.warn('WARNING: --dangerously-skip-permissions is on. Anyone with the token can run commands without approval.');
  }
  let bridge;
  try {
    bridge = createBridge(config);
  } catch (err) {
    console.error(`agm-bridge: ${err.message}`);
    process.exit(2);
  }
  let addr;
  try {
    addr = await bridge.start();
  } catch (err) {
    console.error(`agm-bridge: could not listen on ${config.host}:${config.port}: ${err.message}`);
    process.exit(1);
  }
  const scheme = config.tls ? 'https' : 'http';
  const displayHost = addr.address.includes(':') ? `[${addr.address}]` : addr.address;
  console.log(`agm-bridge ${BRIDGE_VERSION} listening on ${scheme}://${displayHost}:${addr.port}`);
  console.log(`Agent: ${config.agentCommand} ${config.agentArgs.join(' ')}`);
  console.log(`Workspaces: ${config.workspaces.join(', ')}`);
  console.log('Pair your iPhone with: agm-bridge pair --url <the https URL your phone can reach>');

  let stopping = false;
  const shutdown = async (sig) => {
    if (stopping) return;
    stopping = true;
    console.log(`\n${sig} received, shutting down`);
    await bridge.stop();
    process.exit(0);
  };
  process.on('SIGINT', () => shutdown('SIGINT'));
  process.on('SIGTERM', () => shutdown('SIGTERM'));
}

function pair(argv) {
  const { stateDir, values } = parseSubcommandArgs(argv, { url: { type: 'string' }, name: { type: 'string' } });
  if (!values.url) {
    console.error('agm-bridge pair: --url is required, e.g. --url https://my-mac.tailnet-name.ts.net');
    process.exit(2);
  }
  let link;
  let protocol;
  try {
    const token = process.env.AGM_TOKEN?.trim() || loadOrCreateToken(join(stateDir, 'token'));
    if (token.length < 32) throw new Error('AGM_TOKEN must be at least 32 characters');
    if (/\s/.test(token)) throw new Error('AGM_TOKEN must not contain spaces');
    protocol = new URL(values.url).protocol;
    link = pairingLink({ url: values.url, token, name: values.name });
  } catch (err) {
    console.error(`agm-bridge pair: ${err.message}`);
    process.exit(2);
  }
  if (protocol === 'http:') {
    console.warn('Note: iOS only allows plain http:// to local-network addresses. Use https for anything else.');
  }
  console.log('Open this link on your iPhone (AirDrop, Notes, or Messages to yourself), or paste it into the app:\n');
  console.log(link);
  console.log('\nThe link contains your bridge token. Treat it like a password.');
}

function token(argv) {
  const [sub, ...rest] = argv;
  if (sub !== 'show' && sub !== 'rotate') {
    console.error('usage: agm-bridge token show|rotate [--state-dir <dir>]');
    process.exit(2);
  }
  const { stateDir } = parseSubcommandArgs(rest, {});
  const path = join(stateDir, 'token');
  try {
    if (sub === 'show') {
      console.log(loadOrCreateToken(path));
    } else {
      writeToken(path, generateToken());
      console.log(`New token written to ${path}. Restart the bridge and pair your phone again.`);
    }
  } catch (err) {
    console.error(`agm-bridge token: ${err.message}`);
    process.exit(1);
  }
}

async function doctor(argv) {
  const { stateDir } = parseSubcommandArgs(argv, {});
  let failures = 0;
  const check = (ok, label, hint) => {
    console.log(`${ok ? '[ok]  ' : '[fail]'} ${label}${!ok && hint ? `\n       ${hint}` : ''}`);
    if (!ok) failures += 1;
  };
  const [major, minor] = process.versions.node.split('.').map(Number);
  check(major > 20 || (major === 20 && minor >= 10), `Node.js ${process.versions.node} (need 20.10 or newer)`, 'Install a current Node.js LTS.');
  const tokenPath = join(stateDir, 'token');
  if (existsSync(tokenPath)) {
    const mode = statSync(tokenPath).mode & 0o777;
    check((mode & 0o077) === 0, `Token file ${tokenPath} (mode ${mode.toString(8)})`, `Run: chmod 600 "${tokenPath}"`);
  } else {
    console.log(`[info] No token yet at ${tokenPath}; one is created on first "serve" or "pair".`);
  }
  const agy = resolveAgy(undefined);
  check(Boolean(agy), `agy CLI ${agy ?? 'not found'}`, 'Install the Antigravity CLI or pass --agy to serve.');
  if (agy) {
    const sup = new AgentSupervisor({
      command: agy,
      args: ['acp'],
      env: stripBridgeEnv(process.env),
      maxConsecutiveFailures: 1,
      initTimeoutMs: 45_000,
    });
    sup.start();
    try {
      const init = await sup.waitUntilReady(50_000);
      check(true, `ACP handshake: ${init?.agentInfo?.name ?? 'agent'} ${init?.agentInfo?.version ?? ''} (protocol ${init?.protocolVersion})`);
      const caps = init?.agentCapabilities ?? {};
      console.log(`       loadSession=${Boolean(caps.loadSession)} list=${Boolean(caps.sessionCapabilities?.list)} image=${Boolean(caps.promptCapabilities?.image)}`);
    } catch (err) {
      check(false, `ACP handshake failed: ${err.message}`, 'Run "agy" once in a terminal to sign in, then retry.');
    } finally {
      await sup.stop();
    }
  }
  process.exit(failures ? 1 : 0);
}

const [cmd, ...rest] = process.argv.slice(2);
switch (cmd) {
  case 'serve':
    await serve(rest);
    break;
  case 'pair':
    pair(rest);
    break;
  case 'token':
    token(rest);
    break;
  case 'doctor':
    await doctor(rest);
    break;
  case 'version':
  case '--version':
    console.log(BRIDGE_VERSION);
    break;
  case undefined:
  case 'help':
  case '--help':
  case '-h':
    console.log(HELP);
    break;
  default:
    console.error(`agm-bridge: unknown command "${cmd}"\n`);
    console.log(HELP);
    process.exit(2);
}
