// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import assert from 'node:assert/strict';
import { chmodSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, symlinkSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { AgentState, AgentSupervisor } from '../src/agent.js';
import { AuthThrottle, bearerFrom, loadOrCreateToken, tokensEqual, writeToken } from '../src/auth.js';
import { EventHub, sseFrame } from '../src/hub.js';
import { JsonRpcPeer, RpcError, RpcErrorCode } from '../src/jsonrpc.js';
import { RequestPolicy, isInside } from '../src/policy.js';
import { buildConfig, pairingLink, isLoopback } from '../src/config.js';

const tempDirs = [];
function mkTemp(prefix) {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}
after(() => {
  for (const dir of tempDirs) rmSync(dir, { recursive: true, force: true });
});

// ---- JSON-RPC peer ---------------------------------------------------------

test('peer: request resolves with the matching response', async () => {
  const sent = [];
  const peer = new JsonRpcPeer((l) => sent.push(JSON.parse(l)));
  const p = peer.request('session/list', { cwd: '/x' });
  assert.equal(sent[0].method, 'session/list');
  assert.equal(sent[0].jsonrpc, '2.0');
  peer.handleLine(JSON.stringify({ jsonrpc: '2.0', id: sent[0].id, result: { sessions: [] } }));
  assert.deepEqual(await p, { sessions: [] });
  assert.equal(peer.pendingCount, 0);
});

test('peer: error responses reject with RpcError carrying code and data', async () => {
  const sent = [];
  const peer = new JsonRpcPeer((l) => sent.push(JSON.parse(l)));
  const p = peer.request('x', {});
  peer.handleLine(JSON.stringify({ jsonrpc: '2.0', id: sent[0].id, error: { code: -32602, message: 'bad', data: { f: 1 } } }));
  await assert.rejects(p, (e) => e instanceof RpcError && e.code === -32602 && e.data.f === 1);
});

test('peer: distinguishes requests, notifications, and invalid lines', () => {
  const peer = new JsonRpcPeer(() => {});
  const seen = [];
  peer.on('request', (r) => seen.push(['req', r.id, r.method]));
  peer.on('notification', (n) => seen.push(['note', n.method]));
  peer.on('invalid', () => seen.push(['invalid']));
  peer.handleLine('{"jsonrpc":"2.0","id":"2","method":"session/request_permission","params":{}}');
  peer.handleLine('{"jsonrpc":"2.0","method":"session/update","params":{}}');
  peer.handleLine('not json');
  peer.handleLine('[1,2]');
  peer.handleLine('   ');
  assert.deepEqual(seen, [['req', '2', 'session/request_permission'], ['note', 'session/update'], ['invalid'], ['invalid']]);
});

test('peer: timeout and failAll reject pending requests', async () => {
  const peer = new JsonRpcPeer(() => {});
  await assert.rejects(peer.request('slow', {}, { timeoutMs: 20 }), (e) => e.code === RpcErrorCode.TIMEOUT);
  const p = peer.request('other', {});
  peer.failAll(new RpcError(RpcErrorCode.AGENT_RESTARTED, 'gone'));
  await assert.rejects(p, (e) => e.code === RpcErrorCode.AGENT_RESTARTED);
});

test('peer: a write failure rejects instead of throwing', async () => {
  const peer = new JsonRpcPeer(() => {
    throw new Error('EPIPE');
  });
  await assert.rejects(peer.request('x', {}), (e) => e.code === RpcErrorCode.AGENT_UNAVAILABLE);
  assert.equal(peer.pendingCount, 0);
});

// ---- Event hub -------------------------------------------------------------

test('hub: replays only events after Last-Event-ID', () => {
  const hub = new EventHub({ epoch: 'e1' });
  hub.publish('a', 1);
  hub.publish('b', 2);
  hub.publish('c', 3);
  const { events, gap } = hub.replaySince('e1:1');
  assert.equal(gap, null);
  assert.deepEqual(events.map((e) => JSON.parse(e.payload).kind), ['b', 'c']);
  assert.deepEqual(hub.replaySince('e1:3').events, []);
});

test('hub: reports gaps for restarts, overflow, and bad ids', () => {
  const hub = new EventHub({ epoch: 'e2', maxEvents: 2 });
  for (let i = 0; i < 5; i++) hub.publish('x', i);
  assert.equal(hub.replaySince('old:1').gap.reason, 'bridge_restarted');
  const overflow = hub.replaySince('e2:1');
  assert.equal(overflow.gap.reason, 'buffer_overflow');
  assert.equal(overflow.events.length, 2);
  assert.equal(hub.replaySince('garbage').gap.reason, 'invalid_last_event_id');
  assert.equal(hub.replaySince('e2:99').gap.reason, 'invalid_last_event_id');
  assert.equal(hub.replaySince('e2:3').gap, null);
});

test('hub: byte cap evicts old events but keeps the newest', () => {
  const hub = new EventHub({ epoch: 'e3', maxBytes: 200 });
  for (let i = 0; i < 10; i++) hub.publish('x', 'y'.repeat(50));
  assert.ok(hub.oldestSeq > 1);
  assert.equal(hub.lastSeq, 10);
});

test('hub: the byte cap counts UTF-8 bytes, not UTF-16 units', () => {
  // A cap between the UTF-16 and UTF-8 sizes of two events: only byte
  // counting evicts. (Counting UTF-16 units would keep both.)
  const payload = JSON.stringify({ kind: 'x', ts: new Date(0).toISOString(), data: '\u20ac'.repeat(60) });
  const units = payload.length * 2;
  const bytes = Buffer.byteLength(payload) * 2;
  assert.ok(units < bytes);
  const hub = new EventHub({ epoch: 'e4', maxBytes: Math.floor((units + bytes) / 2), now: () => 0 });
  hub.publish('x', '\u20ac'.repeat(60));
  hub.publish('x', '\u20ac'.repeat(60));
  assert.equal(hub.oldestSeq, 2, 'the first event is evicted once the bytes pass the cap');
});

test('hub: subscribers receive events until they unsubscribe', () => {
  const hub = new EventHub();
  const got = [];
  const off = hub.subscribe((e) => got.push(e.seq));
  hub.publish('a', null);
  off();
  hub.publish('b', null);
  assert.deepEqual(got, [1]);
});

test('sseFrame: formats retry, id, event, and multi-line data', () => {
  assert.equal(sseFrame({ id: 'e:1', data: '{"a":1}' }), 'id: e:1\ndata: {"a":1}\n\n');
  assert.equal(sseFrame({ retry: 3000, event: 'hello', data: 'a\nb' }), 'retry: 3000\nevent: hello\ndata: a\ndata: b\n\n');
});

// ---- Policy ----------------------------------------------------------------

test('policy: rejects methods that are not on the allowlist', () => {
  const policy = new RequestPolicy({ workspaceRoots: [tmpdir()] });
  assert.throws(() => policy.describe('fs/write_text_file'), (e) => e.code === RpcErrorCode.METHOD_NOT_FOUND);
  assert.throws(() => policy.describe('terminal/create'), (e) => e.code === RpcErrorCode.METHOD_NOT_FOUND);
  for (const name of ['constructor', '__proto__', 'toString', 'hasOwnProperty', 'valueOf']) {
    assert.throws(() => policy.describe(name), (e) => e.code === RpcErrorCode.METHOD_NOT_FOUND, name);
  }
  assert.equal(policy.describe('session/prompt').timeoutMs, 0);
  assert.equal(policy.describe('session/cancel').kind, 'notification');
});

test('policy: session/new must stay inside a workspace, including through symlinks', () => {
  const root = realpathSync(mkTemp('agm-root-'));
  const outside = realpathSync(mkTemp('agm-out-'));
  mkdirSync(join(root, 'sub'));
  symlinkSync(outside, join(root, 'escape'));
  const policy = new RequestPolicy({ workspaceRoots: [root] });
  assert.deepEqual(policy.validate('session/new', { cwd: join(root, 'sub') }).mcpServers, []);
  assert.throws(() => policy.validate('session/new', { cwd: outside }), (e) => e.code === RpcErrorCode.INVALID_PARAMS);
  assert.throws(() => policy.validate('session/new', { cwd: join(root, 'escape') }), /outside/);
  assert.throws(() => policy.validate('session/new', { cwd: join(root, '..') }), /outside/);
  assert.throws(() => policy.validate('session/new', { cwd: 'relative' }), /absolute/);
  assert.throws(() => policy.validate('session/new', {}), /absolute/);
  assert.throws(() => policy.validate('session/new', { cwd: root, additionalDirectories: [outside] }), /additionalDirectories\[0\]/);
  assert.throws(() => policy.validate('session/prompt', 'nope'), /object/);
  // "." and ".." are resolved by the agent after symlinks, so they are refused.
  // Built by hand: path.join would collapse the "..".
  assert.throws(() => policy.validate('session/new', { cwd: `${root}/escape/..` }), /"\." or "\.\." segments/);
  assert.throws(() => policy.validate('session/new', { cwd: join(root, 'sub') + '/./x' }), /segments/);
  assert.equal(policy.allowsPath(`${root}/escape/..`), false);
  // A folder whose name starts with ".." is an ordinary folder.
  mkdirSync(join(root, '..dots'));
  assert.ok(policy.validate('session/new', { cwd: join(root, '..dots') }));
  // The agent gets the resolved path, not the one the phone sent.
  symlinkSync(join(root, 'sub'), join(root, 'alias'));
  assert.equal(policy.validate('session/new', { cwd: join(root, 'alias') }).cwd, join(root, 'sub'));
  assert.deepEqual(policy.validate('session/new', { cwd: root, additionalDirectories: [join(root, 'alias')] }).additionalDirectories, [join(root, 'sub')]);
  assert.throws(() => policy.validate('session/fork', { sessionId: 's' }), /cwd must be an absolute path/);
  // A symlink in the middle of a path that does not exist yet must not escape.
  assert.throws(() => policy.validate('session/new', { cwd: join(root, 'escape', 'not-created-yet') }), /outside/);
  assert.ok(policy.validate('session/new', { cwd: join(root, 'sub', 'not-created-yet') }));
  assert.ok(isInside(root, root));
  // Dangling symlinks, symlink loops, unreadable targets, and NUL bytes fail closed.
  symlinkSync(join(outside, 'does-not-exist-yet'), join(root, 'dangling'));
  assert.equal(policy.allowsPath(join(root, 'dangling')), false);
  assert.equal(policy.allowsPath(join(root, 'dangling', 'sub')), false);
  assert.throws(() => policy.validate('session/new', { cwd: join(root, 'dangling') }), (e) => e.code === RpcErrorCode.INVALID_PARAMS);
  symlinkSync(join(root, 'loop-b'), join(root, 'loop-a'));
  symlinkSync(join(root, 'loop-a'), join(root, 'loop-b'));
  assert.equal(policy.allowsPath(join(root, 'loop-a')), false);
  assert.throws(() => policy.validate('session/new', { cwd: join(root, 'loop-a') }), (e) => e.code === RpcErrorCode.INVALID_PARAMS);
  assert.equal(policy.allowsPath(`${root}/sub\0x`), false);
  assert.equal(policy.allowsPath(`${root}/escape\0x`), false);
  assert.throws(() => policy.validate('session/new', { cwd: `${root}/escape\0x` }), /null bytes/);
  assert.equal(isInside(root, `${root}/escape\0x`), false);
  if (typeof process.getuid !== 'function' || process.getuid() !== 0) {
    const locked = join(root, 'locked');
    mkdirSync(locked, { mode: 0o000 });
    try {
      assert.equal(policy.allowsPath(join(locked, 'child')), false);
      assert.throws(() => policy.validate('session/new', { cwd: join(locked, 'child') }), (e) => e.code === RpcErrorCode.INVALID_PARAMS);
    } finally {
      chmodSync(locked, 0o700);
    }
  }
});

test('policy: stdio MCP servers from the phone are refused unless allowed', () => {
  const root = mkTemp('agm-mcp-');
  const strict = new RequestPolicy({ workspaceRoots: [root] });
  const stdio = { name: 'x', command: '/bin/sh', args: [], env: [] };
  assert.throws(() => strict.validate('session/new', { cwd: root, mcpServers: [stdio] }), /stdio MCP/);
  assert.ok(strict.validate('session/new', { cwd: root, mcpServers: [{ type: 'http', name: 'h', url: 'https://x', headers: [] }] }));
  assert.throws(() => strict.validate('session/new', { cwd: root, mcpServers: [{ type: 'http', name: 'h', url: 'file:///etc/passwd' }] }), /http\(s\) URL/);
  assert.throws(() => strict.validate('session/new', { cwd: root, mcpServers: [{ type: 'http', name: 'h', url: 'https://x', command: '/bin/sh' }] }), /command or args/);
  assert.throws(() => strict.validate('session/new', { cwd: root, mcpServers: [{ type: 'sse', name: 'h', url: 'https://x', args: [] }] }), /command or args/);
  assert.throws(() => strict.validate('session/new', { cwd: root, mcp_servers: [stdio] }), /mcpServers/);
  assert.throws(() => strict.validate('session/new', { cwd: root, additional_directories: [root] }), /additionalDirectories/);
  const open = new RequestPolicy({ workspaceRoots: [root], allowStdioMcp: true });
  assert.ok(open.validate('session/new', { cwd: root, mcpServers: [stdio] }));
});

// ---- Auth ------------------------------------------------------------------

test('auth: bearer parsing and constant-time comparison', () => {
  assert.equal(bearerFrom('Bearer abc'), 'abc');
  assert.equal(bearerFrom('bearer   abc  '), 'abc');
  assert.equal(bearerFrom('Basic abc'), null);
  assert.equal(bearerFrom(undefined), null);
  assert.ok(tokensEqual('same-token', 'same-token'));
  assert.ok(!tokensEqual('same-token', 'other-token'));
  assert.ok(!tokensEqual('', ''));
  assert.ok(!tokensEqual(null, 'x'));
});

test('auth: throttle locks an address after repeated failures', () => {
  let now = 0;
  const t = new AuthThrottle({ maxFailures: 3, windowMs: 1000, lockoutMs: 5000, now: () => now });
  t.recordFailure('a');
  t.recordFailure('a');
  assert.equal(t.lockedFor('a'), 0);
  t.recordFailure('a');
  assert.equal(t.lockedFor('a'), 5000);
  assert.equal(t.lockedFor('b'), 0);
  now = 6000;
  assert.equal(t.lockedFor('a'), 0);
});

test('auth: token file is created 0600, rejects symlinks, and writes atomically', () => {
  const dir = mkTemp('agm-tok-');
  const path = join(dir, 'nested', 'token');
  const token = loadOrCreateToken(path);
  assert.ok(token.length >= 43);
  assert.equal(statSync(path).mode & 0o777, 0o600);
  assert.equal(loadOrCreateToken(path), token);
  chmodSync(path, 0o644);
  assert.throws(() => loadOrCreateToken(path), /chmod 600/);
  // writeToken replaces the path atomically without following a symlink target.
  const victim = join(dir, 'victim');
  writeFileSync(victim, 'keep-me', { mode: 0o644 });
  const link = join(dir, 'tok-link');
  symlinkSync(victim, link);
  assert.throws(() => loadOrCreateToken(link), /regular file/);
  const rotated = 'r'.repeat(43);
  writeToken(link, rotated);
  assert.equal(readFileSync(victim, 'utf8'), 'keep-me');
  assert.equal(statSync(victim).mode & 0o777, 0o644);
  assert.equal(lstatSync(link).isSymbolicLink(), false);
  assert.equal(statSync(link).mode & 0o777, 0o600);
  assert.equal(readFileSync(link, 'utf8').trim(), rotated);
  const short = join(dir, 'short');
  writeFileSync(short, 'abc', { mode: 0o600 });
  assert.throws(() => loadOrCreateToken(short), /too short/);
});

// ---- AgentSupervisor -------------------------------------------------------

test('agent: start during backoff cancels the timer (no double spawn) and stop rejects waitUntilReady', async () => {
  const dir = mkTemp('agm-agent-');
  const script = join(dir, 'once-exit.mjs');
  const logFile = join(dir, 'pids.log');
  writeFileSync(
    script,
    `import { appendFileSync, readFileSync } from 'node:fs';
appendFileSync(${JSON.stringify(logFile)}, process.pid + '\\n');
const count = readFileSync(${JSON.stringify(logFile)}, 'utf8').trim().split('\\n').length;
if (count === 1) process.exit(1);
// Second spawn stays alive without replying to initialize so waitUntilReady stays pending.
setInterval(() => {}, 10_000);\n`,
  );
  const sup = new AgentSupervisor({ command: process.execPath, args: [script], maxConsecutiveFailures: 5 });
  const sawBackoff = new Promise((resolve) => sup.on('state', (s) => s === AgentState.BACKOFF && resolve()));
  sup.start();
  await sawBackoff;
  // Calling start() during BACKOFF cancels the pending 500 ms timer and starts immediately.
  const waiter = sup.waitUntilReady(10_000);
  sup.start();
  const deadline = Date.now() + 5_000;
  while (Date.now() < deadline && readFileSync(logFile, 'utf8').trim().split('\n').length < 2) {
    await new Promise((r) => setTimeout(r, 20));
  }
  // Wait past the old 500 ms backoff window to ensure no duplicate child spawns.
  await new Promise((r) => setTimeout(r, 700));
  const pids = readFileSync(logFile, 'utf8').trim().split('\n').filter(Boolean);
  assert.equal(pids.length, 2, `expected exactly 2 spawns, got ${pids.length}`);
  await sup.stop();
  await assert.rejects(waiter, (e) => e.code === RpcErrorCode.AGENT_UNAVAILABLE);
});

test('agent: repeated crashes right after initialize reach FAILED instead of hot-looping', async () => {
  const dir = mkTemp('agm-crash-');
  const script = join(dir, 'init-then-exit.js');
  writeFileSync(
    script,
    `process.stdin.on('data', () => { process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: 1, result: { protocolVersion: 1 } }) + '\\n'); setTimeout(() => process.exit(1), 10); });\n`,
  );
  const sup = new AgentSupervisor({
    command: process.execPath,
    args: [script],
    maxConsecutiveFailures: 2,
    stableUptimeMs: 5_000,
    maxBackoffMs: 20,
  });
  const failed = new Promise((resolve) => sup.on('state', (s) => s === AgentState.FAILED && resolve()));
  // AgentSupervisor unrefs its backoff timer; keep Node 20's event loop alive until FAILED.
  const keepAlive = setInterval(() => {}, 100);
  sup.start();
  try {
    await failed;
  } finally {
    clearInterval(keepAlive);
  }
  assert.equal(sup.state, AgentState.FAILED);
  await sup.stop();
});

// ---- Config ----------------------------------------------------------------

test('config: refuses a LAN address without TLS and builds agent args', () => {
  const ws = mkTemp('agm-cfg-');
  const env = { PATH: '', AGM_AGY: process.execPath, AGM_TOKEN: 'x'.repeat(40), HOME: ws };
  assert.throws(() => buildConfig(['--host', '0.0.0.0', '-w', ws], env), /refusing to listen/);
  const c = buildConfig(['--host', '0.0.0.0', '--allow-insecure-lan', '-w', ws, '--sandbox', '--add-dir', ws, '--port', '0'], env);
  assert.deepEqual(c.agentArgs, ['acp', '--add-dir', ws, '--sandbox']);
  assert.equal(c.agentEnv.AGM_TOKEN, undefined, 'token must not be passed to the agent');
  assert.equal(c.port, 0);
  assert.throws(() => buildConfig(['--port', '99999', '-w', ws], env), /invalid port: 99999/);
  assert.throws(() => buildConfig(['-w', ws], { ...env, AGM_PORT: 'abc' }), /invalid port: abc/);
  assert.throws(() => buildConfig(['-w', ws], { ...env, AGM_TOKEN: 'a b'.repeat(20) }), /must not contain spaces/);
  assert.throws(() => buildConfig([], { ...env, AGM_WORKSPACES: '' }), /at least one workspace/);
  assert.throws(() => buildConfig([], { ...env, AGM_WORKSPACES: ':::' }), /at least one workspace/);
  assert.throws(() => buildConfig(['-w', ws, '--notify-webhook', 'file:///etc/passwd'], env), /http\(s\) URL/);
  const withVars = buildConfig(['-w', ws], { ...env, AGM_NOTIFY_WEBHOOK: 'https://x', AGM_STATE_DIR: ws, OTHER: '1' });
  assert.deepEqual(Object.keys(withVars.agentEnv).filter((k) => k.startsWith('AGM_')), [], 'no AGM_* variables reach the agent');
  assert.equal(withVars.agentEnv.OTHER, '1');
  assert.throws(() => buildConfig(['-w', join(ws, 'missing')], env), /not a directory/);
  assert.throws(() => buildConfig(['--tls-cert', 'a', '-w', ws], env), /together/);
  assert.throws(() => buildConfig(['-w', ws], { ...env, AGM_AGY: '/nonexistent/agy' , HOME: '/nonexistent'}), /could not find/);
  assert.ok(isLoopback('127.0.0.5') && isLoopback('::1') && !isLoopback('192.168.1.2'));
  assert.ok(!isLoopback('127.evil.example'), 'a host name starting with 127. is not loopback');
});

test('config: "-- <command>" runs another ACP agent and rejects agy-only flags', () => {
  const ws = mkTemp('agm-cfg2-');
  const env = { PATH: '', AGM_TOKEN: 'x'.repeat(40), HOME: '/nonexistent' };
  const c = buildConfig(['-w', ws, '--', process.execPath, '/opt/agent.js', '--acp'], env);
  assert.equal(c.agentCommand, process.execPath);
  assert.deepEqual(c.agentArgs, ['/opt/agent.js', '--acp']);
  assert.throws(() => buildConfig(['-w', ws, '--sandbox', '--', process.execPath], env), /--sandbox only applies to agy/);
  assert.throws(() => buildConfig(['-w', ws, '--add-dir', ws, '--', process.execPath], env), /--add-dir only applies to agy/);
  assert.throws(() => buildConfig(['-w', ws, '--', 'no-such-agent-xyz'], env), /could not find the agent command/);
  assert.throws(() => buildConfig(['-w', ws, '--'], env), /expected an agent command/);
});

test('config: pairing link encodes url, token, and name', () => {
  const link = pairingLink({ url: 'https://mac.example.ts.net/', token: 'tok_en', name: 'My Mac' });
  assert.equal(link, 'agm://pair?u=https%3A%2F%2Fmac.example.ts.net&t=tok_en&n=My+Mac');
  assert.throws(() => pairingLink({ url: 'ftp://x', token: 't' }), /http/);
});
