// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

/**
 * Command-line and environment configuration for the bridge.
 */

import { accessSync, constants, existsSync, readFileSync, statSync } from 'node:fs';
import { isIPv4 } from 'node:net';
import { homedir, hostname } from 'node:os';
import { delimiter, isAbsolute, join, resolve } from 'node:path';
import { parseArgs } from 'node:util';
import { defaultStateDir, loadOrCreateToken } from './auth.js';

export const SERVE_OPTIONS = {
  host: { type: 'string' },
  port: { type: 'string' },
  workspace: { type: 'string', multiple: true, short: 'w' },
  name: { type: 'string' },
  agy: { type: 'string' },
  agent: { type: 'string' },
  'add-dir': { type: 'string', multiple: true },
  sandbox: { type: 'boolean' },
  'process-per-session': { type: 'boolean' },
  'dangerously-skip-permissions': { type: 'boolean' },
  'tls-cert': { type: 'string' },
  'tls-key': { type: 'string' },
  'allow-insecure-lan': { type: 'boolean' },
  'allow-client-stdio-mcp': { type: 'boolean' },
  'notify-webhook': { type: 'string' },
  'state-dir': { type: 'string' },
  'max-body-mb': { type: 'string' },
  verbose: { type: 'boolean', short: 'v' },
  help: { type: 'boolean', short: 'h' },
};

const LOOPBACK = new Set(['127.0.0.1', '::1', 'localhost']);

export function isLoopback(host) {
  return LOOPBACK.has(host) || (isIPv4(host) && host.startsWith('127.'));
}

function isExecutable(p) {
  try {
    accessSync(p, constants.X_OK);
    return statSync(p).isFile();
  } catch {
    return false;
  }
}

/** Finds an executable given as a path, or by name on $PATH. */
export function resolveExecutable(name, env = process.env) {
  if (!name) return null;
  if (name.includes('/')) {
    const p = isAbsolute(name) ? name : resolve(name);
    return isExecutable(p) ? p : null;
  }
  for (const dir of (env.PATH ?? '').split(delimiter)) {
    if (dir && isExecutable(join(dir, name))) return join(dir, name);
  }
  return null;
}

/** Serve options that only make sense for `agy acp`. */
const AGY_ONLY_OPTIONS = ['agy', 'agent', 'add-dir', 'sandbox', 'process-per-session', 'dangerously-skip-permissions'];

/** Finds the `agy` executable: explicit flag, $AGM_AGY, $PATH, then ~/.gemini/bin/agy. */
export function resolveAgy(explicit, env = process.env) {
  const candidates = [];
  if (explicit) candidates.push(explicit);
  if (env.AGM_AGY) candidates.push(env.AGM_AGY);
  for (const dir of (env.PATH ?? '').split(delimiter)) if (dir) candidates.push(join(dir, 'agy'));
  candidates.push(join(env.HOME || homedir(), '.gemini', 'bin', 'agy'));
  for (const c of candidates) if (isExecutable(c)) return c;
  return null;
}

/** Returns a copy of `env` with all `AGM_*` bridge variables removed. */
export function stripBridgeEnv(env = process.env) {
  return Object.fromEntries(Object.entries(env).filter(([k]) => !k.startsWith('AGM_')));
}

/**
 * Builds a validated config object from argv and env.
 * Throws Error with a user-readable message on invalid input.
 */
export function buildConfig(argv, env = process.env) {
  // Everything after "--" is the command of another ACP agent. Without it the
  // bridge runs "agy acp".
  const split = argv.indexOf('--');
  const ownArgs = split === -1 ? argv : argv.slice(0, split);
  const customAgent = split === -1 ? [] : argv.slice(split + 1);
  const { values } = parseArgs({ args: ownArgs, options: SERVE_OPTIONS, allowPositionals: false, strict: true });
  if (values.help) return { help: true };

  const host = values.host ?? env.AGM_HOST ?? '127.0.0.1';
  const rawPort = values.port ?? env.AGM_PORT ?? '8787';
  const port = Number(rawPort);
  if (!/^\d+$/.test(String(rawPort)) || port > 65535) throw new Error(`invalid port: ${rawPort}`);

  const tlsCert = values['tls-cert'] ?? env.AGM_TLS_CERT;
  const tlsKey = values['tls-key'] ?? env.AGM_TLS_KEY;
  if (Boolean(tlsCert) !== Boolean(tlsKey)) throw new Error('--tls-cert and --tls-key must be given together');
  const tls = tlsCert ? { cert: readFileSync(tlsCert), key: readFileSync(tlsKey) } : null;

  if (!isLoopback(host) && !tls && !values['allow-insecure-lan']) {
    throw new Error(
      `refusing to listen on ${host} without TLS. Use --tls-cert/--tls-key, put the bridge behind ` +
        '"tailscale serve" (recommended), or pass --allow-insecure-lan if you accept the risk.',
    );
  }

  const workspaces = (values.workspace?.length ? values.workspace : env.AGM_WORKSPACES?.split(delimiter) ?? [process.cwd()])
    .filter(Boolean)
    .map((w) => resolve(w));
  if (!workspaces.length) throw new Error('at least one workspace directory is required');
  for (const w of workspaces) {
    if (!existsSync(w) || !statSync(w).isDirectory()) throw new Error(`workspace is not a directory: ${w}`);
  }

  let agentCommand;
  let agentArgs;
  if (split !== -1) {
    if (!customAgent.length) throw new Error('expected an agent command after "--"');
    const agyOnly = AGY_ONLY_OPTIONS.find((k) => values[k] !== undefined);
    if (agyOnly) throw new Error(`--${agyOnly} only applies to agy; put the agent's own flags after "--"`);
    agentCommand = resolveExecutable(customAgent[0], env);
    if (!agentCommand) throw new Error(`could not find the agent command "${customAgent[0]}"`);
    agentArgs = customAgent.slice(1);
  } else {
    agentCommand = resolveAgy(values.agy, env);
    if (!agentCommand) throw new Error('could not find the "agy" CLI. Install Antigravity CLI or pass --agy /path/to/agy');
    agentArgs = ['acp'];
    for (const d of values['add-dir'] ?? []) agentArgs.push('--add-dir', isAbsolute(d) ? d : resolve(d));
    if (values.agent) agentArgs.push('--agent', values.agent);
    if (values.sandbox) agentArgs.push('--sandbox');
    if (values['process-per-session']) agentArgs.push('--process-per-session');
    if (values['dangerously-skip-permissions']) agentArgs.push('--dangerously-skip-permissions');
  }

  const stateDir = values['state-dir'] ?? env.AGM_STATE_DIR ?? defaultStateDir(env);
  const token = env.AGM_TOKEN?.trim() || loadOrCreateToken(join(stateDir, 'token'));
  if (token.length < 32) throw new Error('AGM_TOKEN must be at least 32 characters');
  if (/\s/.test(token)) throw new Error('AGM_TOKEN must not contain spaces');

  const maxBodyMb = Number(values['max-body-mb'] ?? 25);
  if (!(maxBodyMb > 0 && maxBodyMb <= 200)) throw new Error('--max-body-mb must be between 0 and 200');

  const notifyWebhook = values['notify-webhook'] ?? env.AGM_NOTIFY_WEBHOOK ?? null;
  if (notifyWebhook) {
    let parsedWebhook;
    try {
      parsedWebhook = new URL(notifyWebhook);
    } catch {
      parsedWebhook = null;
    }
    if (!parsedWebhook || (parsedWebhook.protocol !== 'http:' && parsedWebhook.protocol !== 'https:')) {
      throw new Error('--notify-webhook must be an http(s) URL');
    }
  }

  return {
    help: false,
    host,
    port,
    tls,
    name: values.name ?? env.AGM_NAME ?? hostname().split('.')[0],
    workspaces,
    agentCommand,
    agentArgs,
    // Bridge settings, including the token, are not passed to the agent.
    agentEnv: stripBridgeEnv(env),
    agentInitTimeoutMs: 60_000,
    stateDir,
    token,
    notifyWebhook,
    allowClientStdioMcp: Boolean(values['allow-client-stdio-mcp']),
    dangerouslySkipPermissions: Boolean(values['dangerously-skip-permissions']),
    maxBodyBytes: Math.floor(maxBodyMb * 1024 * 1024),
    replayEvents: 20_000,
    replayBytes: 64 * 1024 * 1024,
    verbose: Boolean(values.verbose),
  };
}

/** Builds the pairing link the iPhone app understands (see docs/PROTOCOL.md). */
export function pairingLink({ url, token, name }) {
  const u = new URL(url);
  if (u.protocol !== 'https:' && u.protocol !== 'http:') throw new Error('pairing URL must be http(s)');
  const q = new URLSearchParams({ u: u.toString().replace(/\/$/, ''), t: token });
  if (name) q.set('n', name);
  return `agm://pair?${q.toString()}`;
}
