// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

/**
 * Minimal JSON-RPC 2.0 peer over newline-delimited JSON, as used by the
 * Agent Client Protocol (ACP) stdio transport.
 *
 * The peer is transport-agnostic: give it a `write(line)` function and feed
 * it incoming lines with `handleLine(line)`.
 */

import { EventEmitter } from 'node:events';

export const RpcErrorCode = Object.freeze({
  PARSE_ERROR: -32700,
  INVALID_REQUEST: -32600,
  METHOD_NOT_FOUND: -32601,
  INVALID_PARAMS: -32602,
  INTERNAL_ERROR: -32603,
  /** Bridge-specific: the agent process exited while the request was pending. */
  AGENT_RESTARTED: -32099,
  /** Bridge-specific: the agent process is not running. */
  AGENT_UNAVAILABLE: -32098,
  /** Bridge-specific: request timed out waiting for the agent. */
  TIMEOUT: -32097,
});

export class RpcError extends Error {
  constructor(code, message, data) {
    super(message);
    this.name = 'RpcError';
    this.code = code;
    if (data !== undefined) this.data = data;
  }

  toJSON() {
    const out = { code: this.code, message: this.message };
    if (this.data !== undefined) out.data = this.data;
    return out;
  }
}

/**
 * Events:
 *  - 'request'      ({ id, method, params })  incoming request from the agent
 *  - 'notification' ({ method, params })      incoming notification
 *  - 'invalid'      (line, error)             unparseable line
 */
export class JsonRpcPeer extends EventEmitter {
  #write;
  #nextId = 1;
  #pending = new Map();

  constructor(write) {
    super();
    this.#write = write;
  }

  get pendingCount() {
    return this.#pending.size;
  }

  /**
   * Sends a request and resolves with its result (or rejects with RpcError).
   * `onResponse(err, result)`, if given, runs synchronously when the response
   * line is handled (before any subsequent line in the same read chunk).
   */
  request(method, params, { timeoutMs = 0, onResponse } = {}) {
    const id = this.#nextId++;
    return new Promise((resolve, reject) => {
      let timer = null;
      if (timeoutMs > 0) {
        // Not unref'd: the timer is always cleared by a response or failAll(),
        // and an unref'd timer lets the process exit with the request pending.
        timer = setTimeout(() => {
          this.#pending.delete(id);
          const err = new RpcError(RpcErrorCode.TIMEOUT, `${method} timed out after ${timeoutMs} ms`);
          try {
            onResponse?.(err, undefined);
          } catch {
            /* listener error must not break rejection */
          }
          reject(err);
        }, timeoutMs);
      }
      this.#pending.set(id, { resolve, reject, timer, method, onResponse });
      try {
        this.#send({ jsonrpc: '2.0', id, method, params: params ?? {} });
      } catch (err) {
        if (timer) clearTimeout(timer);
        this.#pending.delete(id);
        reject(err instanceof RpcError ? err : new RpcError(RpcErrorCode.AGENT_UNAVAILABLE, String(err?.message ?? err)));
      }
    });
  }

  notify(method, params) {
    this.#send({ jsonrpc: '2.0', method, params: params ?? {} });
  }

  respond(id, result) {
    this.#send({ jsonrpc: '2.0', id, result: result ?? null });
  }

  respondError(id, error) {
    const err = error instanceof RpcError ? error.toJSON() : error;
    this.#send({ jsonrpc: '2.0', id, error: err });
  }

  /** Rejects every pending request, e.g. when the transport dies. */
  failAll(error) {
    for (const [id, p] of this.#pending) {
      if (p.timer) clearTimeout(p.timer);
      this.#pending.delete(id);
      try {
        p.onResponse?.(error, undefined);
      } catch {
        /* listener error must not skip remaining pending requests */
      }
      p.reject(error);
    }
  }

  handleLine(line) {
    const trimmed = line.trim();
    if (!trimmed) return;
    let msg;
    try {
      msg = JSON.parse(trimmed);
    } catch (err) {
      this.emit('invalid', trimmed, err);
      return;
    }
    if (msg === null || typeof msg !== 'object' || Array.isArray(msg)) {
      this.emit('invalid', trimmed, new Error('not a JSON-RPC object'));
      return;
    }
    const hasId = Object.prototype.hasOwnProperty.call(msg, 'id') && msg.id !== null;
    if (typeof msg.method === 'string') {
      if (hasId) this.emit('request', { id: msg.id, method: msg.method, params: msg.params ?? {} });
      else this.emit('notification', { method: msg.method, params: msg.params ?? {} });
      return;
    }
    if (hasId) {
      const p = this.#pending.get(msg.id);
      if (!p) return; // Late response after timeout; drop.
      this.#pending.delete(msg.id);
      if (p.timer) clearTimeout(p.timer);
      if (msg.error) {
        const err = new RpcError(msg.error.code ?? RpcErrorCode.INTERNAL_ERROR, msg.error.message ?? 'error', msg.error.data);
        err.remote = true; // Returned by the agent, not raised by the bridge.
        try {
          p.onResponse?.(err, undefined);
        } catch {
          /* listener error must not break rejection */
        }
        p.reject(err);
      } else {
        try {
          p.onResponse?.(undefined, msg.result);
        } catch {
          /* listener error must not break resolution */
        }
        p.resolve(msg.result);
      }
      return;
    }
    this.emit('invalid', trimmed, new Error('message has neither method nor id'));
  }

  #send(obj) {
    this.#write(JSON.stringify(obj) + '\n');
  }
}
