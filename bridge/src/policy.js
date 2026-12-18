// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

/**
 * Request policy: which ACP methods a phone may call through the bridge, how
 * long each may run, and validation of security-relevant parameters.
 */

import { lstatSync, realpathSync } from 'node:fs';
import { basename, dirname, isAbsolute, join, relative, resolve, sep } from 'node:path';
import { RpcError, RpcErrorCode } from './jsonrpc.js';

/** kind: 'request' expects a response; 'notification' is fire-and-forget. */
export const METHODS = Object.freeze({
  initialize: { kind: 'cached' },
  authenticate: { kind: 'request', timeoutMs: 10 * 60_000 },
  logout: { kind: 'request', timeoutMs: 60_000 },
  'session/new': { kind: 'request', timeoutMs: 120_000, paths: true },
  'session/load': { kind: 'request', timeoutMs: 300_000, paths: true },
  'session/resume': { kind: 'request', timeoutMs: 120_000, paths: true },
  'session/fork': { kind: 'request', timeoutMs: 120_000, paths: true },
  'session/list': { kind: 'request', timeoutMs: 60_000 },
  'session/close': { kind: 'request', timeoutMs: 60_000 },
  // A prompt turn can legitimately run for hours (e.g. /goal), so no timeout.
  'session/prompt': { kind: 'request', timeoutMs: 0 },
  'session/set_mode': { kind: 'request', timeoutMs: 60_000 },
  'session/set_model': { kind: 'request', timeoutMs: 60_000 },
  'session/set_config_option': { kind: 'request', timeoutMs: 60_000 },
  'session/cancel': { kind: 'notification' },
});

/**
 * Resolves symlinks in `p`. For a path that does not exist yet, the deepest
 * existing ancestor is resolved and the rest is appended, so a symlink in the
 * middle of a not-yet-created path cannot point outside a workspace.
 *
 * Fails closed (throws) on null bytes, dangling symlinks, symlink loops, or
 * permission errors.
 */
export function canonical(p) {
  if (typeof p !== 'string' || p.includes('\0')) {
    throw new Error('path must be a string without null bytes');
  }
  let current = resolve(p);
  const rest = [];
  for (;;) {
    try {
      lstatSync(current);
    } catch (err) {
      if (err?.code === 'ENOENT') {
        const parent = dirname(current);
        if (parent === current) return join(current, ...rest);
        rest.unshift(basename(current));
        current = parent;
        continue;
      }
      throw err;
    }
    return join(realpathSync(current), ...rest);
  }
}

/** True when the already-resolved path `child` is `root` or inside it. */
function within(root, child) {
  const rel = relative(root, child);
  return rel === '' || (rel !== '..' && !rel.startsWith(`..${sep}`) && !isAbsolute(rel));
}

/** True when `child` is `root` or inside it (after resolving symlinks in both). */
export function isInside(root, child) {
  try {
    return within(canonical(root), canonical(child));
  } catch {
    return false;
  }
}

/**
 * True for "." or ".." path segments. They are refused because the agent
 * resolves them after symlinks ("ws/link/.." is the parent of the link's
 * target), while path normalization resolves them before.
 */
function hasDotSegments(p) {
  return p.split(/[\\/]+/).some((seg) => seg === '.' || seg === '..');
}

export class RequestPolicy {
  #roots;
  #allowStdioMcp;

  /**
   * @param {object} opts
   * @param {string[]} opts.workspaceRoots   Directories the phone may open sessions in.
   * @param {boolean} [opts.allowStdioMcp]   Allow phones to attach stdio MCP servers (runs commands on the desktop).
   */
  constructor({ workspaceRoots, allowStdioMcp = false }) {
    if (!workspaceRoots?.length) throw new Error('at least one workspace root is required');
    this.#roots = workspaceRoots.map((r) => canonical(r));
    this.#allowStdioMcp = allowStdioMcp;
  }

  get workspaceRoots() {
    return this.#roots.slice();
  }

  /** True when `p` is an absolute path inside one of the workspaces. */
  allowsPath(p) {
    if (typeof p !== 'string' || p.includes('\0') || !isAbsolute(p) || hasDotSegments(p)) return false;
    try {
      const resolved = canonical(p);
      // The roots were resolved once at startup; only the requested path is resolved here.
      return this.#roots.some((root) => within(root, resolved));
    } catch {
      return false;
    }
  }

  describe(method) {
    const spec = Object.hasOwn(METHODS, method) ? METHODS[method] : undefined;
    if (!spec) throw new RpcError(RpcErrorCode.METHOD_NOT_FOUND, `method not allowed through the bridge: ${method}`);
    return spec;
  }

  /** Validates params in place; throws RpcError(INVALID_PARAMS) on violation. */
  validate(method, params) {
    const spec = this.describe(method);
    if (params !== undefined && (params === null || typeof params !== 'object' || Array.isArray(params))) {
      throw new RpcError(RpcErrorCode.INVALID_PARAMS, 'params must be an object');
    }
    if (!spec.paths) return params ?? {};
    const p = params ?? {};
    const needsCwd = method === 'session/new' || method === 'session/load' || method === 'session/resume' || method === 'session/fork';
    // The agent receives the resolved path, so what it opens is exactly what was checked.
    if (needsCwd || p.cwd !== undefined) p.cwd = this.#checkPath(p.cwd, 'cwd');
    if (Object.hasOwn(p, 'additional_directories')) {
      throw new RpcError(RpcErrorCode.INVALID_PARAMS, 'use additionalDirectories instead of additional_directories');
    }
    if (Object.hasOwn(p, 'mcp_servers')) {
      throw new RpcError(RpcErrorCode.INVALID_PARAMS, 'use mcpServers instead of mcp_servers');
    }
    if (p.additionalDirectories !== undefined) {
      if (!Array.isArray(p.additionalDirectories)) {
        throw new RpcError(RpcErrorCode.INVALID_PARAMS, 'additionalDirectories must be an array');
      }
      p.additionalDirectories = p.additionalDirectories.map((d, i) => this.#checkPath(d, `additionalDirectories[${i}]`));
    }
    if (needsCwd && p.mcpServers === undefined) p.mcpServers = [];
    if (p.mcpServers !== undefined) {
      if (!Array.isArray(p.mcpServers)) throw new RpcError(RpcErrorCode.INVALID_PARAMS, 'mcpServers must be an array');
      for (const s of p.mcpServers) {
        if (!s || typeof s !== 'object' || Array.isArray(s)) {
          throw new RpcError(RpcErrorCode.INVALID_PARAMS, 'each mcpServers entry must be an object');
        }
        const isRemote = s.type === 'http' || s.type === 'sse';
        if (isRemote) {
          if (Object.hasOwn(s, 'command') || Object.hasOwn(s, 'args')) {
            throw new RpcError(RpcErrorCode.INVALID_PARAMS, 'remote MCP servers must not specify command or args');
          }
          let parsedUrl;
          try {
            parsedUrl = typeof s.url === 'string' ? new URL(s.url) : null;
          } catch {
            parsedUrl = null;
          }
          if (!parsedUrl || (parsedUrl.protocol !== 'http:' && parsedUrl.protocol !== 'https:')) {
            throw new RpcError(RpcErrorCode.INVALID_PARAMS, 'remote MCP server url must be an http(s) URL');
          }
        } else if (!this.#allowStdioMcp) {
          throw new RpcError(
            RpcErrorCode.INVALID_PARAMS,
            'stdio MCP servers from the phone are disabled; start the bridge with --allow-client-stdio-mcp to allow them',
          );
        }
      }
    }
    return p;
  }

  #checkPath(value, field) {
    if (typeof value !== 'string' || !isAbsolute(value)) {
      throw new RpcError(RpcErrorCode.INVALID_PARAMS, `${field} must be an absolute path`);
    }
    if (value.includes('\0')) {
      throw new RpcError(RpcErrorCode.INVALID_PARAMS, `${field} must not contain null bytes`);
    }
    if (hasDotSegments(value)) {
      throw new RpcError(RpcErrorCode.INVALID_PARAMS, `${field} must not contain "." or ".." segments`);
    }
    // Resolve once, check that value, and return that same value.
    let resolved;
    try {
      resolved = canonical(value);
    } catch (err) {
      throw new RpcError(RpcErrorCode.INVALID_PARAMS, `${field} could not be resolved (${err?.code ?? err?.message ?? 'invalid path'})`);
    }
    if (!this.#roots.some((root) => within(root, resolved))) {
      throw new RpcError(RpcErrorCode.INVALID_PARAMS, `${field} is outside the bridge's allowed workspaces`);
    }
    return resolved;
  }
}
