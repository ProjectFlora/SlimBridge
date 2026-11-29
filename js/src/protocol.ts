/**
 * Protocol rules for single messages (spec/protocol.md §3–§8 and §11).
 */

import { isErrorCode, type ErrorObject } from './errors.ts';

/** IDs: 1 to 64 visible ASCII characters (§7). JS `$` never matches before a trailing newline. */
const ID_PATTERN = /^[!-~]{1,64}$/;

/** Method and event names: two or more lowerCamelCase segments (§8). */
const NAME_PATTERN = /^[a-z][a-zA-Z0-9]*(?:\.[a-z][a-zA-Z0-9]*)+$/;

/** The longest method or event name (§8). */
export const MAX_NAME_LENGTH = 128;

/** The longest request ID (§7). */
export const MAX_ID_LENGTH = 64;

/** The module reserved for the protocol itself (§8). */
export const RESERVED_MODULE = 'slimbridge';

/** Whether `value` is a valid request ID (§7). */
export function isValidId(value: unknown): value is string {
  return typeof value === 'string' && ID_PATTERN.test(value);
}

/** Whether `value` is a valid method or event name (§8). */
export function isValidName(value: unknown): value is string {
  return typeof value === 'string' && value.length <= MAX_NAME_LENGTH && NAME_PATTERN.test(value);
}

/** Whether `name` belongs to the reserved `slimbridge` module (§8). */
export function isReservedName(name: string): boolean {
  return name.startsWith(`${RESERVED_MODULE}.`);
}

/** A JSON object: not `null`, not an array. */
export type JsonObject = Record<string, unknown>;

/** Whether `value` is a JSON object (as parsed from the wire): an object that is not `null` or an array. */
export function isJsonObject(value: unknown): value is JsonObject {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/**
 * Whether `value` is a plain object (an object literal or `Object.create(null)`).
 *
 * Used for values the application passes in, such as `params`: class
 * instances and objects such as `Date` can serialize to something other
 * than a JSON object.
 */
export function isPlainObject(value: unknown): value is JsonObject {
  if (typeof value !== 'object' || value === null) return false;
  const prototype: unknown = Object.getPrototypeOf(value);
  return prototype === Object.prototype || prototype === null;
}

function has(object: JsonObject, member: string): boolean {
  return Object.hasOwn(object, member);
}

/** A received message, classified by the rows of the §11 table. */
export type ClassifiedMessage =
  /** A valid request. */
  | { kind: 'request'; id: string; method: string; params: JsonObject | undefined }
  /** Has `method` and a valid `id`, but an invalid `method` or members of several kinds: answer -32600. */
  | { kind: 'invalidMessage'; id: string }
  /** Otherwise a valid request, but `params` is present and not an object: answer -32602. */
  | { kind: 'invalidParams'; id: string }
  /** Has `method` but a missing or invalid `id`: drop. */
  | { kind: 'requestWithoutId' }
  /** A valid success response. */
  | { kind: 'result'; id: string; result: unknown }
  /** A valid error response. */
  | { kind: 'error'; id: string; error: ErrorObject; hasData: boolean }
  /** A valid event. `data` is `undefined` when absent; see `hasData`. */
  | { kind: 'event'; event: string; data: unknown; hasData: boolean }
  /** Matches no kind and has no `method`: drop. */
  | { kind: 'invalid' };

/**
 * Classifies a received top-level object.
 *
 * The caller has already applied the earlier §11 rows (size, JSON validity,
 * duplicate members, top-level object). The rows that need state (method not
 * registered, response without an outstanding request, event without a
 * listener) are left to the caller.
 */
export function classifyMessage(message: JsonObject): ClassifiedMessage {
  if (has(message, 'method')) {
    const { id, method } = message;
    if (!isValidId(id)) return { kind: 'requestWithoutId' };
    const severalKinds = has(message, 'result') || has(message, 'error') || has(message, 'event');
    if (!isValidName(method) || severalKinds) return { kind: 'invalidMessage', id };
    if (has(message, 'params') && !isJsonObject(message['params'])) return { kind: 'invalidParams', id };
    const params = has(message, 'params') ? (message['params'] as JsonObject) : undefined;
    return { kind: 'request', id, method, params };
  }

  if (has(message, 'event')) {
    const { event } = message;
    const otherKind = has(message, 'id') || has(message, 'result') || has(message, 'error');
    if (!isValidName(event) || otherKind) return { kind: 'invalid' };
    const hasData = has(message, 'data');
    return { kind: 'event', event, data: hasData ? message['data'] : undefined, hasData };
  }

  const hasResult = has(message, 'result');
  const hasError = has(message, 'error');
  const { id } = message;
  if (hasResult === hasError || !isValidId(id)) return { kind: 'invalid' };
  if (hasResult) return { kind: 'result', id, result: message['result'] };

  const error = message['error'];
  if (!isJsonObject(error) || !isErrorCode(error['code']) || typeof error['message'] !== 'string') {
    return { kind: 'invalid' };
  }
  const hasData = has(error, 'data');
  const errorObject: ErrorObject = hasData
    ? { code: error['code'], message: error['message'], data: error['data'] }
    : { code: error['code'], message: error['message'] };
  return { kind: 'error', id, error: errorObject, hasData };
}
