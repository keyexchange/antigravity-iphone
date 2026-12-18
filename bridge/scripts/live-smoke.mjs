#!/usr/bin/env node
// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0
//
// Live smoke test against a running bridge and the real `agy acp` agent.
// It creates a session, sends one prompt that runs a shell command, approves
// the permission prompt, waits for the turn to end, and checks the result.
//
//   AGM_URL=http://127.0.0.1:8787 AGM_TOKEN=... node scripts/live-smoke.mjs <workspace> [model-id] [out.jsonl]
//
// Uses real quota (one short turn). Without a model id the agent's default
// model is used; `agy models` lists the ids. Writes every bridge event to out.jsonl.
// It approves every permission prompt in its session.

import { createWriteStream, existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const [workspace, model, outPath = 'live-smoke-events.jsonl'] = process.argv.slice(2);
const base = process.env.AGM_URL ?? 'http://127.0.0.1:8787';
const token = process.env.AGM_TOKEN;
if (!workspace || !token) {
  console.error('usage: AGM_TOKEN=... node scripts/live-smoke.mjs <workspace> [model-id] [out.jsonl]');
  process.exit(2);
}
const headers = { authorization: `Bearer ${token}`, 'x-agm-client': 'live-smoke' };
const out = createWriteStream(outPath);
const marker = `agm-live-${Date.now()}`;
const target = join(workspace, 'agm_live_smoke.txt');

async function rpc(method, params, requestId) {
  const res = await fetch(`${base}/v1/rpc`, {
    method: 'POST',
    headers: { ...headers, 'content-type': 'application/json' },
    body: JSON.stringify({ method, params, requestId }),
  });
  const body = await res.json();
  if (body.error) throw new Error(`${method}: ${res.status} ${JSON.stringify(body.error)}`);
  return body.result;
}

const ctl = new AbortController();
const events = await fetch(`${base}/v1/events`, { headers, signal: ctl.signal });
if (events.status !== 200) throw new Error(`events: HTTP ${events.status}`);

let sessionId = null;
let turnDone;
const turnFinished = new Promise((r) => (turnDone = r));
const seen = { toolCalls: 0, permissions: 0, messages: '' };

(async () => {
  const dec = new TextDecoder();
  let buf = '';
  for await (const chunk of events.body) {
    buf += dec.decode(chunk, { stream: true });
    let i;
    while ((i = buf.indexOf('\n\n')) !== -1) {
      const frame = buf.slice(0, i);
      buf = buf.slice(i + 2);
      const data = frame.split('\n').filter((l) => l.startsWith('data:')).map((l) => l.slice(5).trimStart()).join('\n');
      if (!data) continue;
      out.write(data + '\n');
      const evt = JSON.parse(data);
      if (evt.kind === 'notification') {
        const u = evt.data.params?.update;
        if (evt.data.params?.sessionId !== sessionId || !u) continue;
        if (u.sessionUpdate === 'tool_call') seen.toolCalls += 1;
        if (u.sessionUpdate === 'agent_message_chunk' && u.content?.type === 'text') seen.messages += u.content.text;
      } else if (evt.kind === 'agent_request' && evt.data.params?.sessionId === sessionId) {
        seen.permissions += 1;
        const allow = evt.data.params.options.find((o) => o.kind === 'allow_once') ?? evt.data.params.options[0];
        console.log(`permission requested for: ${evt.data.params.toolCall?.title} -> ${allow.optionId}`);
        await fetch(`${base}/v1/respond`, {
          method: 'POST',
          headers: { ...headers, 'content-type': 'application/json' },
          body: JSON.stringify({ id: evt.data.id, result: { outcome: { outcome: 'selected', optionId: allow.optionId } } }),
        });
      } else if (evt.kind === 'rpc_result' && evt.data.requestId === 'smoke-prompt') {
        turnDone(evt.data);
      }
    }
  }
})().catch(() => {});

const created = await rpc('session/new', { cwd: workspace, mcpServers: [] });
sessionId = created.sessionId;
console.log(`session ${sessionId} (modes: ${created.modes?.availableModes?.map((m) => m.id).join(', ')})`);
if (model && model !== '-') await rpc('session/set_model', { sessionId, modelId: model });
const promptText = `Run exactly this shell command: echo ${marker} > agm_live_smoke.txt   Then reply with the single word: finished`;
rpc('session/prompt', { sessionId, prompt: [{ type: 'text', text: promptText }] }, 'smoke-prompt').catch((e) => console.error(e.message));

const timeout = setTimeout(() => {
  console.error('FAIL: turn did not finish within 180 s');
  process.exit(1);
}, 180_000);
const result = await turnFinished;
clearTimeout(timeout);
const list = await rpc('session/list', { cwd: workspace });
ctl.abort();
out.end();

const fileOk = existsSync(target) && readFileSync(target, 'utf8').trim() === marker;
const listed = list.sessions.some((s) => s.sessionId === sessionId);
const checks = {
  stopReason: result.result?.stopReason ?? `error ${JSON.stringify(result.error)}`,
  toolCalls: seen.toolCalls,
  permissionsAnswered: seen.permissions,
  fileWrittenByAgent: fileOk,
  sessionListed: listed,
  agentText: seen.messages.trim().slice(0, 80),
};
console.log(JSON.stringify(checks, null, 2));
const pass = checks.stopReason === 'end_turn' && fileOk && listed && seen.toolCalls > 0;
console.log(pass ? 'PASS' : 'FAIL');
process.exit(pass ? 0 : 1);
