// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

/**
 * Bearer-token authentication, token storage, and brute-force throttling.
 */

import { createHash, randomBytes, timingSafeEqual } from 'node:crypto';
import { chmodSync, closeSync, constants, lstatSync, mkdirSync, openSync, readFileSync, renameSync, unlinkSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

/** Default directory for bridge state (token, audit log). */
export function defaultStateDir(env = process.env) {
  const base = env.XDG_CONFIG_HOME || join(homedir(), '.config');
  return join(base, 'agm-bridge');
}

export function generateToken() {
  return randomBytes(32).toString('base64url');
}

/**
 * Loads the pairing token from `path`, creating it (mode 0600) if missing.
 * Refuses to use a token file that other users can read.
 */
export function loadOrCreateToken(path) {
  let st = null;
  try {
    st = lstatSync(path);
  } catch (err) {
    if (err?.code !== 'ENOENT') throw err;
  }
  if (st) {
    if (st.isSymbolicLink() || !st.isFile()) {
      throw new Error(`token file ${path} must be a regular file`);
    }
    const mode = st.mode & 0o777;
    if (mode & 0o077) {
      throw new Error(`token file ${path} has permissions ${mode.toString(8)}; run: chmod 600 "${path}"`);
    }
    const token = readFileSync(path, 'utf8').trim();
    if (token.length < 32) throw new Error(`token file ${path} is too short; rotate it with: agm-bridge token rotate`);
    return token;
  }
  return writeToken(path, generateToken());
}

export function writeToken(path, token) {
  const dir = dirname(path);
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const tmp = join(dir, `.token-${process.pid}-${randomBytes(8).toString('hex')}`);
  const flags = constants.O_WRONLY | constants.O_CREAT | constants.O_EXCL | (constants.O_NOFOLLOW ?? 0);
  const fd = openSync(tmp, flags, 0o600);
  let closed = false;
  try {
    writeFileSync(fd, token + '\n', 'utf8');
    closeSync(fd);
    closed = true;
    chmodSync(tmp, 0o600);
    renameSync(tmp, path);
  } catch (err) {
    if (!closed) {
      try {
        closeSync(fd);
      } catch {
        /* already closed */
      }
    }
    try {
      unlinkSync(tmp);
    } catch {
      /* ignore cleanup error */
    }
    throw err;
  }
  return token;
}

function digest(s) {
  return createHash('sha256').update(String(s), 'utf8').digest();
}

/** Constant-time token comparison (hashing first equalizes lengths). */
export function tokensEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string' || !a || !b) return false;
  return timingSafeEqual(digest(a), digest(b));
}

/** Extracts the bearer token from an `Authorization` header. */
export function bearerFrom(header) {
  if (typeof header !== 'string') return null;
  const m = /^Bearer\s+(\S+)\s*$/i.exec(header);
  return m ? m[1] : null;
}

/**
 * Tracks failed authentication attempts per client address and locks the
 * address out after too many failures inside a sliding window.
 */
export class AuthThrottle {
  #failures = new Map();
  #maxFailures;
  #windowMs;
  #lockoutMs;
  #now;

  constructor({ maxFailures = 10, windowMs = 5 * 60_000, lockoutMs = 5 * 60_000, now = Date.now } = {}) {
    this.#maxFailures = maxFailures;
    this.#windowMs = windowMs;
    this.#lockoutMs = lockoutMs;
    this.#now = now;
  }

  /** Returns remaining lockout in ms (0 when the address may try). */
  lockedFor(addr) {
    const rec = this.#failures.get(addr);
    if (!rec?.lockedUntil) return 0;
    const left = rec.lockedUntil - this.#now();
    if (left <= 0) {
      this.#failures.delete(addr);
      return 0;
    }
    return left;
  }

  recordFailure(addr) {
    const now = this.#now();
    const rec = this.#failures.get(addr) ?? { times: [], lockedUntil: 0 };
    rec.times = rec.times.filter((t) => now - t < this.#windowMs);
    rec.times.push(now);
    if (rec.times.length >= this.#maxFailures) rec.lockedUntil = now + this.#lockoutMs;
    this.#failures.set(addr, rec);
    // Bound memory under a spray of addresses.
    if (this.#failures.size > 10_000) {
      const first = this.#failures.keys().next().value;
      this.#failures.delete(first);
    }
  }

  recordSuccess(addr) {
    this.#failures.delete(addr);
  }
}
