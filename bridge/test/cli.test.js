// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0
//
// Tests for the agm-bridge command line, run as a real child process.

import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { chmodSync, mkdtempSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { fileURLToPath } from 'node:url';

const tempDirs = [];
function mkTemp(prefix) {
  const dir = mkdtempSync(join(tmpdir(), prefix));
  tempDirs.push(dir);
  return dir;
}
after(() => {
  for (const dir of tempDirs) rmSync(dir, { recursive: true, force: true });
});

const CLI = fileURLToPath(new URL('../bin/agm-bridge.js', import.meta.url));
const FAKE_AGENT = fileURLToPath(new URL('./fixtures/fake-agent.js', import.meta.url));
const PKG = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'));
const TOKEN = 'cli-test-token-' + 'y'.repeat(40);

function cleanEnv(extra = {}) {
  const env = { ...process.env, ...extra };
  if (!('AGM_TOKEN' in extra)) delete env.AGM_TOKEN;
  delete env.AGM_STATE_DIR;
  return env;
}

function run(args, env = cleanEnv()) {
  const r = spawnSync(process.execPath, [CLI, ...args], { env, encoding: 'utf8', timeout: 20_000 });
  return { code: r.status, out: r.stdout, err: r.stderr };
}

test('cli: version, help, and unknown commands', () => {
  assert.equal(run(['version']).out.trim(), PKG.version);
  const help = run(['help']);
  assert.equal(help.code, 0);
  assert.match(help.out, /agm-bridge serve \[options\] \[-- <command> \[args\.\.\.\]\]/);
  const bad = run(['frobnicate']);
  assert.equal(bad.code, 2);
  assert.match(bad.err, /unknown command "frobnicate"/);
});

test('cli: pair prints a link with the stored token; token show and rotate', () => {
  const state = mkTemp('agm-cli-state-');
  const pair = run(['pair', '--url', 'https://mac.example.ts.net', '--name', 'My Mac', '--state-dir', state]);
  assert.equal(pair.code, 0);
  const token = readFileSync(join(state, 'token'), 'utf8').trim();
  assert.equal(statSync(join(state, 'token')).mode & 0o777, 0o600);
  assert.ok(pair.out.includes(`agm://pair?u=https%3A%2F%2Fmac.example.ts.net&t=${token}&n=My+Mac`));
  assert.equal(run(['token', 'show', '--state-dir', state]).out.trim(), token);
  assert.equal(run(['token', 'rotate', '--state-dir', state]).code, 0);
  const rotated = readFileSync(join(state, 'token'), 'utf8').trim();
  assert.notEqual(rotated, token);
  assert.ok(rotated.length >= 43);
  assert.equal(run(['pair', '--state-dir', state]).code, 2, 'pair without --url fails');
  assert.equal(run(['pair', '--url', '--state-dir', state]).code, 2, 'pair with missing --url value fails cleanly');
  assert.equal(run(['pair', '--url', 'not-a-url', '--state-dir', state]).code, 2, 'pair with bad URL fails cleanly');
  assert.equal(run(['pair', '--url', 'https://mac.example.ts.net', '--state-dir', state], cleanEnv({ AGM_TOKEN: 'short' })).code, 2, 'pair rejects short AGM_TOKEN');
});

test('cli: serve refuses unsafe or invalid setups with exit code 2', () => {
  const ws = mkTemp('agm-cli-ws-');
  const env = cleanEnv({ AGM_TOKEN: TOKEN });
  assert.equal(run(['serve'], cleanEnv({ AGM_TOKEN: TOKEN, AGM_WORKSPACES: '' })).code, 2, 'empty AGM_WORKSPACES exits 2');
  const lan = run(['serve', '--host', '0.0.0.0', '-w', ws, '--', process.execPath, FAKE_AGENT], env);
  assert.equal(lan.code, 2);
  assert.match(lan.err, /refusing to listen on 0\.0\.0\.0 without TLS/);
  const missing = run(['serve', '-w', ws, '--', 'no-such-agent-xyz'], env);
  assert.equal(missing.code, 2);
  assert.match(missing.err, /could not find the agent command "no-such-agent-xyz"/);
  const mixed = run(['serve', '-w', ws, '--sandbox', '--', process.execPath, FAKE_AGENT], env);
  assert.equal(mixed.code, 2);
  assert.match(mixed.err, /--sandbox only applies to agy/);
});

test('cli: doctor strips AGM_* variables before running agy', () => {
  const dir = mkTemp('agm-cli-doc-');
  const state = join(dir, 'state');
  const envOut = join(dir, 'env.json');
  const fakeAgy = join(dir, 'agy');
  writeFileSync(
    fakeAgy,
    `#!${process.execPath}\nconst { writeFileSync } = require('node:fs');\nwriteFileSync(${JSON.stringify(envOut)}, JSON.stringify(Object.keys(process.env).filter((k) => k.startsWith('AGM_'))));\nprocess.stdin.on('data', () => { process.stdout.write(JSON.stringify({ jsonrpc: '2.0', id: 1, result: { protocolVersion: 1, agentInfo: { name: 'test', version: '1' } } }) + '\\n'); });\n`,
  );
  chmodSync(fakeAgy, 0o755);
  const res = run(['doctor', '--state-dir', state], cleanEnv({ AGM_AGY: fakeAgy, AGM_TOKEN: TOKEN }));
  assert.equal(res.code, 0, res.out + res.err);
  assert.deepEqual(JSON.parse(readFileSync(envOut, 'utf8')), []);
});

test('cli: serve runs another ACP agent after "--", hides the token from it, and stops on SIGTERM', async () => {
  const ws = realpathSync(mkTemp('agm-cli-ws-'));
  const state = mkTemp('agm-cli-state-');
  const child = spawn(
    process.execPath,
    [CLI, 'serve', '--port', '0', '-w', ws, '--state-dir', state, '--', process.execPath, FAKE_AGENT],
    { env: cleanEnv({ AGM_TOKEN: TOKEN, AGM_NAME: 'cli-test', FAKE_AGENT_REPORT_ENV: '1' }), stdio: ['ignore', 'pipe', 'pipe'] },
  );
  let out = '';
  child.stdout.on('data', (d) => (out += d));
  const exited = new Promise((resolve) => child.once('exit', (code, signal) => resolve({ code, signal })));
  try {
    const port = await new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`no listening line; output: ${out}`)), 10_000);
      child.stdout.on('data', () => {
        // Wait for the whole startup banner; stdout arrives in chunks.
        const m = /listening on http:\/\/127\.0\.0\.1:(\d+)/.exec(out);
        if (m && out.includes('Workspaces:')) {
          clearTimeout(timer);
          resolve(Number(m[1]));
        }
      });
    });
    assert.match(out, new RegExp(`Agent: ${process.execPath.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')} .*fake-agent\\.js`));
    const base = `http://127.0.0.1:${port}`;
    assert.equal((await fetch(`${base}/v1/health`)).status, 200);
    let info;
    for (let i = 0; i < 50; i++) {
      info = await (await fetch(`${base}/v1/info`, { headers: { authorization: `Bearer ${TOKEN}` } })).json();
      if (info.agent.state === 'ready') break;
      await new Promise((r) => setTimeout(r, 100));
    }
    assert.equal(info.agent.state, 'ready');
    assert.deepEqual(info.agent.initialize._meta.fakeAgent.agmVars, [], 'no AGM_* variable, including the token, reaches the agent');
    assert.equal(info.bridge.name, 'cli-test');
    assert.deepEqual(info.workspaces.map((w) => w.path), [ws]);
  } finally {
    child.kill('SIGTERM');
  }
  const { code } = await exited;
  assert.equal(code, 0);
  assert.match(out, /SIGTERM received, shutting down/);
});
