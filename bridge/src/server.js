// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

/**
 * HTTP(S) front end of the bridge. See docs/PROTOCOL.md for the wire format.
 *
 *   GET  /v1/health      unauthenticated liveness probe
 *   GET  /v1/info        bridge + agent status, workspaces, pending requests
 *   GET  /v1/events      Server-Sent Events stream (replay with Last-Event-ID)
 *   POST /v1/rpc         call an allowed ACP method on the agent
 *   POST /v1/respond     answer an agent -> client request (e.g. permission)
 */

import { randomUUID } from 'node:crypto';
import { appendFile, mkdir, rename, stat } from 'node:fs/promises';
import { createServer as createHttpServer } from 'node:http';
import { createServer as createHttpsServer } from 'node:https';
import { dirname, join } from 'node:path';
import { AgentSupervisor } from './agent.js';
import { AuthThrottle, bearerFrom, tokensEqual } from './auth.js';
import { EventHub, sseFrame } from './hub.js';
import { RpcError, RpcErrorCode } from './jsonrpc.js';
import { RequestPolicy } from './policy.js';
import { BRIDGE_VERSION, PROTOCOL_VERSION } from './version.js';

const SSE_HEARTBEAT_MS = 15_000;
/** Live events queued for one SSE client beyond what its socket holds. The initial replay is not counted. */
const SSE_MAX_QUEUED_BYTES = 64 * 1024 * 1024;
/** Events queued across all SSE clients (including initial replay). */
const SSE_TOTAL_QUEUED_BYTES = 256 * 1024 * 1024;
/** A client whose full socket makes no progress for this long is dropped. */
const SSE_STALL_MS = 60_000;
const AUDIT_MAX_BYTES = 10 * 1024 * 1024;

class HttpError extends Error {
  constructor(status, code, message, headers = null) {
    super(message);
    this.status = status;
    this.code = code;
    this.headers = headers;
  }
}

function statusForRpcError(err) {
  // An error the agent returned is a successful bridge call.
  if (err.remote) return 200;
  switch (err.code) {
    case RpcErrorCode.METHOD_NOT_FOUND:
    case RpcErrorCode.INVALID_PARAMS:
    case RpcErrorCode.INVALID_REQUEST:
      return 400;
    case RpcErrorCode.AGENT_RESTARTED:
      return 502;
    case RpcErrorCode.AGENT_UNAVAILABLE:
      return 503;
    case RpcErrorCode.TIMEOUT:
      return 504;
    default:
      return 500;
  }
}

/** Prompt content for the client_prompt event: base64 media is left out to keep events small. */
function promptForEvent(prompt) {
  if (!Array.isArray(prompt)) return [];
  return prompt.map((b) => {
    if (b && (b.type === 'image' || b.type === 'audio') && typeof b.data === 'string') return { ...b, data: '' };
    if (b?.type === 'resource' && typeof b.resource?.blob === 'string') return { ...b, resource: { ...b.resource, blob: '' } };
    return b;
  });
}

/** Checks the shape of a `session/request_permission` response. */
function validatePermissionResult(params, result) {
  const outcome = result?.outcome;
  if (!outcome || typeof outcome.outcome !== 'string') {
    throw new HttpError(400, 'invalid_result', 'result.outcome.outcome is required');
  }
  if (outcome.outcome === 'cancelled') return;
  if (outcome.outcome !== 'selected') {
    throw new HttpError(400, 'invalid_result', 'outcome must be "selected" or "cancelled"');
  }
  const allowed = (params?.options ?? []).map((o) => o?.optionId).filter((id) => typeof id === 'string');
  if (typeof outcome.optionId !== 'string' || !allowed.includes(outcome.optionId)) {
    throw new HttpError(400, 'invalid_result', `optionId must be one of: ${allowed.join(', ')}`);
  }
}

/**
 * Creates a bridge instance. Nothing listens until `start()`.
 *
 * @param {object} config  See src/config.js for fields.
 * @param {object} [deps]  Injection points for tests ({ logger, fetch }).
 */
export function createBridge(config, deps = {}) {
  const log = deps.logger ?? console;
  const fetchFn = deps.fetch ?? globalThis.fetch;
  const hub = new EventHub({ maxEvents: config.replayEvents, maxBytes: config.replayBytes });
  const policy = new RequestPolicy({ workspaceRoots: config.workspaces, allowStdioMcp: config.allowClientStdioMcp });
  const throttle = new AuthThrottle();
  const agent = new AgentSupervisor({
    command: config.agentCommand,
    args: config.agentArgs,
    cwd: config.workspaces[0],
    env: config.agentEnv,
    initTimeoutMs: config.agentInitTimeoutMs,
    maxConsecutiveFailures: config.agentMaxConsecutiveFailures ?? 10,
  });
  /**
   * Agent -> client requests waiting for an answer, keyed by a bridge-assigned
   * id. The agent's own ids restart at "1" when it restarts, so they are never
   * shown to phones; a late answer can then never reach a newer request.
   * @type {Map<string, {id: string, agentId: any, method: string, params: any, receivedAt: string}>}
   */
  const pendingAgentRequests = new Map();
  const sseClients = new Set();
  const sseLimits = {
    heartbeatMs: config.sseHeartbeatMs ?? SSE_HEARTBEAT_MS,
    maxQueuedBytes: config.sseMaxQueuedBytes ?? SSE_MAX_QUEUED_BYTES,
    totalQueuedBytes: config.sseTotalQueuedBytes ?? SSE_TOTAL_QUEUED_BYTES,
    stallMs: config.sseStallMs ?? SSE_STALL_MS,
  };
  let totalQueuedBytes = 0;
  /** sessionId -> tag of the in-flight session/load whose history is replaying. */
  const inflightLoads = new Map();
  /** sessionId -> promise that settles when the last queued session/load is done. */
  const loadChains = new Map();
  const auditPath = config.stateDir ? join(config.stateDir, 'audit.log') : null;

  // ---- Agent wiring -------------------------------------------------------

  agent.on('state', (state, detail) => {
    if (config.verbose || state !== 'ready') log.info?.(`[agent] ${state}${detail ? ' ' + JSON.stringify(detail) : ''}`);
    hub.publish('agent_state', agent.status);
  });
  agent.on('stderr', (line) => {
    if (config.verbose) log.info?.(`[agent stderr] ${line}`);
  });
  agent.on('notification', ({ method, params }) => {
    // While a session/load is in flight the agent replays history as
    // session/update notifications. Tag them so other phones that already
    // show this session do not append the history twice.
    const replayFor = params?.sessionId !== undefined ? inflightLoads.get(params.sessionId) : undefined;
    hub.publish('notification', replayFor !== undefined ? { method, params, replayFor } : { method, params });
  });
  agent.on('request', ({ id, method, params }) => {
    // Only session-scoped requests (permission prompts and future
    // elicitations) are relayed to phones. The bridge advertises no fs or
    // terminal capability, so anything else is answered here.
    if (!method.startsWith('session/')) {
      try {
        agent.respondError(id, new RpcError(RpcErrorCode.METHOD_NOT_FOUND, `client does not implement ${method}`));
      } catch {
        /* agent gone */
      }
      return;
    }
    const entry = { id: randomUUID(), agentId: id, method, params, receivedAt: new Date().toISOString() };
    pendingAgentRequests.set(entry.id, entry);
    hub.publish('agent_request', publicRequest(entry));
    if (method === 'session/request_permission') notify('permission_requested', { sessionId: params?.sessionId ?? null });
  });
  agent.on('requests_dropped', () => {
    if (pendingAgentRequests.size === 0) return;
    const ids = [...pendingAgentRequests.values()].map((e) => e.id);
    pendingAgentRequests.clear();
    hub.publish('agent_requests_cleared', { ids, reason: 'agent_exited' });
  });

  function publicRequest(entry) {
    return { id: entry.id, method: entry.method, params: entry.params, receivedAt: entry.receivedAt };
  }

  /**
   * After session/cancel, answers every request the agent is waiting on for
   * that session: permission prompts with "cancelled" (as ACP requires), and
   * any other request with a "cancelled" error, so the agent is not left waiting.
   */
  function cancelPendingRequests(sessionId, client) {
    for (const entry of [...pendingAgentRequests.values()]) {
      if (entry.params?.sessionId !== sessionId) continue;
      const isPermission = entry.method === 'session/request_permission';
      const result = isPermission ? { outcome: { outcome: 'cancelled' } } : undefined;
      const error = isPermission ? undefined : { code: -32800, message: 'Cancelled by the client' };
      try {
        if (isPermission) agent.respond(entry.agentId, result);
        else agent.respondError(entry.agentId, error);
      } catch {
        /* agent gone; requests_dropped clears the table */
        continue;
      }
      pendingAgentRequests.delete(entry.id);
      hub.publish('agent_request_resolved', { id: entry.id, method: entry.method, sessionId, result, error, client });
    }
  }

  function notify(event, fields) {
    if (!config.notifyWebhook || !fetchFn) return;
    const body = JSON.stringify({ event, bridge: config.name, ...fields, at: new Date().toISOString() });
    const ctl = new AbortController();
    const timer = setTimeout(() => ctl.abort(), 5_000);
    timer.unref?.();
    fetchFn(config.notifyWebhook, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body,
      signal: ctl.signal,
    })
      .then((res) => res?.body?.cancel?.())
      .catch((err) => log.warn?.(`[notify] webhook failed: ${err.message}`))
      .finally(() => clearTimeout(timer));
  }

  // ---- Audit log ----------------------------------------------------------

  let auditChain = Promise.resolve();
  let auditDirReady = false;

  function audit(entry) {
    if (!auditPath) return;
    auditChain = auditChain.then(async () => {
      try {
        if (!auditDirReady) {
          await mkdir(dirname(auditPath), { recursive: true, mode: 0o700 });
          auditDirReady = true;
        }
        const s = await stat(auditPath).catch(() => null);
        if (s && s.size > AUDIT_MAX_BYTES) await rename(auditPath, auditPath + '.1');
        await appendFile(auditPath, JSON.stringify(entry) + '\n', { mode: 0o600 });
      } catch (err) {
        if (err?.code === 'ENOENT') auditDirReady = false;
        log.warn?.(`[audit] ${err.message}`);
      }
    });
  }

  // ---- HTTP helpers -------------------------------------------------------

  function send(res, status, body) {
    if (res.headersSent) return;
    const payload = JSON.stringify(body);
    res.writeHead(status, {
      'content-type': 'application/json; charset=utf-8',
      'content-length': Buffer.byteLength(payload),
      'cache-control': 'no-store',
      'x-content-type-options': 'nosniff',
    });
    res.end(payload);
  }

  function clientAddr(req) {
    return req.socket?.remoteAddress ?? "unknown";
  }

  function authenticate(req) {
    // A valid token always works, even while an address is locked out. Behind
    // `tailscale serve` every request comes from 127.0.0.1, so locking the
    // address itself would let anyone with a few bad guesses lock out every
    // paired device. The lockout only slows down guessing.
    const token = bearerFrom(req.headers.authorization);
    if (tokensEqual(token, config.token)) return;
    const addr = clientAddr(req);
    const locked = throttle.lockedFor(addr);
    if (locked > 0) {
      const secs = Math.ceil(locked / 1000);
      throw new HttpError(429, 'locked_out', `too many failed attempts; retry in ${secs} s`, { 'retry-after': String(secs) });
    }
    throttle.recordFailure(addr);
    throw new HttpError(401, 'unauthorized', 'missing or invalid bearer token');
  }

  async function readJson(req) {
    const ctype = req.headers['content-type'] ?? '';
    if (!/^application\/json\b/i.test(ctype)) throw new HttpError(415, 'unsupported_media_type', 'expected application/json');
    const chunks = [];
    let size = 0;
    let tooLarge = false;
    for await (const chunk of req) {
      size += chunk.length;
      if (size > config.maxBodyBytes) {
        // Drain (bounded) so the client can read the 413 instead of a reset.
        tooLarge = true;
        if (size > config.maxBodyBytes * 4) {
          req.destroy();
          break;
        }
        continue;
      }
      chunks.push(chunk);
    }
    if (tooLarge) throw new HttpError(413, 'payload_too_large', `body exceeds ${config.maxBodyBytes} bytes`);
    try {
      const value = JSON.parse(Buffer.concat(chunks).toString('utf8') || 'null');
      if (value === null || typeof value !== 'object' || Array.isArray(value)) throw new Error('not an object');
      return value;
    } catch {
      throw new HttpError(400, 'invalid_json', 'body must be a JSON object');
    }
  }

  function info() {
    return {
      bridge: {
        name: config.name,
        version: BRIDGE_VERSION,
        protocolVersion: PROTOCOL_VERSION,
        epoch: hub.epoch,
        lastEventId: hub.lastSeq ? `${hub.epoch}:${hub.lastSeq}` : null,
        connectedClients: sseClients.size,
      },
      agent: { ...agent.status, initialize: agent.initializeResult },
      workspaces: policy.workspaceRoots.map((path) => ({ path, name: path.split('/').filter(Boolean).pop() ?? path })),
      pendingAgentRequests: [...pendingAgentRequests.values()].map(publicRequest),
    };
  }

  // ---- Routes -------------------------------------------------------------

  async function handleRpc(req, res) {
    const body = await readJson(req);
    const { method, params } = body;
    const requestId = typeof body.requestId === 'string' ? body.requestId.slice(0, 128) : null;
    if (typeof method !== 'string') throw new HttpError(400, 'invalid_request', 'method is required');
    const spec = policy.describe(method);
    const cleanParams = policy.validate(method, params);
    res.locals.method = method;

    if (spec.kind === 'cached') {
      const result = await agent.waitUntilReady(30_000);
      send(res, 200, { result });
      return;
    }
    if (spec.kind === 'notification') {
      agent.notify(method, cleanParams);
      if (method === 'session/cancel' && typeof cleanParams.sessionId === 'string') {
        cancelPendingRequests(cleanParams.sessionId, res.locals.client);
      }
      send(res, 202, { ok: true });
      return;
    }

    if (method === 'session/prompt') {
      hub.publish('client_prompt', {
        requestId,
        sessionId: cleanParams.sessionId ?? null,
        prompt: promptForEvent(cleanParams.prompt),
        client: res.locals.client,
      });
    }
    const isLoad = method === 'session/load' && typeof cleanParams.sessionId === 'string';
    const loadTag = requestId ?? randomUUID();
    let releaseLoad = null;
    if (isLoad) {
      // One session/load per session at a time, so each load's history replay
      // is tagged with its own request id and never mixed with another's.
      const sessionId = cleanParams.sessionId;
      const previous = loadChains.get(sessionId) ?? Promise.resolve();
      let release;
      const mine = new Promise((resolve) => (release = resolve));
      const chain = previous.then(() => mine);
      loadChains.set(sessionId, chain);
      await previous;
      releaseLoad = () => {
        release();
        if (loadChains.get(sessionId) === chain) loadChains.delete(sessionId);
      };
      inflightLoads.set(sessionId, loadTag);
    }
    let resultPublished = false;
    const publishResult = (err, result) => {
      if (resultPublished) return;
      resultPublished = true;
      if (isLoad && inflightLoads.get(cleanParams.sessionId) === loadTag) inflightLoads.delete(cleanParams.sessionId);
      if (err) {
        const rpcErr = err instanceof RpcError ? err : new RpcError(RpcErrorCode.INTERNAL_ERROR, String(err?.message ?? err));
        hub.publish('rpc_result', { requestId, method, sessionId: cleanParams.sessionId ?? null, error: rpcErr.toJSON() });
        return;
      }
      if (method === 'session/list' && Array.isArray(result?.sessions)) {
        // Only list sessions a phone could open: session/load checks the cwd.
        result.sessions = result.sessions.filter((s) => policy.allowsPath(s?.cwd));
      }
      hub.publish('rpc_result', { requestId, method, sessionId: cleanParams.sessionId ?? null, result });
      if (method === 'session/prompt') {
        notify('turn_ended', { sessionId: cleanParams.sessionId ?? null, stopReason: result?.stopReason ?? null });
      }
    };
    try {
      // onResponse clears inflightLoads and publishes rpc_result synchronously
      // when the response line is handled, so a live notification in the same
      // stdout chunk is never tagged as replay or published ahead of rpc_result.
      const result = await agent.request(method, cleanParams, { timeoutMs: spec.timeoutMs, onResponse: publishResult });
      publishResult(undefined, result);
      send(res, 200, { result });
    } catch (err) {
      const rpcErr = err instanceof RpcError ? err : new RpcError(RpcErrorCode.INTERNAL_ERROR, String(err?.message ?? err));
      publishResult(rpcErr, undefined);
      send(res, statusForRpcError(rpcErr), { error: rpcErr.toJSON() });
    } finally {
      if (isLoad) {
        if (inflightLoads.get(cleanParams.sessionId) === loadTag) inflightLoads.delete(cleanParams.sessionId);
        releaseLoad();
      }
    }
  }

  async function handleRespond(req, res) {
    const body = await readJson(req);
    if (!Object.prototype.hasOwnProperty.call(body, 'id')) throw new HttpError(400, 'invalid_request', 'id is required');
    const key = typeof body.id === 'string' ? body.id : null;
    const entry = key === null ? undefined : pendingAgentRequests.get(key);
    if (!entry) throw new HttpError(409, 'not_pending', 'this request was already answered or is no longer pending');
    const hasResult = Object.prototype.hasOwnProperty.call(body, 'result');
    const hasError = Object.prototype.hasOwnProperty.call(body, 'error');
    if (hasResult === hasError) throw new HttpError(400, 'invalid_request', 'exactly one of result or error is required');
    if (hasResult && entry.method === 'session/request_permission') validatePermissionResult(entry.params, body.result);
    if (hasError && (typeof body.error?.code !== 'number' || typeof body.error?.message !== 'string')) {
      throw new HttpError(400, 'invalid_request', 'error must be { code: number, message: string }');
    }
    res.locals.method = `respond:${entry.method}`;
    try {
      if (hasResult) agent.respond(entry.agentId, body.result);
      else agent.respondError(entry.agentId, body.error);
    } catch (err) {
      // Keep the request pending so it can still be answered.
      throw new HttpError(503, 'agent_unavailable', err.message);
    }
    pendingAgentRequests.delete(key);
    hub.publish('agent_request_resolved', {
      id: entry.id,
      method: entry.method,
      sessionId: entry.params?.sessionId ?? null,
      result: hasResult ? body.result : undefined,
      error: hasError ? body.error : undefined,
      client: res.locals.client,
    });
    send(res, 200, { ok: true });
  }

  function evictOverTotalCap() {
    while (totalQueuedBytes > sseLimits.totalQueuedBytes) {
      let worst = null;
      let worstBytes = 0;
      for (const c of sseClients) {
        const b = c.pendingBytes();
        if (b > worstBytes) {
          worstBytes = b;
          worst = c;
        }
      }
      if (!worst) break;
      worst.drop();
    }
  }

  function handleEvents(req, res, url) {
    res.writeHead(200, {
      'content-type': 'text/event-stream; charset=utf-8',
      'cache-control': 'no-store',
      connection: 'keep-alive',
      'x-accel-buffering': 'no',
      'x-content-type-options': 'nosniff',
    });
    res.socket?.setNoDelay?.(true);
    res.socket?.setKeepAlive?.(true, 30_000);

    // Write with backpressure: once the socket is full, frames wait in a queue
    // until it drains. The initial replay is bounded by the replay buffer, so
    // it counts toward the total across clients but not toward a single
    // client's live cap. A client is dropped (and replays on reconnect) when
    // its live queue passes sseLimits.maxQueuedBytes, when the total across
    // clients passes sseLimits.totalQueuedBytes (dropping the largest queue
    // first), or when its full socket makes no progress for sseLimits.stallMs.
    const queue = [];
    let queuedBytes = 0;
    let queuedAllBytes = 0;
    let bufferedBytes = 0;
    let bufferedCounted = false;
    let blocked = false;
    let cleaned = false;
    let lastLength = 0;
    let lastProgressAt = Date.now();
    let unsubscribe = null;
    let heartbeat = null;
    const cleanup = () => {
      if (cleaned) return;
      cleaned = true;
      if (heartbeat) clearInterval(heartbeat);
      heartbeat = null;
      if (unsubscribe) unsubscribe();
      unsubscribe = null;
      sseClients.delete(client);
      totalQueuedBytes -= bufferedBytes + queuedAllBytes;
      bufferedBytes = 0;
      bufferedCounted = false;
      queuedBytes = 0;
      queuedAllBytes = 0;
      queue.length = 0;
    };
    const drop = () => {
      cleanup();
      res.destroy();
    };
    const client = {
      res,
      name: res.locals.client,
      pendingBytes: () => bufferedBytes + queuedAllBytes,
      drop,
    };
    const enforceCaps = () => {
      if (queuedBytes > sseLimits.maxQueuedBytes) {
        drop();
        return;
      }
      if (totalQueuedBytes > sseLimits.totalQueuedBytes) evictOverTotalCap();
    };
    const flush = () => {
      if (cleaned) return;
      totalQueuedBytes -= bufferedBytes;
      if (bufferedCounted) queuedBytes -= bufferedBytes;
      bufferedBytes = 0;
      bufferedCounted = false;
      blocked = false;
      lastProgressAt = Date.now(); // the socket drained: the phone is reading
      while (queue.length && !cleaned && !res.destroyed) {
        const item = queue.shift();
        if (!res.write(item.frame)) {
          blocked = true;
          lastLength = res.writableLength;
          lastProgressAt = Date.now();
          queuedAllBytes -= item.bytes;
          bufferedBytes = item.bytes;
          bufferedCounted = item.counted;
          return;
        }
        totalQueuedBytes -= item.bytes;
        queuedAllBytes -= item.bytes;
        if (item.counted) queuedBytes -= item.bytes;
      }
    };
    res.on('drain', flush);
    const write = (frame, counted = true) => {
      if (cleaned || res.writableEnded || res.destroyed) return;
      const bytes = Buffer.byteLength(frame);
      if (!blocked) {
        if (!res.write(frame)) {
          blocked = true;
          lastLength = res.writableLength;
          lastProgressAt = Date.now();
          bufferedBytes = bytes;
          bufferedCounted = counted;
          totalQueuedBytes += bytes;
          if (counted) queuedBytes += bytes;
          enforceCaps();
        }
        return;
      }
      queue.push({ frame, bytes, counted });
      // Replay frames count toward the total across phones, live frames toward both.
      totalQueuedBytes += bytes;
      queuedAllBytes += bytes;
      if (counted) queuedBytes += bytes;
      enforceCaps();
    };
    const checkStall = () => {
      const length = res.writableLength;
      if (!blocked || length < lastLength) lastProgressAt = Date.now();
      lastLength = length;
      if (blocked && Date.now() - lastProgressAt > sseLimits.stallMs) drop();
    };

    sseClients.add(client);
    req.on('close', cleanup);
    res.on('close', cleanup);

    const lastEventId = req.headers['last-event-id'] ?? url.searchParams.get('lastEventId');
    const { events, gap } = hub.replaySince(lastEventId);
    write(sseFrame({ retry: 3000, event: 'hello', data: JSON.stringify(info()) }));
    if (gap && !cleaned) write(sseFrame({ event: 'replay_gap', data: JSON.stringify(gap) }), false);
    for (const e of events) {
      if (cleaned || res.destroyed) break;
      write(sseFrame({ id: e.id, data: e.payload }), false);
    }
    if (cleaned || res.destroyed) return;
    unsubscribe = hub.subscribe((e) => write(sseFrame({ id: e.id, data: e.payload })));
    heartbeat = setInterval(() => {
      checkStall();
      write(': ping\n\n');
    }, sseLimits.heartbeatMs);
    heartbeat.unref?.();
  }

  async function route(req, res) {
    const started = Date.now();
    res.locals = { client: String(req.headers['x-agm-client'] ?? 'unknown').slice(0, 64) };
    let url;
    try {
      url = new URL(req.url, 'http://bridge.local');
    } catch {
      send(res, 400, { error: { code: 'invalid_request', message: 'invalid request target' } });
      return;
    }
    let status = 500;
    try {
      if (req.method === 'GET' && url.pathname === '/v1/health') {
        send(res, 200, { ok: true, protocolVersion: PROTOCOL_VERSION });
        status = 200;
        return;
      }
      if (!url.pathname.startsWith('/v1/')) throw new HttpError(404, 'not_found', 'not found');
      authenticate(req);
      if (req.method === 'GET' && url.pathname === '/v1/info') {
        send(res, 200, info());
      } else if (req.method === 'GET' && url.pathname === '/v1/events') {
        handleEvents(req, res, url);
      } else if (req.method === 'POST' && url.pathname === '/v1/rpc') {
        await handleRpc(req, res);
      } else if (req.method === 'POST' && url.pathname === '/v1/respond') {
        await handleRespond(req, res);
      } else {
        throw new HttpError(404, 'not_found', 'not found');
      }
      status = res.statusCode;
    } catch (err) {
      if (err instanceof HttpError) {
        status = err.status;
        // The rest of an oversized body is still on the wire; never reuse the socket.
        if (err.status === 413 && !res.headersSent) res.setHeader('connection', 'close');
        if (err.headers && !res.headersSent) {
          for (const [k, v] of Object.entries(err.headers)) res.setHeader(k, v);
        }
        send(res, err.status, { error: { code: err.code, message: err.message } });
        if (err.status === 413) res.on('finish', () => req.destroy());
      } else if (err instanceof RpcError) {
        status = statusForRpcError(err);
        send(res, status, { error: err.toJSON() });
      } else {
        log.error?.(`[http] ${err?.stack ?? err}`);
        status = 500;
        send(res, 500, { error: { code: 'internal', message: 'internal error' } });
      }
    } finally {
      if (url.pathname !== '/v1/health') {
        audit({
          ts: new Date().toISOString(),
          ip: clientAddr(req),
          client: res.locals.client,
          route: `${req.method} ${url.pathname}`,
          method: res.locals.method ?? null,
          status,
          ms: Date.now() - started,
        });
      }
    }
  }

  // route() handles its own errors; this is the last line of defence so that
  // no request can take the process down.
  const handler = (req, res) =>
    route(req, res).catch((err) => {
      log.error?.(`[http] ${err?.stack ?? err}`);
      if (!res.headersSent) send(res, 500, { error: { code: 'internal', message: 'internal error' } });
      else res.destroy();
    });
  const server = config.tls
    ? createHttpsServer({ cert: config.tls.cert, key: config.tls.key, minVersion: 'TLSv1.2' }, handler)
    : createHttpServer(handler);
  server.keepAliveTimeout = 65_000;
  server.headersTimeout = 66_000;

  return {
    hub,
    agent,
    policy,
    server,
    info,
    async start() {
      await new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(config.port, config.host, () => {
          server.off('error', reject);
          resolve();
        });
      });
      agent.start();
      return server.address();
    },
    async stop() {
      for (const c of sseClients) c.res.end();
      const closed = new Promise((resolve) => server.close(() => resolve()));
      // In-flight prompt turns hold their POST open; do not wait for them.
      server.closeAllConnections?.();
      await closed;
      await agent.stop();
    },
  };
}
