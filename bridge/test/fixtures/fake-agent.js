#!/usr/bin/env node
// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0
//
// Test double for `agy acp`. It replays message shapes captured from a real
// Antigravity ACP Server 1.5.30 session (test/fixtures/acp-capture.jsonl).
// TEST FIXTURE ONLY - never used by the shipping bridge.
//
// Behaviour switches (environment):
//   FAKE_AGENT_CRASH_ON_PROMPT=1  exit(1) as soon as a prompt arrives
//   FAKE_AGENT_FS_REQUEST=1       send an fs/read_text_file request during a prompt
//   FAKE_AGENT_FAIL_INIT=1        exit(3) before answering initialize
//   FAKE_AGENT_REPORT_ENV=1       report in initialize which AGM_* variables are visible
//   FAKE_AGENT_EXIT_ONCE_FILE=f   exit(1) right after the first permission request,
//                                 once per marker file (the restarted agent behaves)
//   FAKE_AGENT_STATE_FILE=f       keep sessions in this file so they survive restarts
//   FAKE_AGENT_ELICIT=1           ask a session/elicitation question before the permission
//   FAKE_AGENT_SLOW_LOAD_MS=n     wait n ms between the two replayed history messages
//   FAKE_AGENT_SLOW_INIT_MS=n     wait n ms before answering initialize

import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { createInterface } from 'node:readline';

const capture = readFileSync(new URL('./acp-capture.jsonl', import.meta.url), 'utf8')
  .trim()
  .split('\n')
  .map((l) => JSON.parse(l));
const initResult = capture.find((m) => m.id === 1 && m.result).result;
const newResult = capture.find((m) => m.id === 2 && m.result).result;
const updates = capture.filter((m) => m.method === 'session/update').map((m) => m.params.update);
const permission = capture.find((m) => m.method === 'session/request_permission').params;

const out = (o) => process.stdout.write(JSON.stringify(o) + '\n');
const stateFile = process.env.FAKE_AGENT_STATE_FILE;
const sessions = new Map(stateFile && existsSync(stateFile) ? JSON.parse(readFileSync(stateFile, 'utf8')) : []);
let sessionCounter = sessions.size;
const saveSessions = () => stateFile && writeFileSync(stateFile, JSON.stringify([...sessions]));
let agentReqId = 0;
const waiting = new Map();
let activePrompt = null;

if (process.env.FAKE_AGENT_FAIL_INIT === '1') process.exit(3);

function update(sessionId, u) {
  out({ jsonrpc: '2.0', method: 'session/update', params: { sessionId, update: u } });
}

function askClient(method, params) {
  const id = String(++agentReqId); // The real agent uses string ids.
  out({ jsonrpc: '2.0', id, method, params });
  return new Promise((resolve) => waiting.set(id, resolve));
}

async function runPrompt(id, params) {
  if (process.env.FAKE_AGENT_CRASH_ON_PROMPT === '1') process.exit(1);
  const { sessionId } = params;
  if (!sessions.has(sessionId)) {
    out({ jsonrpc: '2.0', id, error: { code: -32602, message: 'unknown session' } });
    return;
  }
  activePrompt = { id, sessionId, cancelled: false };
  const text = params.prompt?.map((b) => b.text ?? '').join('') ?? '';
  update(sessionId, { sessionUpdate: 'session_info_update', title: `Echo: ${text.slice(0, 20)}` });
  const toolCall = updates.find((u) => u.sessionUpdate === 'tool_call');
  update(sessionId, toolCall);
  if (process.env.FAKE_AGENT_ELICIT === '1') {
    const r = await askClient('session/elicitation', { sessionId, message: 'Pick one' });
    update(sessionId, { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `elicitation:${r.error ? 'declined' : 'answered'}` }, messageId: 'step-0' });
  }
  if (process.env.FAKE_AGENT_FS_REQUEST === '1') {
    const r = await askClient('fs/read_text_file', { sessionId, path: '/etc/hosts' });
    update(sessionId, { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `fs:${JSON.stringify(r)}` } });
  }
  const asked = askClient('session/request_permission', { ...permission, sessionId });
  const once = process.env.FAKE_AGENT_EXIT_ONCE_FILE;
  if (once && !existsSync(once)) {
    writeFileSync(once, 'x');
    setTimeout(() => process.exit(1), 50);
  }
  const answer = await asked;
  if (activePrompt.cancelled) {
    // Report what the client actually answered, so tests can check it.
    update(sessionId, { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `cancelled-with:${answer.result?.outcome?.outcome ?? 'error'}` } });
    out({ jsonrpc: '2.0', id, result: { stopReason: 'cancelled' } });
    activePrompt = null;
    return;
  }
  const chosen = answer.result?.outcome?.optionId ?? answer.result?.outcome?.outcome ?? 'error';
  for (const u of updates.filter((u) => u.sessionUpdate === 'tool_call_update')) update(sessionId, u);
  update(sessionId, { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: `permission:${chosen}` }, messageId: 'step-1' });
  update(sessionId, updates.find((u) => u.sessionUpdate === 'usage_update' && u._meta));
  out({ jsonrpc: '2.0', id, result: { stopReason: 'end_turn', usage: { totalTokens: 1 } } });
  activePrompt = null;
}

createInterface({ input: process.stdin }).on('line', (line) => {
  const msg = JSON.parse(line);
  if (msg.method === undefined && msg.id !== undefined) {
    const resolve = waiting.get(msg.id);
    if (resolve) {
      waiting.delete(msg.id);
      resolve(msg);
    }
    return;
  }
  const { id, method, params } = msg;
  switch (method) {
    case 'initialize': {
      const result = process.env.FAKE_AGENT_REPORT_ENV === '1'
        ? { ...initResult, _meta: { fakeAgent: { agmVars: Object.keys(process.env).filter((k) => k.startsWith('AGM_')) } } }
        : initResult;
      setTimeout(() => out({ jsonrpc: '2.0', id, result }), Number(process.env.FAKE_AGENT_SLOW_INIT_MS ?? 0));
      break;
    }
    case 'session/new': {
      const sessionId = `fake-session-${++sessionCounter}`;
      sessions.set(sessionId, { cwd: params.cwd });
      saveSessions();
      out({ jsonrpc: '2.0', id, result: { ...newResult, sessionId } });
      update(sessionId, updates.find((u) => u.sessionUpdate === 'available_commands_update'));
      break;
    }
    case 'session/load':
      if (!sessions.has(params.sessionId)) {
        out({ jsonrpc: '2.0', id, error: { code: -32602, message: 'unknown session' } });
        break;
      }
    {
      update(params.sessionId, { sessionUpdate: 'user_message_chunk', content: { type: 'text', text: 'earlier prompt' } });
      const finish = () => {
        update(params.sessionId, { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'earlier answer' } });
        if (process.env.FAKE_AGENT_LOAD_SAME_CHUNK_LIVE === '1') {
          process.stdout.write(
            JSON.stringify({ jsonrpc: '2.0', id, result: { modes: newResult.modes, models: newResult.models } }) +
              '\n' +
              JSON.stringify({
                jsonrpc: '2.0',
                method: 'session/update',
                params: {
                  sessionId: params.sessionId,
                  update: { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: 'post-load-live' } },
                },
              }) +
              '\n',
          );
        } else {
          out({ jsonrpc: '2.0', id, result: { modes: newResult.modes, models: newResult.models } });
        }
      };
      const slow = Number(process.env.FAKE_AGENT_SLOW_LOAD_MS ?? 0);
      if (slow > 0) setTimeout(finish, slow);
      else finish();
      break;
    }
    case 'session/list':
      out({
        jsonrpc: '2.0',
        id,
        result: {
          sessions: [
            ...[...sessions].map(([sessionId, s]) => ({ sessionId, cwd: s.cwd, title: 'Fake', updatedAt: '2026-12-15T00:00:00Z' })),
            // A session created elsewhere on the machine; the bridge must hide it.
            { sessionId: 'outside-1', cwd: '/', title: 'Elsewhere', updatedAt: '2026-12-15T00:00:00Z' },
          ],
        },
      });
      break;
    case 'session/set_mode':
      update(params.sessionId, { sessionUpdate: 'current_mode_update', currentModeId: params.modeId });
      out({ jsonrpc: '2.0', id, result: {} });
      break;
    case 'session/prompt':
      runPrompt(id, params);
      break;
    case 'session/cancel':
      // Like a real ACP agent, wait for the client to answer pending requests
      // after a cancel; the turn ends only once the bridge has done so.
      if (activePrompt) activePrompt.cancelled = true;
      break;
    default:
      if (id !== undefined) out({ jsonrpc: '2.0', id, error: { code: -32601, message: `fake agent: ${method}` } });
  }
});
