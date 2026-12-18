// Copyright 2026 KeyExchange
// SPDX-License-Identifier: Apache-2.0

import { readFileSync } from 'node:fs';

const pkg = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'));

/** Bridge version, read from package.json so there is one source of truth. */
export const BRIDGE_VERSION = pkg.version;

/** Version of the bridge HTTP protocol (see docs/PROTOCOL.md). */
export const PROTOCOL_VERSION = 1;

/** ACP protocol version the bridge speaks to the agent. */
export const ACP_PROTOCOL_VERSION = 1;
