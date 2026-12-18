// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0
//
// End-to-end tests: real HTTP server, real child process (the fake agent in
// test/fixtures replays shapes captured from Antigravity ACP Server 1.5.30).

import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, writeFileSync } from 'node:fs';
import { request as httpsRequest } from 'node:https';
import { connect, createServer as createNetServer } from 'node:net';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, before, describe, test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { createBridge } from '../src/server.js';

const FAKE_AGENT = fileURLToPath(new URL('./fixtures/fake-agent.js', import.meta.url));
const TOKEN = 'test-token-' + 'x'.repeat(40);
const silent = { info() {}, warn() {}, error() {} };

const tempDirs = [];
function mkTemp(prefix) {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}
after(() => {
  for (const dir of tempDirs) rmSync(dir, { recursive: true, force: true });
});

function makeConfig(overrides = {}) {
  const workspace = realpathSync(mkTemp('agm-ws-'));
  const stateDir = mkTemp('agm-state-');
  return {
    host: '127.0.0.1',
    port: 0,
    tls: null,
    name: 'test-bridge',
    workspaces: [workspace],
    agentCommand: process.execPath,
    agentArgs: [FAKE_AGENT],
    agentEnv: { ...process.env, ...(overrides.agentEnvExtra ?? {}) },
    agentInitTimeoutMs: 10_000,
    stateDir,
    token: TOKEN,
    notifyWebhook: null,
    allowClientStdioMcp: false,
    maxBodyBytes: 1024 * 1024,
    replayEvents: 1000,
    replayBytes: 8 * 1024 * 1024,
    verbose: false,
    ...overrides,
  };
}

async function startBridge(overrides, deps = {}) {
  const config = makeConfig(overrides);
  const bridge = createBridge(config, { logger: silent, ...deps });
  const addr = await bridge.start();
  const base = `http://127.0.0.1:${addr.port}`;
  const call = async (path, { method = 'GET', body, token = TOKEN, headers = {} } = {}) => {
    const res = await fetch(base + path, {
      method,
      headers: {
        ...(token ? { authorization: `Bearer ${token}` } : {}),
        ...(body !== undefined ? { 'content-type': 'application/json' } : {}),
        'x-agm-client': 'test-phone',
        ...headers,
      },
      body: body !== undefined ? JSON.stringify(body) : undefined,
    });
    const text = await res.text();
    return { status: res.status, body: text ? JSON.parse(text) : null };
  };
  const rpc = (method, params, requestId) => call('/v1/rpc', { method: 'POST', body: { method, params, requestId } });
  return { bridge, config, base, call, rpc };
}

/** Minimal SSE reader that collects parsed frames. */
function openEvents(base, { lastEventId } = {}) {
  const ctl = new AbortController();
  const frames = [];
  const waiters = [];
  const ready = fetch(base + '/v1/events', {
    headers: { authorization: `Bearer ${TOKEN}`, ...(lastEventId ? { 'last-event-id': lastEventId } : {}) },
    signal: ctl.signal,
  }).then(async (res) => {
    assert.equal(res.status, 200);
    assert.match(res.headers.get('content-type'), /text\/event-stream/);
    const decoder = new TextDecoder();
    let buf = '';
    (async () => {
      try {
        for await (const chunk of res.body) {
          buf += decoder.decode(chunk, { stream: true });
          let idx;
          while ((idx = buf.indexOf('\n\n')) !== -1) {
            const raw = buf.slice(0, idx);
            buf = buf.slice(idx + 2);
            const frame = { id: null, event: 'message', data: '' };
            for (const line of raw.split('\n')) {
              if (line.startsWith(':')) continue;
              const [k, ...rest] = line.split(':');
              const v = rest.join(':').replace(/^ /, '');
              if (k === 'id') frame.id = v;
              else if (k === 'event') frame.event = v;
              else if (k === 'data') frame.data += (frame.data ? '\n' : '') + v;
            }
            if (!frame.data) continue;
            frame.json = JSON.parse(frame.data);
            frames.push(frame);
            for (const w of [...waiters]) if (w.pred(frame)) {
              waiters.splice(waiters.indexOf(w), 1);
              w.resolve(frame);
            }
          }
        }
      } catch {
        /* aborted */
      }
    })();
  });
  const waitFor = (pred, timeoutMs = 8000) => {
    const hit = frames.find(pred);
    if (hit) return Promise.resolve(hit);
    return new Promise((resolve, reject) => {
      const t = setTimeout(() => reject(new Error('timed out waiting for SSE frame')), timeoutMs);
      waiters.push({ pred, resolve: (f) => { clearTimeout(t); resolve(f); } });
    });
  };
  return { ready, frames, waitFor, close: () => ctl.abort() };
}

const kind = (k) => (f) => f.json?.kind === k;

describe('bridge end to end', () => {
  let ctx;
  before(async () => {
    ctx = await startBridge();
    await ctx.bridge.agent.waitUntilReady();
  });
  after(async () => {
    await ctx.bridge.stop();
  });

  test('health is public and minimal', async () => {
    const r = await ctx.call('/v1/health', { token: null });
    assert.equal(r.status, 200);
    assert.deepEqual(Object.keys(r.body).sort(), ['ok', 'protocolVersion']);
  });

  test('every other route requires the bearer token', async () => {
    for (const path of ['/v1/info', '/v1/events']) {
      assert.equal((await ctx.call(path, { token: null })).status, 401);
      assert.equal((await ctx.call(path, { token: 'wrong' })).status, 401);
    }
    assert.equal((await ctx.call('/v1/rpc', { method: 'POST', body: {}, token: 'wrong' })).status, 401);
    assert.equal((await ctx.call('/nope')).status, 404);
  });

  test('info reports agent, workspaces, and capabilities from the real handshake shape', async () => {
    await ctx.bridge.agent.waitUntilReady();
    const r = await ctx.call('/v1/info');
    assert.equal(r.status, 200);
    assert.equal(r.body.bridge.name, 'test-bridge');
    assert.equal(r.body.agent.state, 'ready');
    assert.equal(r.body.agent.initialize.agentInfo.name, 'Antigravity ACP Server');
    assert.equal(r.body.agent.initialize.agentCapabilities.loadSession, true);
    assert.equal(r.body.workspaces[0].path, ctx.config.workspaces[0]);
  });

  test('initialize is answered from the cached handshake', async () => {
    const r = await ctx.rpc('initialize', {});
    assert.equal(r.status, 200);
    assert.equal(r.body.result.protocolVersion, 1);
  });

  test('rejects malformed bodies and disallowed methods', async () => {
    const bad = await fetch(ctx.base + '/v1/rpc', {
      method: 'POST',
      headers: { authorization: `Bearer ${TOKEN}`, 'content-type': 'application/json' },
      body: '{not json',
    });
    assert.equal(bad.status, 400);
    const wrongType = await fetch(ctx.base + '/v1/rpc', {
      method: 'POST',
      headers: { authorization: `Bearer ${TOKEN}`, 'content-type': 'text/plain' },
      body: '{}',
    });
    assert.equal(wrongType.status, 415);
    assert.equal((await ctx.rpc('fs/write_text_file', { path: '/tmp/x', content: 'x' })).status, 400);
    const outside = await ctx.rpc('session/new', { cwd: '/' });
    assert.equal(outside.status, 400);
    assert.match(outside.body.error.message, /outside/);
  });

  test('rejects bodies over the size limit', async () => {
    const big = 'x'.repeat(2 * 1024 * 1024);
    const r = await fetch(ctx.base + '/v1/rpc', {
      method: 'POST',
      headers: { authorization: `Bearer ${TOKEN}`, 'content-type': 'application/json' },
      body: JSON.stringify({ method: 'session/list', params: { pad: big } }),
    });
    assert.equal(r.status, 413);
  });

  test('full turn: new session, prompt, permission over SSE, answer, result', async () => {
    const sse = openEvents(ctx.base);
    await sse.ready;
    const hello = await sse.waitFor((f) => f.event === 'hello');
    assert.equal(hello.json.agent.state, 'ready');

    const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
    assert.equal(created.status, 200);
    const sessionId = created.body.result.sessionId;
    assert.ok(created.body.result.modes.availableModes.some((m) => m.id === 'plan'));
    await sse.waitFor((f) => f.json.kind === 'notification' && f.json.data.params.update.sessionUpdate === 'available_commands_update');

    const promptDone = ctx.rpc('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'hello phone' }] }, 'req-1');
    const echoed = await sse.waitFor(kind('client_prompt'));
    assert.equal(echoed.json.data.requestId, 'req-1');
    assert.equal(echoed.json.data.client, 'test-phone');

    const ask = await sse.waitFor(kind('agent_request'));
    assert.equal(ask.json.data.method, 'session/request_permission');
    assert.equal(typeof ask.json.data.id, 'string');
    const info = await ctx.call('/v1/info');
    assert.equal(info.body.pendingAgentRequests.length, 1);

    const invalid = await ctx.call('/v1/respond', {
      method: 'POST',
      body: { id: ask.json.data.id, result: { outcome: { outcome: 'selected', optionId: 'yolo' } } },
    });
    assert.equal(invalid.status, 400);

    const ok = await ctx.call('/v1/respond', {
      method: 'POST',
      body: { id: ask.json.data.id, result: { outcome: { outcome: 'selected', optionId: 'allow' } } },
    });
    assert.equal(ok.status, 200);
    const again = await ctx.call('/v1/respond', {
      method: 'POST',
      body: { id: ask.json.data.id, result: { outcome: { outcome: 'selected', optionId: 'allow' } } },
    });
    assert.equal(again.status, 409);
    await sse.waitFor(kind('agent_request_resolved'));

    const done = await promptDone;
    assert.equal(done.status, 200);
    assert.equal(done.body.result.stopReason, 'end_turn');
    const msg = await sse.waitFor(
      (f) => f.json.kind === 'notification' && f.json.data.params.update.sessionUpdate === 'agent_message_chunk',
    );
    assert.equal(msg.json.data.params.update.content.text, 'permission:allow');
    const result = await sse.waitFor((f) => f.json.kind === 'rpc_result' && f.json.data.requestId === 'req-1');
    assert.equal(result.json.data.result.stopReason, 'end_turn');

    const list = await ctx.rpc('session/list', {});
    assert.ok(list.body.result.sessions.some((s) => s.sessionId === sessionId));
    assert.ok(!list.body.result.sessions.some((s) => s.sessionId === 'outside-1'), 'sessions outside workspaces are hidden');
    sse.close();
  });

  test('cancel ends the turn and answers its pending permission prompts with "cancelled"', { timeout: 15_000 }, async () => {
    const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
    const sessionId = created.body.result.sessionId;
    const sse = openEvents(ctx.base);
    await sse.ready;
    const p = ctx.rpc('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'x' }] });
    const ask = await sse.waitFor((f) => f.json.kind === 'agent_request' && f.json.data.params.sessionId === sessionId);
    const c = await ctx.rpc('session/cancel', { sessionId });
    assert.equal(c.status, 202);
    assert.equal((await p).body.result.stopReason, 'cancelled');
    const resolved = await sse.waitFor((f) => f.json.kind === 'agent_request_resolved' && f.json.data.id === ask.json.data.id);
    assert.equal(resolved.json.data.result.outcome.outcome, 'cancelled');
    // The agent itself reports the answer it received (it waits for it, like a real agent).
    const reported = await sse.waitFor(
      (f) => f.json.kind === 'notification' && f.json.data.params.sessionId === sessionId && f.json.data.params.update.content?.text?.startsWith('cancelled-with:'),
    );
    assert.equal(reported.json.data.params.update.content.text, 'cancelled-with:cancelled');
    const info = await ctx.call('/v1/info');
    assert.ok(!info.body.pendingAgentRequests.some((r) => r.id === ask.json.data.id));
    const late = await ctx.call('/v1/respond', { method: 'POST', body: { id: ask.json.data.id, result: { outcome: { outcome: 'selected', optionId: 'allow' } } } });
    assert.equal(late.status, 409);
    sse.close();
  });

  test('a malformed request target gets 400 and the bridge keeps running', async () => {
    const port = new URL(ctx.base).port;
    for (const target of ['http://a:99999/', '//[/', 'http://a:b/']) {
      const reply = await new Promise((resolve, reject) => {
        const sock = connect(Number(port), '127.0.0.1', () => sock.write(`GET ${target} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n`));
        let buf = '';
        sock.on('data', (d) => (buf += d));
        sock.on('end', () => resolve(buf));
        sock.on('error', reject);
      });
      assert.match(reply, /^HTTP\/1\.1 400/, target);
    }
    assert.equal((await ctx.call('/v1/health', { token: null })).status, 200);
  });

  test('an error returned by the agent is a 200 with the error', async () => {
    const r = await ctx.rpc('session/resume', { sessionId: 'x', cwd: ctx.config.workspaces[0] });
    assert.equal(r.status, 200);
    assert.equal(r.body.error.code, -32601);
  });

  test('the agent receives the resolved working folder', async () => {
    const ws = ctx.config.workspaces[0];
    mkdirSync(join(ws, 'real'), { recursive: true });
    symlinkSync(join(ws, 'real'), join(ws, 'link'));
    const created = await ctx.rpc('session/new', { cwd: join(ws, 'link') });
    const list = await ctx.rpc('session/list', {});
    const mine = list.body.result.sessions.find((s) => s.sessionId === created.body.result.sessionId);
    assert.equal(mine.cwd, join(ws, 'real'));
    const escape = await ctx.rpc('session/new', { cwd: `${ws}/link/..` }); // not path.join: it would collapse "..
    assert.equal(escape.status, 400);
  });

  test('client_prompt leaves out image data', async () => {
    const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
    const sessionId = created.body.result.sessionId;
    const sse = openEvents(ctx.base);
    await sse.ready;
    const p = ctx.rpc('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'look' }, { type: 'image', data: 'AAAA', mimeType: 'image/png' }] }, 'img-1');
    const echoed = await sse.waitFor((f) => f.json.kind === 'client_prompt' && f.json.data.requestId === 'img-1');
    assert.deepEqual(echoed.json.data.prompt[1], { type: 'image', data: '', mimeType: 'image/png' });
    await sse.waitFor((f) => f.json.kind === 'agent_request' && f.json.data.params.sessionId === sessionId);
    await ctx.rpc('session/cancel', { sessionId });
    await p;
    sse.close();
  });

  test('reconnecting with Last-Event-ID replays missed events; a stale epoch reports a gap', async () => {
    const first = openEvents(ctx.base);
    await first.ready;
    await ctx.rpc('session/set_mode', { sessionId: 'fake-session-1', modeId: 'plan' });
    const modeEvt = await first.waitFor(
      (f) => f.json.kind === 'notification' && f.json.data.params.update.sessionUpdate === 'current_mode_update',
    );
    first.close();
    const before = modeEvt.id.split(':');
    const prevId = `${before[0]}:${Number(before[1]) - 1}`;
    const second = openEvents(ctx.base, { lastEventId: prevId });
    await second.ready;
    const replayed = await second.waitFor((f) => f.id === modeEvt.id);
    assert.equal(replayed.json.data.params.update.currentModeId, 'plan');
    second.close();

    const stale = openEvents(ctx.base, { lastEventId: 'oldepoch:5' });
    await stale.ready;
    const gap = await stale.waitFor((f) => f.event === 'replay_gap');
    assert.equal(gap.json.reason, 'bridge_restarted');
    stale.close();
  });

  test('history replayed by session/load is tagged with the load request id', async () => {
    const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
    const sessionId = created.body.result.sessionId;
    const sse = openEvents(ctx.base);
    await sse.ready;
    const r = await ctx.rpc('session/load', { sessionId, cwd: ctx.config.workspaces[0] }, 'load-1');
    assert.equal(r.status, 200);
    const replay = await sse.waitFor(
      (f) => f.json.kind === 'notification' && f.json.data.params.update.sessionUpdate === 'user_message_chunk',
    );
    assert.equal(replay.json.data.replayFor, 'load-1');
    await ctx.rpc('session/set_mode', { sessionId, modeId: 'auto' });
    const live = await sse.waitFor(
      (f) => f.json.kind === 'notification' && f.json.data.params.update.currentModeId === 'auto',
    );
    assert.equal(live.json.data.replayFor, undefined);
    sse.close();
  });

  test('two loads of the same session at once each get their own, complete replay', { timeout: 15_000 }, async () => {
    // A slow replay makes the two loads overlap unless the bridge serializes them.
    const slow = await startBridge({ agentEnvExtra: { FAKE_AGENT_SLOW_LOAD_MS: '300' } });
    try {
      await slow.bridge.agent.waitUntilReady();
      await checkConcurrentLoads(slow);
    } finally {
      await slow.bridge.stop();
    }
  });

  async function checkConcurrentLoads(ctx) {
    const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
    const sessionId = created.body.result.sessionId;
    const sse = openEvents(ctx.base);
    await sse.ready;
    await Promise.all([
      ctx.rpc('session/load', { sessionId, cwd: ctx.config.workspaces[0] }, 'load-a'),
      ctx.rpc('session/load', { sessionId, cwd: ctx.config.workspaces[0] }, 'load-b'),
    ]);
    await sse.waitFor((f) => f.json.kind === 'rpc_result' && f.json.data.requestId === 'load-b');
    await sse.waitFor((f) => f.json.kind === 'rpc_result' && f.json.data.requestId === 'load-a');
    const replay = sse.frames
      .filter((f) => f.json.kind === 'notification' && f.json.data.params.sessionId === sessionId && f.json.data.replayFor)
      .map((f) => `${f.json.data.replayFor}:${f.json.data.params.update.content.text}`);
    const first = replay[0].split(':')[0];
    const second = first === 'load-a' ? 'load-b' : 'load-a';
    assert.deepEqual(replay, [`${first}:earlier prompt`, `${first}:earlier answer`, `${second}:earlier prompt`, `${second}:earlier answer`]);
    sse.close();
  }

  test('writes an audit log without request contents', async () => {
    await ctx.rpc('session/list', { secret: 'do-not-log-me' });
    await new Promise((r) => setTimeout(r, 100));
    const log = readFileSync(join(ctx.config.stateDir, 'audit.log'), 'utf8');
    assert.match(log, /"method":"session\/list"/);
    assert.doesNotMatch(log, /do-not-log-me/);
    assert.doesNotMatch(log, new RegExp(TOKEN));
  });
});

describe('bridge resilience', () => {
  test('agent crash fails the in-flight call with 502 and the agent restarts', async () => {
    const ctx = await startBridge({ agentEnvExtra: { FAKE_AGENT_CRASH_ON_PROMPT: '1' } });
    try {
      await ctx.bridge.agent.waitUntilReady();
      const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
      const r = await ctx.rpc('session/prompt', { sessionId: created.body.result.sessionId, prompt: [{ type: 'text', text: 'x' }] });
      assert.equal(r.status, 502);
      assert.equal(r.body.error.code, -32099);
      await ctx.bridge.agent.waitUntilReady(10_000);
      assert.equal(ctx.bridge.agent.state, 'ready');
      assert.ok(ctx.bridge.agent.restarts >= 1);
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('an answer meant for a prompt from before an agent restart cannot answer a newer prompt', async () => {
    const marker = join(mkTemp('agm-once-'), 'exited');
    const ctx = await startBridge({ agentEnvExtra: { FAKE_AGENT_EXIT_ONCE_FILE: marker } });
    try {
      await ctx.bridge.agent.waitUntilReady();
      const sse = openEvents(ctx.base);
      await sse.ready;
      const first = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
      const p1 = ctx.rpc('session/prompt', { sessionId: first.body.result.sessionId, prompt: [{ type: 'text', text: 'x' }] });
      const oldAsk = await sse.waitFor(kind('agent_request'));
      assert.equal((await p1).status, 502, 'the agent exited during the turn');
      await sse.waitFor((f) => f.json.kind === 'agent_requests_cleared' && f.json.data.ids.includes(oldAsk.json.data.id));
      await ctx.bridge.agent.waitUntilReady(10_000);
      const second = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
      const p2 = ctx.rpc('session/prompt', { sessionId: second.body.result.sessionId, prompt: [{ type: 'text', text: 'y' }] });
      const newAsk = await sse.waitFor((f) => f.json.kind === 'agent_request' && f.json.data.id !== oldAsk.json.data.id);
      const stale = await ctx.call('/v1/respond', { method: 'POST', body: { id: oldAsk.json.data.id, result: { outcome: { outcome: 'selected', optionId: 'allow' } } } });
      assert.equal(stale.status, 409, 'the old id is gone even though the agent reused its own id');
      const ok = await ctx.call('/v1/respond', { method: 'POST', body: { id: newAsk.json.data.id, result: { outcome: { outcome: 'selected', optionId: 'deny' } } } });
      assert.equal(ok.status, 200);
      assert.equal((await p2).body.result.stopReason, 'end_turn');
      sse.close();
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('events larger than the socket buffer and big replays still reach the phone', async () => {
    const ctx = await startBridge({ maxBodyBytes: 20 * 1024 * 1024, replayBytes: 64 * 1024 * 1024 });
    try {
      await ctx.bridge.agent.waitUntilReady();
      const sse = openEvents(ctx.base);
      await sse.ready;
      const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
      const sessionId = created.body.result.sessionId;
      const big = 'p'.repeat(9 * 1024 * 1024);
      const p = ctx.rpc('session/prompt', { sessionId, prompt: [{ type: 'text', text: big }] }, 'big-1');
      const echoed = await sse.waitFor((f) => f.json.kind === 'client_prompt' && f.json.data.requestId === 'big-1', 20_000);
      assert.equal(echoed.json.data.prompt[0].text.length, big.length);
      await sse.waitFor((f) => f.json.kind === 'agent_request' && f.json.data.params.sessionId === sessionId);
      await ctx.rpc('session/cancel', { sessionId });
      await p;
      sse.close();

      // A reconnecting phone gets a 12 MB backlog in full.
      const before = `${ctx.bridge.hub.epoch}:${ctx.bridge.hub.lastSeq}`;
      for (let i = 0; i < 3; i++) ctx.bridge.hub.publish('notification', { method: 'test/big', params: { i, pad: 'q'.repeat(4 * 1024 * 1024) } });
      const again = openEvents(ctx.base, { lastEventId: before });
      await again.ready;
      for (let i = 0; i < 3; i++) await again.waitFor((f) => f.json.kind === 'notification' && f.json.data.params.i === i, 20_000);
      again.close();
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('a full replay reaches a phone even when it is as large as the per-phone queue cap', async () => {
    // The replay is bounded by the replay buffer, so it does not count toward the queue cap.
    // The replay (about 1.8 MB) is larger than the per-phone cap (1 MB), so it is
    // only delivered if it does not count toward that cap.
    const ctx = await startBridge({ replayBytes: 2 * 1024 * 1024, sseMaxQueuedBytes: 1024 * 1024 });
    try {
      const start = `${ctx.bridge.hub.epoch}:${ctx.bridge.hub.lastSeq}`;
      for (let i = 0; i < 300; i++) ctx.bridge.hub.publish('notification', { method: 'test/fill', params: { i, pad: 'r'.repeat(6000) } });
      const sse = openEvents(ctx.base, { lastEventId: start });
      await sse.ready;
      const last = await sse.waitFor((f) => f.json.kind === 'notification' && f.json.data.params.i === 299, 20_000);
      assert.ok(last);
      sse.close();
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('a phone that stops reading is dropped once its socket makes no progress', async () => {
    const ctx = await startBridge({ sseStallMs: 300, sseHeartbeatMs: 100 });
    try {
      const port = Number(new URL(ctx.base).port);
      const sock = connect(port, '127.0.0.1', () =>
        sock.write(`GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${TOKEN}\r\n\r\n`),
      );
      sock.on('error', () => {});
      await new Promise((r) => setTimeout(r, 200));
      sock.pause(); // stop reading, like a suspended phone
      const before = (await ctx.call('/v1/info')).body.bridge.connectedClients;
      assert.equal(before, 1);
      for (let i = 0; i < 40; i++) ctx.bridge.hub.publish('notification', { method: 'test/fill', params: { pad: 's'.repeat(512 * 1024) } });
      let after = before;
      for (let i = 0; i < 50 && after > 0; i++) {
        await new Promise((r) => setTimeout(r, 100));
        after = (await ctx.call('/v1/info')).body.bridge.connectedClients;
      }
      assert.equal(after, 0);
      sock.destroy();
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('a slow phone that keeps reading is not dropped', { timeout: 30_000 }, async () => {
    const ctx = await startBridge({ sseStallMs: 300, sseHeartbeatMs: 100 });
    try {
      const port = Number(new URL(ctx.base).port);
      let received = '';
      const sock = connect(port, '127.0.0.1', () =>
        sock.write(`GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${TOKEN}\r\n\r\n`),
      );
      sock.on('error', () => {});
      // Read slowly: pause after every chunk.
      sock.on('data', (d) => {
        received += d;
        sock.pause();
        setTimeout(() => sock.resume(), 15);
      });
      await new Promise((r) => setTimeout(r, 200));
      for (let i = 0; i < 100; i++) ctx.bridge.hub.publish('notification', { method: 'test/slow', params: { i, pad: 'u'.repeat(32 * 1024) } });
      const deadline = Date.now() + 25_000;
      while (!received.includes('"i":99,') && Date.now() < deadline) await new Promise((r) => setTimeout(r, 50));
      assert.ok(received.includes('"i":99,'), 'the slow phone received every event');
      assert.equal((await ctx.call('/v1/info')).body.bridge.connectedClients, 1, 'and is still connected');
      sock.destroy();
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('queued events across all phones are capped', async () => {
    const ctx = await startBridge({ sseTotalQueuedBytes: 4 * 1024 * 1024, sseStallMs: 60_000 });
    try {
      const port = Number(new URL(ctx.base).port);
      const socks = [0, 1].map(() => {
        const s = connect(port, '127.0.0.1', () => s.write(`GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${TOKEN}\r\n\r\n`));
        s.on('error', () => {});
        return s;
      });
      await new Promise((r) => setTimeout(r, 200));
      socks.forEach((s) => s.pause());
      for (let i = 0; i < 40; i++) ctx.bridge.hub.publish('notification', { method: 'test/fill', params: { pad: 't'.repeat(512 * 1024) } });
      let clients = 2;
      for (let i = 0; i < 50 && clients === 2; i++) {
        await new Promise((r) => setTimeout(r, 100));
        clients = (await ctx.call('/v1/info')).body.bridge.connectedClients;
      }
      assert.ok(clients < 2, 'at least one stalled phone was dropped although no single queue reached 64 MB');
      socks.forEach((s) => s.destroy());
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('replayed events count toward the cap across phones', async () => {
    // A stalled phone asking for a 3 MB replay passes a 1 MB total cap and is
    // dropped at once, long before the 60 s stall check.
    const ctx = await startBridge({ replayBytes: 4 * 1024 * 1024, sseTotalQueuedBytes: 1024 * 1024, sseStallMs: 60_000 });
    try {
      const start = `${ctx.bridge.hub.epoch}:${ctx.bridge.hub.lastSeq}`;
      for (let i = 0; i < 100; i++) ctx.bridge.hub.publish('notification', { method: 'test/fill', params: { i, pad: 'v'.repeat(30 * 1024) } });
      const port = Number(new URL(ctx.base).port);
      const sock = connect(port, '127.0.0.1', () => {
        sock.pause(); // never read
        sock.write(`GET /v1/events HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer ${TOKEN}\r\nLast-Event-ID: ${start}\r\n\r\n`);
      });
      sock.on('error', () => {});
      let clients = 1;
      let seen = false;
      for (let i = 0; i < 40 && (clients > 0 || !seen); i++) {
        await new Promise((r) => setTimeout(r, 50));
        clients = (await ctx.call('/v1/info')).body.bridge.connectedClients;
        if (clients > 0) seen = true;
        if (!seen && i > 10) break;
      }
      assert.equal(clients, 0, 'the stalled phone was dropped by the total cap');
      sock.destroy();
    } finally {
      await ctx.bridge.stop();
    }
  });

  const hasOpenssl = spawnSync('openssl', ['version']).status === 0;
  test('serves HTTPS with --tls-cert and --tls-key', { skip: hasOpenssl ? false : 'openssl is not installed' }, async () => {
    const dir = mkTemp('agm-tls-');
    const key = join(dir, 'key.pem');
    const cert = join(dir, 'cert.pem');
    const made = spawnSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-keyout', key, '-out', cert, '-days', '1', '-subj', '/CN=localhost']);
    assert.equal(made.status, 0, String(made.stderr));
    const ctx = await startBridge({ tls: { cert: readFileSync(cert), key: readFileSync(key) } });
    try {
      const port = Number(new URL(ctx.base).port);
      const get = (path) =>
        new Promise((resolve, reject) => {
          const req = httpsRequest(
            {
              host: '127.0.0.1', port, path, agent: false, ca: readFileSync(cert),
              checkServerIdentity: () => undefined, headers: { authorization: `Bearer ${TOKEN}` },
            },
            (res) => {
              const protocol = res.socket.getProtocol(); // read now: the socket is released at 'end'
              let body = '';
              res.on('data', (d) => (body += d));
              res.on('end', () => resolve({ status: res.statusCode, body, protocol }));
            },
          );
          req.on('error', reject);
          req.end();
        });
      const health = await get('/v1/health');
      assert.equal(health.status, 200);
      assert.match(health.protocol, /^TLSv1\.[23]$/);
      const info = await get('/v1/info');
      assert.equal(info.status, 200);
      assert.equal(JSON.parse(info.body).bridge.name, 'test-bridge');
      // Plain HTTP to the TLS port does not work.
      await assert.rejects(fetch(`http://127.0.0.1:${port}/v1/health`));
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('agent requests outside session/* are refused by the bridge, not relayed', async () => {
    const ctx = await startBridge({ agentEnvExtra: { FAKE_AGENT_FS_REQUEST: '1' } });
    try {
      const sse = openEvents(ctx.base);
      await sse.ready;
      const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
      const sessionId = created.body.result.sessionId;
      const p = ctx.rpc('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'x' }] });
      const fsMsg = await sse.waitFor(
        (f) => f.json.kind === 'notification' && String(f.json.data.params.update.content?.text ?? '').startsWith('fs:'),
      );
      assert.match(fsMsg.json.data.params.update.content.text, /-32601/);
      const ask = await sse.waitFor(kind('agent_request'));
      assert.equal(ask.json.data.method, 'session/request_permission');
      assert.ok(!sse.frames.some((f) => f.json.kind === 'agent_request' && f.json.data.method.startsWith('fs/')));
      await ctx.call('/v1/respond', { method: 'POST', body: { id: ask.json.data.id, result: { outcome: { outcome: 'cancelled' } } } });
      assert.equal((await p).status, 200);
      sse.close();
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('an agent that never starts is reported as unavailable', async () => {
    const ctx = await startBridge({ agentEnvExtra: { FAKE_AGENT_FAIL_INIT: '1' }, agentMaxConsecutiveFailures: 2 });
    try {
      const r = await ctx.rpc('session/list', {});
      assert.equal(r.status, 503);
      assert.equal(r.body.error.code, -32098);
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('locks out bad tokens after repeated failures, but a valid token still works', async () => {
    const ctx = await startBridge();
    try {
      for (let i = 0; i < 10; i++) await ctx.call('/v1/info', { token: 'bad' });
      assert.equal((await ctx.call('/v1/info', { token: 'bad' })).status, 429);
      assert.equal((await ctx.call('/v1/info')).status, 200);
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('webhook gets content-free events for permission prompts and finished turns', async () => {
    const posted = [];
    const fakeFetch = async (url, init) => {
      posted.push({ url, body: JSON.parse(init.body) });
      return { ok: true };
    };
    const ctx = await startBridge({ notifyWebhook: 'https://hooks.example/agm' }, { fetch: fakeFetch });
    try {
      const sse = openEvents(ctx.base);
      await sse.ready;
      const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
      const sessionId = created.body.result.sessionId;
      const p = ctx.rpc('session/prompt', { sessionId, prompt: [{ type: 'text', text: 'top secret prompt' }] });
      const ask = await sse.waitFor(kind('agent_request'));
      await ctx.call('/v1/respond', { method: 'POST', body: { id: ask.json.data.id, result: { outcome: { outcome: 'selected', optionId: 'deny' } } } });
      await p;
      await new Promise((r) => setTimeout(r, 50));
      assert.deepEqual(posted.map((x) => x.body.event), ['permission_requested', 'turn_ended']);
      assert.ok(posted.every((x) => x.url === 'https://hooks.example/agm' && x.body.sessionId === sessionId));
      assert.doesNotMatch(JSON.stringify(posted), /top secret|echo acp-ok/);
      sse.close();
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('start() does not spawn the agent when the port is already in use', async () => {
    const blocker = createNetServer();
    await new Promise((r) => blocker.listen(0, '127.0.0.1', r));
    const { port } = blocker.address();
    const dir = mkTemp('agm-eaddr-');
    const marker = join(dir, 'spawned');
    const script = join(dir, 'marker.mjs');
    writeFileSync(script, `import { writeFileSync } from 'node:fs'; writeFileSync(${JSON.stringify(marker)}, 'yes');\n`);
    const bridge = createBridge(makeConfig({ port, agentCommand: process.execPath, agentArgs: [script] }), { logger: silent });
    try {
      await assert.rejects(() => bridge.start(), (e) => e.code === 'EADDRINUSE');
      assert.equal(existsSync(marker), false, 'agent must not spawn when listen fails');
      assert.equal(bridge.agent.state, 'stopped');
    } finally {
      await new Promise((r) => blocker.close(r));
    }
  });

  test('audit log creates missing stateDir when AGM_TOKEN is used, and headersTimeout > keepAliveTimeout', async () => {
    const parent = mkTemp('agm-audit-');
    const missingState = join(parent, 'nested', 'state');
    const warns = [];
    const ctx = await startBridge({ stateDir: missingState }, { logger: { info() {}, warn: (m) => warns.push(m), error() {} } });
    try {
      assert.ok(ctx.bridge.server.headersTimeout > ctx.bridge.server.keepAliveTimeout);
      const res = await ctx.call('/v1/info');
      assert.equal(res.status, 200);
      await new Promise((r) => setTimeout(r, 80));
      assert.equal(existsSync(join(missingState, 'audit.log')), true);
      assert.deepEqual(warns, []);
    } finally {
      await ctx.bridge.stop();
    }
  });

  test('session/load response and live notification in the same stdout chunk are ordered and untagged', async () => {
    const ctx = await startBridge({ agentEnvExtra: { FAKE_AGENT_LOAD_SAME_CHUNK_LIVE: '1' } });
    try {
      const sse = openEvents(ctx.base);
      await sse.ready;
      const created = await ctx.rpc('session/new', { cwd: ctx.config.workspaces[0] });
      const sessionId = created.body.result.sessionId;
      const startLen = sse.frames.length;
      const loaded = await ctx.rpc('session/load', { sessionId, cwd: ctx.config.workspaces[0] }, 'ld-chunk');
      assert.equal(loaded.status, 200);
      await sse.waitFor((f) => f.json?.kind === 'notification' && f.json?.data?.params?.update?.content?.text === 'post-load-live');
      const slice = sse.frames.slice(startLen).filter((f) => f.json);
      const rpcIdx = slice.findIndex((f) => f.json.kind === 'rpc_result' && f.json.data.requestId === 'ld-chunk');
      const liveIdx = slice.findIndex((f) => f.json.kind === 'notification' && f.json.data.params?.update?.content?.text === 'post-load-live');
      assert.ok(rpcIdx >= 0 && liveIdx > rpcIdx, 'rpc_result must precede post-load live notification');
      assert.equal(slice[liveIdx].json.data.replayFor, undefined, 'post-load live update must not carry replayFor');
      sse.close();
    } finally {
      await ctx.bridge.stop();
    }
  });
});
