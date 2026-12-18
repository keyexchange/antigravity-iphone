// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

/**
 * Event hub: an append-only ring buffer of bridge events with fan-out to
 * Server-Sent Events subscribers and replay via `Last-Event-ID`.
 *
 * Event ids have the form `<epoch>:<seq>`. The epoch changes every time the
 * bridge starts, so a phone that reconnects to a restarted bridge learns that
 * its buffered position is gone and re-syncs its sessions with `session/load`.
 */

import { randomBytes } from 'node:crypto';

export class EventHub {
  #events = [];
  #bytes = 0;
  #seq = 0;
  #subscribers = new Set();
  #maxEvents;
  #maxBytes;
  #now;

  /**
   * @param {object} [opts]
   * @param {number} [opts.maxEvents] Max events kept for replay.
   * @param {number} [opts.maxBytes]  Max serialized bytes kept for replay.
   * @param {string} [opts.epoch]     Override epoch (tests).
   * @param {() => number} [opts.now] Clock (tests).
   */
  constructor({ maxEvents = 20_000, maxBytes = 64 * 1024 * 1024, epoch, now = Date.now } = {}) {
    this.#maxEvents = maxEvents;
    this.#maxBytes = maxBytes;
    this.#now = now;
    this.epoch = epoch ?? randomBytes(6).toString('base64url');
  }

  get lastSeq() {
    return this.#seq;
  }

  get oldestSeq() {
    return this.#events.length ? this.#events[0].seq : this.#seq + 1;
  }

  get subscriberCount() {
    return this.#subscribers.size;
  }

  /** Appends an event and pushes it to all live subscribers. */
  publish(kind, data) {
    const seq = ++this.#seq;
    const payload = JSON.stringify({ kind, ts: new Date(this.#now()).toISOString(), data });
    const event = { seq, id: `${this.epoch}:${seq}`, payload, bytes: Buffer.byteLength(payload) };
    this.#events.push(event);
    this.#bytes += event.bytes;
    while (this.#events.length > this.#maxEvents || (this.#bytes > this.#maxBytes && this.#events.length > 1)) {
      const dropped = this.#events.shift();
      this.#bytes -= dropped.bytes;
    }
    for (const sub of this.#subscribers) sub(event);
    return event;
  }

  /**
   * Returns the events a reconnecting client missed.
   * @param {string|undefined|null} lastEventId
   * @returns {{ events: object[], gap: null | { reason: string } }}
   */
  replaySince(lastEventId) {
    if (!lastEventId) return { events: [], gap: null };
    const m = /^([A-Za-z0-9_-]+):(\d+)$/.exec(String(lastEventId));
    if (!m) return { events: [], gap: { reason: 'invalid_last_event_id' } };
    const [, epoch, seqStr] = m;
    if (epoch !== this.epoch) return { events: [], gap: { reason: 'bridge_restarted' } };
    const seq = Number(seqStr);
    if (seq > this.#seq) return { events: [], gap: { reason: 'invalid_last_event_id' } };
    if (seq < this.oldestSeq - 1) {
      return { events: this.#events.slice(), gap: { reason: 'buffer_overflow' } };
    }
    return { events: this.#events.filter((e) => e.seq > seq), gap: null };
  }

  /** Registers a subscriber; returns an unsubscribe function. */
  subscribe(fn) {
    this.#subscribers.add(fn);
    return () => this.#subscribers.delete(fn);
  }
}

/** Formats one SSE frame. `data` must not contain raw newlines (JSON is safe). */
export function sseFrame({ id, event, data, retry }) {
  let out = '';
  if (retry !== undefined) out += `retry: ${retry}\n`;
  if (id !== undefined) out += `id: ${id}\n`;
  if (event !== undefined) out += `event: ${event}\n`;
  for (const line of String(data).split('\n')) out += `data: ${line}\n`;
  return out + '\n';
}
