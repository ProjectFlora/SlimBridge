/**
 * The handshake messages (spec/protocol.md §13.3): pure checks and builders,
 * used by the bridge core.
 */

import { isJsonObject } from './protocol.ts';

/** The request the JS side sends to start the handshake. */
export const HELLO_METHOD = 'slimbridge.hello';

/** The event the native side sends when it can receive a hello. */
export const READY_EVENT = 'slimbridge.ready';

/** The largest protocol version (§13.3). */
const MAX_VERSION = 2_147_483_647;

function isVersion(value: unknown): value is number {
  return Number.isInteger(value) && (value as number) >= 1 && (value as number) <= MAX_VERSION;
}

/**
 * Whether `value` is a list of protocol versions (§13.3): a non-empty array of
 * unique integers from 1 to 2147483647.
 */
export function isVersionList(value: unknown): value is number[] {
  if (!Array.isArray(value) || value.length === 0) return false;
  const seen = new Set<number>();
  for (const item of value as unknown[]) {
    if (!isVersion(item) || seen.has(item)) return false;
    seen.add(item);
  }
  return true;
}

/** The JSON text of a `slimbridge.hello` request offering `versions`. */
export function helloRequestText(id: string, versions: readonly number[]): string {
  return JSON.stringify({ id, method: HELLO_METHOD, params: { versions: [...versions] } });
}

/**
 * Reads a hello result (§13.3, §13.5): an object whose `version` is one of the
 * `offered` versions. Unknown members are ignored.
 *
 * @returns the chosen version, or `undefined` when the result does not follow §13.3
 */
export function parseHelloResult(result: unknown, offered: readonly number[]): { version: number } | undefined {
  if (!isJsonObject(result)) return undefined;
  const version = result['version'];
  if (!isVersion(version) || !offered.includes(version)) return undefined;
  return { version };
}
