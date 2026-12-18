// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

/**
 * Supervises the `agy acp` child process and exposes it as a JSON-RPC peer.
 *
 * Lifecycle: stopped -> starting -> ready -> (exited -> backoff -> starting ...)
 * The bridge performs the ACP `initialize` handshake once per process start and
 * caches the result so every phone shares the same agent process.
 */

import { spawn } from 'node:child_process';
import { EventEmitter } from 'node:events';
import { createInterface } from 'node:readline';
import { JsonRpcPeer, RpcError, RpcErrorCode } from './jsonrpc.js';
import { ACP_PROTOCOL_VERSION, BRIDGE_VERSION } from './version.js';

export const AgentState = Object.freeze({
  STOPPED: 'stopped',
  STARTING: 'starting',
  READY: 'ready',
  BACKOFF: 'backoff',
  FAILED: 'failed',
});

/**
 * Events:
 *  - 'state'        (state, detail)
 *  - 'notification' ({ method, params })
 *  - 'request'      ({ id, method, params })      agent -> client request
 *  - 'requests_dropped' ()                        agent exited; outstanding agent requests are void
 *  - 'stderr'       (line)
 */
export class AgentSupervisor extends EventEmitter {
  #opts;
  #child = null;
  #peer = null;
  #state = AgentState.STOPPED;
  #stopping = false;
  #restarts = 0;
  #consecutiveFailures = 0;
  #backoffTimer = null;
  #initializeResult = null;
  #readyWaiters = [];
  #lastExit = null;
  #startedAt = null;
  #readyAt = 0;

  /**
   * @param {object} opts
   * @param {string} opts.command          Executable (e.g. path to `agy`).
   * @param {string[]} opts.args           Arguments (e.g. ['acp', '--add-dir', ...]).
   * @param {object} [opts.env]            Environment for the child.
   * @param {string} [opts.cwd]            Working directory for the child.
   * @param {number} [opts.initTimeoutMs]  Timeout for the initialize handshake.
   * @param {number} [opts.maxBackoffMs]   Maximum restart backoff.
   * @param {number} [opts.maxConsecutiveFailures] Give up after this many failed starts in a row.
   */
  constructor(opts) {
    super();
    this.#opts = {
      initTimeoutMs: 60_000,
      maxBackoffMs: 30_000,
      maxConsecutiveFailures: 10,
      stableUptimeMs: 5_000,
      ...opts,
    };
  }

  get state() {
    return this.#state;
  }

  get initializeResult() {
    return this.#initializeResult;
  }

  get restarts() {
    return this.#restarts;
  }

  get status() {
    return {
      state: this.#state,
      restarts: this.#restarts,
      startedAt: this.#startedAt,
      lastExit: this.#lastExit,
      agentInfo: this.#initializeResult?.agentInfo ?? null,
    };
  }

  start() {
    this.#stopping = false;
    if (this.#backoffTimer) {
      clearTimeout(this.#backoffTimer);
      this.#backoffTimer = null;
    }
    if (this.#child || this.#state === AgentState.STARTING || this.#state === AgentState.READY) return;
    this.#spawn();
  }

  #rejectReadyWaiters(message) {
    const waiters = this.#readyWaiters;
    this.#readyWaiters = [];
    for (const w of waiters) w.reject(new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, message));
  }

  async stop() {
    this.#stopping = true;
    if (this.#backoffTimer) clearTimeout(this.#backoffTimer);
    this.#backoffTimer = null;
    const child = this.#child;
    if (!child) {
      this.#setState(AgentState.STOPPED);
      this.#rejectReadyWaiters('agent stopped');
      return;
    }
    await new Promise((resolve) => {
      const timer = setTimeout(() => {
        child.kill('SIGKILL');
      }, 5_000);
      timer.unref?.();
      child.once('exit', () => {
        clearTimeout(timer);
        resolve();
      });
      child.stdin?.end();
      child.kill('SIGTERM');
    });
  }

  /** Resolves once the agent is initialized (or rejects if it cannot start). */
  waitUntilReady(timeoutMs = 60_000) {
    if (this.#state === AgentState.READY) return Promise.resolve(this.#initializeResult);
    if (this.#stopping) {
      return Promise.reject(new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, 'agent stopped'));
    }
    if (this.#state === AgentState.FAILED) {
      return Promise.reject(new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, 'agent failed to start; see bridge logs'));
    }
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.#readyWaiters = this.#readyWaiters.filter((w) => w.resolve !== resolve);
        reject(new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, 'agent is not ready'));
      }, timeoutMs);
      timer.unref?.();
      this.#readyWaiters.push({
        resolve: (v) => {
          clearTimeout(timer);
          resolve(v);
        },
        reject: (e) => {
          clearTimeout(timer);
          reject(e);
        },
      });
    });
  }

  async request(method, params, { timeoutMs = 0, onResponse } = {}) {
    await this.waitUntilReady();
    if (!this.#peer) throw new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, 'agent is not running');
    return this.#peer.request(method, params, { timeoutMs, onResponse });
  }

  notify(method, params) {
    if (this.#state !== AgentState.READY) {
      throw new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, 'agent is not ready');
    }
    this.#peer.notify(method, params);
  }

  respond(id, result) {
    if (!this.#peer) throw new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, 'agent is not running');
    this.#peer.respond(id, result);
  }

  respondError(id, error) {
    if (!this.#peer) throw new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, 'agent is not running');
    this.#peer.respondError(id, error);
  }

  #setState(state, detail) {
    this.#state = state;
    this.emit('state', state, detail ?? null);
  }

  #spawn() {
    this.#setState(AgentState.STARTING);
    let child;
    try {
      const defaultEnv = Object.fromEntries(Object.entries(process.env).filter(([k]) => !k.startsWith('AGM_')));
      child = spawn(this.#opts.command, this.#opts.args, {
        cwd: this.#opts.cwd,
        env: this.#opts.env ?? defaultEnv,
        stdio: ['pipe', 'pipe', 'pipe'],
      });
    } catch (err) {
      this.#onExit(null, null, err);
      return;
    }
    this.#child = child;
    this.#startedAt = new Date().toISOString();

    const peer = new JsonRpcPeer((line) => {
      if (!child.stdin || child.stdin.destroyed || !child.stdin.writable) {
        throw new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, 'agent stdin is closed');
      }
      child.stdin.write(line);
    });
    this.#peer = peer;
    peer.on('notification', (n) => this.emit('notification', n));
    peer.on('request', (r) => this.emit('request', r));
    peer.on('invalid', (line) => this.emit('stderr', `[non-JSON stdout] ${line.slice(0, 200)}`));

    createInterface({ input: child.stdout, crlfDelay: Infinity }).on('line', (line) => peer.handleLine(line));
    createInterface({ input: child.stderr, crlfDelay: Infinity }).on('line', (line) => this.emit('stderr', line));
    child.stdin.on('error', () => {
      /* EPIPE on exit is handled by the exit handler. */
    });

    let exited = false;
    child.once('error', (err) => {
      if (exited) return;
      exited = true;
      this.#onExit(null, null, err);
    });
    child.once('exit', (code, signal) => {
      if (exited) return;
      exited = true;
      this.#onExit(code, signal, null);
    });

    peer
      .request(
        'initialize',
        {
          protocolVersion: ACP_PROTOCOL_VERSION,
          // The agent runs its own file and terminal tools on the desktop, so
          // the bridge does not offer client-side fs/terminal capabilities.
          clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
          clientInfo: { name: 'agm-bridge', title: 'Antigravity Mobile bridge', version: BRIDGE_VERSION },
        },
        { timeoutMs: this.#opts.initTimeoutMs },
      )
      .then((result) => {
        if (this.#child !== child) return;
        this.#initializeResult = result;
        this.#readyAt = Date.now();
        this.#setState(AgentState.READY, { agentInfo: result?.agentInfo ?? null });
        const waiters = this.#readyWaiters;
        this.#readyWaiters = [];
        for (const w of waiters) w.resolve(result);
      })
      .catch((err) => {
        if (this.#child !== child) return;
        this.emit('stderr', `initialize failed: ${err.message}`);
        const killTimer = setTimeout(() => child.kill('SIGKILL'), 5_000);
        killTimer.unref?.();
        child.once('exit', () => clearTimeout(killTimer));
        child.kill('SIGTERM');
      });
  }

  #onExit(code, signal, error) {
    this.#lastExit = {
      at: new Date().toISOString(),
      code: code ?? null,
      signal: signal ?? null,
      error: error ? String(error.message ?? error) : null,
    };
    const wasReady = this.#state === AgentState.READY;
    this.#peer?.failAll(new RpcError(RpcErrorCode.AGENT_RESTARTED, 'agent process exited'));
    this.#peer = null;
    this.#child = null;
    this.emit('requests_dropped');

    if (this.#stopping) {
      this.#setState(AgentState.STOPPED, this.#lastExit);
      this.#rejectReadyWaiters('agent stopped');
      return;
    }
    const stable = wasReady && Date.now() - this.#readyAt >= this.#opts.stableUptimeMs;
    if (stable) this.#consecutiveFailures = 0;
    else this.#consecutiveFailures += 1;

    if (this.#consecutiveFailures >= this.#opts.maxConsecutiveFailures) {
      this.#setState(AgentState.FAILED, this.#lastExit);
      this.#rejectReadyWaiters('agent failed to start');
      return;
    }
    const delay = Math.min(this.#opts.maxBackoffMs, 500 * 2 ** Math.max(0, this.#consecutiveFailures - 1));
    this.#setState(AgentState.BACKOFF, { ...this.#lastExit, retryInMs: delay });
    this.#backoffTimer = setTimeout(() => {
      this.#backoffTimer = null;
      this.#restarts += 1;
      this.#spawn();
    }, delay);
    this.#backoffTimer.unref?.();
  }
}
