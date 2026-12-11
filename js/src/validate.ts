/**
 * Argument checks shared by the bridge from `createBridge` and the shim's
 * no-transport bridge, so that both reject the same invalid arguments with
 * the same errors.
 */

import type { AbortSignalLike } from './bridge.ts';
import { BridgeError, ErrorCode } from './errors.ts';
import { isReservedName, isValidName } from './protocol.ts';

/**
 * The largest timeout a page can schedule, in milliseconds: a browser clamps
 * a `setTimeout` delay above 2^31-1 to 1 millisecond.
 */
export const MAX_TIMEOUT = 2_147_483_647;

/** Whether `value` is a valid `CallOptions.timeout`: finite, 0 to 2^31-1 ms. */
export function isValidTimeout(value: unknown): value is number {
  return typeof value === 'number' && Number.isFinite(value) && value >= 0 && value <= MAX_TIMEOUT;
}

function isAbortSignalLike(value: unknown): value is AbortSignalLike {
  if (typeof value !== 'object' || value === null) return false;
  const { aborted, addEventListener, removeEventListener } = value as Partial<AbortSignalLike>;
  return (
    typeof aborted === 'boolean' &&
    typeof addEventListener === 'function' &&
    typeof removeEventListener === 'function'
  );
}

/** Throws a `TypeError` unless `name` is a valid method or event name outside the reserved module (spec §8). */
export function checkName(name: unknown, what: 'method' | 'event'): asserts name is string {
  if (!isValidName(name)) {
    throw new TypeError(`Invalid ${what} name: ${String(name)} (expected lowerCamelCase segments such as module.member)`);
  }
  if (isReservedName(name)) {
    throw new TypeError(`The ${what} name ${name} is in the reserved slimbridge module`);
  }
}

/** Serializes `value` as JSON, or returns undefined if it has no JSON form. */
export function toJsonText(value: unknown): string | undefined {
  try {
    return JSON.stringify(value) as string | undefined;
  } catch {
    return undefined;
  }
}

/** The error for a call whose abort signal has fired. */
export function abortedError(): BridgeError {
  return new BridgeError(ErrorCode.Cancelled, 'Cancelled: the request was aborted');
}

/**
 * Validates the `options` of a call and returns the values it uses: `timeout`
 * (`defaultTimeout` when not given) and `signal`. Throws a `TypeError` or
 * `RangeError` for an invalid option, and the -32002 error of
 * {@link abortedError} when the signal is already aborted.
 *
 * Each option property is read once: a getter may return a different value on
 * a later read, or throw. The call uses only the returned values, so
 * validation and the call agree on them.
 */
export function readCallOptions(
  options: unknown,
  defaultTimeout: number,
): { timeout: number; signal: AbortSignalLike | undefined } {
  let timeout = defaultTimeout;
  let signal: AbortSignalLike | undefined;
  if (options === undefined) return { timeout, signal };
  if (typeof options !== 'object' || options === null) throw new TypeError('options must be an object');
  const rawTimeout = (options as { timeout?: unknown }).timeout;
  if (rawTimeout !== undefined) {
    if (!isValidTimeout(rawTimeout)) {
      throw new RangeError(`timeout must be a finite number of milliseconds from 0 to ${MAX_TIMEOUT}, got ${String(rawTimeout)}`);
    }
    timeout = rawTimeout;
  }
  const rawSignal = (options as { signal?: unknown }).signal;
  if (rawSignal !== undefined) {
    if (!isAbortSignalLike(rawSignal)) {
      throw new TypeError('signal must be an AbortSignal, such as the signal of an AbortController');
    }
    signal = rawSignal;
    if (signal.aborted) throw abortedError();
  }
  return { timeout, signal };
}

/**
 * Serializes the `params` of a call, or returns undefined when none are
 * given. Throws a `TypeError` unless they serialize to a JSON object.
 */
export function toParamsText(params: unknown): string | undefined {
  if (params === undefined) return undefined;
  const text = typeof params === 'object' && params !== null && !Array.isArray(params) ? toJsonText(params) : undefined;
  if (text === undefined || !text.startsWith('{')) {
    throw new TypeError('params must be an object that serializes to a JSON object');
  }
  return text;
}
