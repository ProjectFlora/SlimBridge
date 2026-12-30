/**
 * The bridge core: calls, events, JS handlers, and request correlation over a
 * message-only transport (spec/protocol.md).
 */

import { channelOf, nextRequestNumber } from './channels.ts';
import { BridgeError, ErrorCode, toErrorObject, type ErrorObject } from './errors.ts';
import { HELLO_METHOD, helloRequestText, isVersionList, parseHelloResult, READY_EVENT } from './handshake.ts';
import { countNestingDepth, exceedsUtf8Limit, MAX_DEPTH, parseMessageText, utf8ByteLength } from './json.ts';
import { classifyMessage, isJsonObject, type JsonObject } from './protocol.ts';
import { abortedError, checkName, isValidTimeout, MAX_TIMEOUT, readCallOptions, toJsonText, toParamsText } from './validate.ts';
import { PROTOCOL_VERSIONS } from './version.ts';

// The host environment's timer functions. The package build (tsconfig.build.json)
// has no ambient types, so the functions are declared here, with an opaque
// handle type: the environment (a page, or Node in tests) provides them at
// run time, and each environment's handle type differs.
declare function setTimeout(handler: () => void, timeout?: number): unknown;
declare function clearTimeout(handle: unknown): void;

/**
 * Carries the JSON text of messages between the page and the native side.
 *
 * A transport only moves strings; the bridge builds and checks every message.
 * Each call of `send` and each delivery to the listener carries exactly one
 * message (spec §2).
 */
export interface Transport {
  /**
   * Sends one message to the native side. May throw if the message cannot be sent.
   *
   * A transport whose platform can answer a message directly (such as a
   * WKWebView handler registered with reply) returns a thenable for that
   * answer. It resolves with the JSON text of one message, which the bridge
   * handles like a message received through `onMessage`, or with `null` or
   * `undefined` when there is no reply. When it rejects, a call waiting for
   * the answer to this message rejects with the same error. Any other return
   * value (such as the result of `queue.push(message)`) means no reply.
   */
  send(message: string): unknown;
  /**
   * Starts delivering messages from the native side to `listener`.
   *
   * @returns a function that stops the delivery
   */
  onMessage(listener: (message: string) => void): () => void;
}

/** What a {@link Diagnostic} reports. */
export type DiagnosticKind =
  /** A received message is not valid JSON (or not a string). */
  | 'parseError'
  /** A received message has duplicate member names in some object. */
  | 'duplicateMember'
  /** A received message's top-level value is not an object. */
  | 'notAnObject'
  /** A received message is over the size limit. */
  | 'messageTooLarge'
  /** A received message nests deeper than the depth limit (spec §10). */
  | 'tooDeep'
  /** A received request has a missing or invalid `id`, so it cannot be answered. */
  | 'missingId'
  /** A received message matches no message kind. */
  | 'invalidMessage'
  /** A received response matches no outstanding request (unknown, already answered, or cancelled). */
  | 'unknownResponse'
  /** An event listener threw. */
  | 'listenerError'
  /** A JS method handler threw something other than a `BridgeError`, or returned a result that is not JSON. */
  | 'handlerError'
  /** A response was over the size limit or the depth limit, and was replaced with -32003 (spec §10.1). */
  | 'responseTooLarge'
  /** An event the page emitted is over the size limit or the depth limit, and was not sent (-32003). */
  | 'eventTooLarge'
  /** The transport threw while sending a response, a hello, or a queued event. */
  | 'deliveryError'
  /** A transport's reply to a sent message failed, and no call was waiting for it. */
  | 'replyError'
  /**
   * The native side answered a hello with an error other than -32005, with a
   * result that does not follow spec §13.3, or with -32005 but without a valid
   * `error.data.versions`. `code` is the error's code, if there is one.
   */
  | 'handshakeError'
  /**
   * An event was not sent because the bridge is `unavailable` (-32004) or
   * `incompatible` (-32005); see `code`. Also reported when the pre-handshake
   * queue is full and the event does not fit (spec §13.6); that drop carries no
   * code.
   */
  | 'eventDropped'
  /** An application event arrived before the handshake completed, and was dropped (-32004). */
  | 'receivedBeforeHandshake';

/** A protocol problem, reported locally to `onDiagnostic` and never sent to the other side. */
export interface Diagnostic {
  /** What happened, as a {@link DiagnosticKind}. */
  kind: DiagnosticKind;
  /** A human-readable description. */
  message: string;
  /** The reserved error code that matches the problem, if there is one (such as -32700). */
  code?: number;
  /** The thrown value, for `listenerError`, `handlerError`, `deliveryError`, and `replyError`. */
  error?: unknown;
}

/** Options for {@link createBridge}. */
export interface BridgeOptions {
  /** How messages reach the native side. */
  transport: Transport;
  /**
   * The prefix of the IDs of requests this bridge sends (spec §7). Default `"js-"`.
   * At most 48 visible ASCII characters, so every ID stays within 64.
   *
   * The number after the prefix comes from a counter per transport (for a
   * built-in transport, per native channel) that is never reset and is shared
   * by every copy of the library in the page: a bridge created after an
   * earlier one closed continues its numbering, so a late response to the
   * earlier bridge cannot settle a call of the new one.
   */
  idPrefix?: string;
  /**
   * The size limit in UTF-8 bytes for messages in both directions (spec §10).
   * Default and minimum 1 MiB (1,048,576). Configure the native side with the same limit.
   */
  maxMessageSize?: number;
  /**
   * How long the handshake waits for the native side, in milliseconds (spec
   * §13.5). Default {@link DEFAULT_HANDSHAKE_TIMEOUT} (10 seconds). When it
   * ends without a hello result, the bridge becomes `unavailable`. Must be a
   * finite number greater than 0 and at most 2147483647.
   */
  handshakeTimeout?: number;
  /** Receives protocol problems, such as malformed messages. Exceptions it throws are ignored. */
  onDiagnostic?: (diagnostic: Diagnostic) => void;
}

/**
 * Receives an event's payload. `data` is `undefined` when the event carries no
 * payload, and `null` when the payload is `null`.
 */
export type EventListener = (data: unknown) => void;

/**
 * Runs a JS method that the native side calls. `params` is `{}` when the
 * request has none. The return value (or the value of a returned Promise) is
 * the result; `undefined` is sent as `null`. Throw a `BridgeError` to answer
 * with that error; anything else thrown is answered with -32603 (Internal
 * error), without its details.
 */
export type MethodHandler = (params: JsonObject) => unknown;

/**
 * A cancellation signal: the minimal shape of an `AbortSignal`, such as the
 * `signal` property of an `AbortController`. It is structural on purpose, so
 * that a signal from another realm (such as an iframe) is accepted as well.
 */
export interface AbortSignalLike {
  /** Whether the signal has been aborted. */
  readonly aborted: boolean;
  /** Calls the listener when the signal aborts, as the DOM's `AbortSignal` does. */
  addEventListener(type: 'abort', listener: () => void, options?: { once?: boolean }): void;
  /** Removes a listener added with `addEventListener`. */
  removeEventListener(type: 'abort', listener: () => void): void;
}

/** Options for {@link Bridge.call}. */
export interface CallOptions {
  /**
   * How long to wait for the response, in milliseconds.
   *
   * The default is {@link DEFAULT_TIMEOUT} (30 seconds, spec §9.3). `0`
   * disables the timeout: the call waits until its response arrives, the
   * signal aborts, or the bridge is closed. Must be a finite number from 0
   * to 2147483647 (a page would clamp a larger delay to 1 millisecond).
   */
  timeout?: number;
  /**
   * Cancels the call when it aborts: the promise rejects with -32002
   * (Cancelled). Pass the `signal` property of an `AbortController`.
   */
  signal?: AbortSignalLike;
}

/**
 * The state of the handshake on the JS side (spec §13.5).
 *
 * - `connecting`: waiting for a hello result; calls and events are queued
 * - `connected`: the handshake is complete; messages are sent
 * - `unavailable`: no native side answered within the handshake wait, or it
 *   refused the handshake; calls reject with -32004 and events are dropped.
 *   A `slimbridge.ready` from the native side starts a new handshake
 * - `incompatible`: the two sides have no protocol version in common; calls
 *   reject with -32005 and events are dropped, for the life of the bridge
 */
export type BridgeState = 'connecting' | 'connected' | 'unavailable' | 'incompatible';

/** A bridge between the page and the native side. Create one with {@link createBridge}. */
export interface Bridge {
  /**
   * Calls a native method and resolves with its result.
   *
   * Before the handshake completes, the call waits in the queue and is sent
   * once the bridge is `connected`; its timeout runs from when it was made.
   *
   * Rejects with a `BridgeError` for an error response, for a request over
   * the size limit or the depth limit (-32003), when the call's timeout ends
   * (-32001), when its `signal` aborts (-32002), when the bridge is closed
   * (-32002), when the bridge is or becomes `unavailable` (-32004), and when
   * it is or becomes `incompatible` (-32005).
   * Rejects with a `TypeError` for an invalid method name, `params` that are
   * not a JSON object, or a `signal` that is not an AbortSignal, with a
   * `RangeError` for a `timeout` outside 0 to 2147483647 milliseconds, and
   * with the transport's error if it cannot send.
   *
   * A call waits for its response until it arrives, its timeout ends, or its
   * signal aborts. The default timeout is {@link DEFAULT_TIMEOUT} (30
   * seconds, spec §9.3); `options.timeout` overrides it per call in
   * milliseconds, and `0` disables it. When the timeout ends or the signal
   * aborts, the request stops being outstanding and a response that arrives
   * later is dropped and reported as `unknownResponse` — it can never settle
   * another call, because a call's id is never reused (spec §7).
   *
   * @param method a method name such as `camera.takePhoto`
   * @param params named parameters: an object that serializes to a JSON object
   * @param options {@link CallOptions}: the per-call timeout and the signal
   */
  call<T = unknown>(method: string, params?: object, options?: CallOptions): Promise<T>;

  /**
   * Listens for an event from the native side. Adding the same listener for
   * the same event again has no effect.
   *
   * @returns a function that removes the listener. It removes only this
   *   registration: after the listener is removed and added again, calling an
   *   earlier function has no effect.
   */
  on(event: string, listener: EventListener): () => void;

  /**
   * Registers a JS method that the native side can call. One handler per method.
   *
   * @returns a function that unregisters the handler. It removes only this
   *   registration: after the handler is unregistered and registered again,
   *   calling an earlier function has no effect.
   */
  handle(method: string, handler: MethodHandler): () => void;

  /**
   * Sends an event to the native side. Omit `data` (or pass `undefined`) to
   * send no payload.
   *
   * Before the handshake completes, the event waits in the queue and is sent
   * once the bridge is `connected`. While the bridge is `unavailable` or
   * `incompatible`, the event is dropped and reported as `eventDropped`.
   *
   * Throws a `BridgeError` if the event is over the size limit or the depth
   * limit (-32003) or the bridge is closed (-32002), and a `TypeError` for an
   * invalid name or `data` that is not JSON.
   */
  emit(event: string, data?: unknown): void;

  /**
   * Stops the bridge: stops listening to the transport, rejects outstanding
   * and queued calls with -32002 (Cancelled), drops queued events, and
   * removes every listener and handler. `state` keeps its last value.
   * Calling it again has no effect.
   */
  close(): void;

  /** Whether `close()` was called. */
  readonly closed: boolean;

  /** The state of the handshake (spec §13.5). */
  readonly state: BridgeState;

  /**
   * Listens for changes of {@link state}. The listener is called after each
   * change, with the new state.
   *
   * @returns a function that removes the listener. It removes only this
   *   registration.
   */
  onStateChange(listener: (state: BridgeState) => void): () => void;

  /**
   * Resolves once the bridge is `connected` (at once if it already is).
   *
   * Rejects with a `BridgeError`: -32004 when the bridge is or becomes
   * `unavailable`, -32005 when it is or becomes `incompatible`, and -32002
   * when it is or gets closed. After `unavailable`, a later call waits again
   * once a `slimbridge.ready` has started a new handshake.
   */
  whenConnected(): Promise<void>;

  /** The protocol version chosen by the handshake, once `connected`. */
  readonly protocolVersion: number | undefined;

  /**
   * The versions the native side supports, from a well-formed -32005 answer
   * to the hello (frozen), or `undefined`.
   */
  readonly nativeVersions: readonly number[] | undefined;
}

/** The minimum and default size limit: 1 MiB (spec §10). */
export const DEFAULT_MAX_MESSAGE_SIZE = 1_048_576;

/** The default call timeout: 30 seconds, in milliseconds (spec §9.3). */
export const DEFAULT_TIMEOUT = 30_000;

/** The default handshake wait: 10 seconds, in milliseconds (spec §13.5). */
export const DEFAULT_HANDSHAKE_TIMEOUT = 10_000;

const MAX_ID_PREFIX_LENGTH = 48;
const ID_PREFIX_PATTERN = /^[!-~]*$/;

/** The default pre-handshake queue size bound: 16 MiB (spec §13.6). */
const QUEUE_SIZE_LIMIT = 16 * 1024 * 1024;

interface PendingCall {
  resolve: (result: unknown) => void;
  reject: (error: unknown) => void;
  /** The armed timeout, or `undefined` when the call cannot time out. */
  timer: unknown;
  /** Detaches the abort listener, or `undefined` when the call watches no signal. */
  detachAbort: (() => void) | undefined;
}

/**
 * A call or event waiting for `connected`. A call is `settingUp` while `call()`
 * still watches its signal: it and everything behind it wait until that ends.
 * `bytes` is the message's UTF-8 size, counted against the queue bound (§13.6).
 */
type QueuedMessage =
  | { kind: 'call'; id: string; text: string; bytes: number; entry: PendingCall; settingUp: boolean }
  | { kind: 'event'; event: string; text: string; bytes: number };

/**
 * @internal Test-only seam: maps each bridge to a function that reads its
 * current pre-handshake queue byte total (spec §13.6). `createBridge` populates
 * it; the package index does not re-export it, so it is not part of the public
 * API. The package's own tests use it to check that the total goes down when
 * queued messages leave the queue (flush, timeout, cancellation, page gone).
 */
export const testQueuedBytes = new WeakMap<Bridge, () => number>();

/** Creates a bridge that sends and receives messages through `options.transport`. */
export function createBridge(options: BridgeOptions): Bridge {
  return createBridgeWithQueueLimit(options, undefined);
}

/**
 * @internal Test-only seam: creates a bridge whose pre-handshake queue bound
 * (spec §13.6) is `queueLimitBytes` — the spec bound when it is `undefined` —
 * so that tests and the conformance runner can fill a small queue. Not part of
 * the public API: the package index does not re-export it, and the shipped
 * `createBridge`, npm or shim, always uses the spec bound. The shim exposes it
 * as `SlimBridge.__createBridgeForTesting`.
 */
export function createBridgeForTesting(options: BridgeOptions, queueLimitBytes?: number): Bridge {
  if (queueLimitBytes !== undefined && (!Number.isSafeInteger(queueLimitBytes) || queueLimitBytes <= 0)) {
    throw new RangeError(`queueLimitBytes must be a positive safe integer, got ${String(queueLimitBytes)}`);
  }
  return createBridgeWithQueueLimit(options, queueLimitBytes);
}

function createBridgeWithQueueLimit(options: BridgeOptions, queueLimit: number | undefined): Bridge {
  const { transport, onDiagnostic } = options;
  const idPrefix = options.idPrefix ?? 'js-';
  const maxMessageSize = options.maxMessageSize ?? DEFAULT_MAX_MESSAGE_SIZE;

  if (typeof idPrefix !== 'string' || idPrefix.length > MAX_ID_PREFIX_LENGTH || !ID_PREFIX_PATTERN.test(idPrefix)) {
    throw new TypeError(`idPrefix must be at most ${MAX_ID_PREFIX_LENGTH} visible ASCII characters (U+0021 to U+007E)`);
  }
  if (!Number.isSafeInteger(maxMessageSize) || maxMessageSize < DEFAULT_MAX_MESSAGE_SIZE) {
    throw new RangeError(`maxMessageSize must be an integer of at least ${DEFAULT_MAX_MESSAGE_SIZE} bytes`);
  }
  const handshakeTimeout = options.handshakeTimeout ?? DEFAULT_HANDSHAKE_TIMEOUT;
  if (!isValidTimeout(handshakeTimeout) || handshakeTimeout === 0) {
    throw new RangeError(
      `handshakeTimeout must be a finite number of milliseconds greater than 0 and at most ${MAX_TIMEOUT}, got ${String(handshakeTimeout)}`,
    );
  }
  // The pre-handshake queue size bound (spec §13.6): the larger of 16 MiB and
  // the message size limit, so a message within the size limit always fits in an
  // empty queue. The bound is not configurable through the public API: only the
  // test-only createBridgeForTesting reaches this function with another bound.
  const queueSizeLimit = queueLimit ?? Math.max(QUEUE_SIZE_LIMIT, maxMessageSize);

  let closed = false;
  /** Sent requests waiting for their response. */
  const pending = new Map<string, PendingCall>();

  // ---- Handshake state (spec §13) ----
  let state: BridgeState = 'connecting';
  let version: number | undefined;
  let nativeVersions: readonly number[] | undefined;
  /** The error that calls get while `unavailable` or `incompatible`. */
  let refusal: { code: number; message: string } | undefined;
  /** The IDs of hellos sent and not answered yet. They never time out (§13.5). */
  const hellos = new Set<string>();
  /** The handshake wait, while `connecting`. */
  let waitTimer: unknown = undefined;
  /**
   * Whether a state transition is being settled: `fail()` reporting its
   * failure, or `handleReady()` announcing `connecting`. Handshake messages
   * that hooks or listeners deliver meanwhile wait in `deferred`, so every
   * waiter and state listener sees the transition before any later one. Any
   * message received after a deferred one waits behind it (see `receive`).
   */
  let settling = false;
  /** Whether `deferred` is being handled, after the transition that deferred them settled. */
  let draining = false;
  const deferred: (() => void)[] = [];
  /** Calls and events made before `connected`, in order (§13.6). */
  let queue: QueuedMessage[] = [];
  /** The total UTF-8 size of the messages in `queue`, in bytes (§13.6). */
  let queuedBytes = 0;
  /**
   * Whether a queue-overflow drop is being reported (§13.6). A diagnostics
   * hook that forwards every diagnostic to the page as an event would
   * otherwise reenter without end: the forwarded event meets the same full
   * queue and is dropped with another report. As with the delivery refusal
   * on the other adapters, the drop made while an overflow report runs is not
   * reported again.
   */
  let reportingQueueOverflow = false;
  /** The queued calls that have not timed out, been aborted, or been sent. */
  const queuedCalls = new Map<string, PendingCall>();
  /** Whether the queue is being sent: later messages join the queue so they keep their place. */
  let flushing = false;
  /**
   * Whether `connected` is still to be announced: the queue stopped at a call
   * still setting up its signal, and listeners run only once it is sent (§13.6).
   */
  let announcePending = false;
  /** Whether a new call or event must join the queue rather than be sent now (§13.6). */
  function mustQueue(): boolean {
    return state !== 'connected' || flushing || queue.length > 0;
  }
  const stateListeners = new Set<{ listener: (state: BridgeState) => void }>();
  const connectWaiters: { resolve: () => void; reject: (error: unknown) => void }[] = [];
  // Each registration gets its own token object, so a cleanup function removes
  // only the registration it was returned for, never a later one of the same function.
  const listeners = new Map<string, Map<EventListener, object>>();
  const handlers = new Map<string, { handler: MethodHandler }>();

  function report(diagnostic: Diagnostic): void {
    if (!onDiagnostic) return;
    try {
      onDiagnostic(diagnostic);
    } catch {
      // A failing diagnostics hook must not affect message handling.
    }
  }

  /**
   * Reports the drop of `event` because the pre-handshake queue is full (§13.6).
   * The drop of a message the diagnostics hook made while an overflow report
   * runs is not reported: the hook's event meets the same full queue, and
   * reporting its drop too would reenter without end, as with the delivery
   * refusal on the other adapters.
   */
  function reportQueueOverflow(event: string): void {
    if (reportingQueueOverflow) return;
    reportingQueueOverflow = true;
    try {
      report({
        kind: 'eventDropped',
        message: `Dropped the event ${event}: the pre-handshake queue is full`,
      });
    } finally {
      reportingQueueOverflow = false;
    }
  }

  function closedError(): BridgeError {
    return new BridgeError(ErrorCode.Cancelled, 'Cancelled: the bridge is closed');
  }

  function timeoutError(timeout: number): BridgeError {
    return new BridgeError(ErrorCode.Timeout, `Timeout: no response within ${timeout} ms`);
  }

  /** The error for a call that cannot be sent, while `unavailable` or `incompatible`. */
  function refusedError(): BridgeError {
    const { code, message } = refusal ?? { code: ErrorCode.NotConnected, message: 'Not connected' };
    return new BridgeError(code, message);
  }

  /** Whether the call `entry` is still waiting, sent or queued. */
  function isOutstanding(id: string, entry: PendingCall): boolean {
    return pending.get(id) === entry || queuedCalls.get(id) === entry;
  }

  /** Ends the call `entry` without settling it: it stops being outstanding, and its timer and abort listener go. */
  function forget(id: string, entry: PendingCall): void {
    if (pending.get(id) === entry) pending.delete(id);
    if (queuedCalls.get(id) === entry) {
      queuedCalls.delete(id);
      // Drop its queue record too, so a forgotten call holds no memory while it waits.
      const index = queue.findIndex((item) => item.kind === 'call' && item.entry === entry);
      if (index >= 0) {
        const [removed] = queue.splice(index, 1);
        if (removed !== undefined) queuedBytes -= removed.bytes;
      }
    }
    release(entry);
  }

  /** Clears the timer and detaches the abort listener of the call `entry`. */
  function release(entry: PendingCall): void {
    if (entry.timer !== undefined) clearTimeout(entry.timer);
    entry.detachAbort?.();
  }

  // ---- Sending ----------------------------------------------------------

  function errorResponseText(id: string, error: ErrorObject): string {
    const text = toJsonText({ id, error });
    if (text !== undefined) return text;
    // The error's data cannot be serialized: answer without it.
    return JSON.stringify({ id, error: { code: error.code, message: error.message } });
  }

  function internalErrorText(id: string): string {
    return errorResponseText(id, { code: ErrorCode.InternalError, message: 'Internal error' });
  }

  /** The -32003 answer that replaces a response over a limit, after reporting it (spec §10.1). */
  function tooLargeText(id: string, problem: string): string {
    // A closed bridge sends no response, so there is nothing to report.
    if (!closed) report({ kind: 'responseTooLarge', code: ErrorCode.MessageTooLarge, message: `Replaced a response: ${problem}` });
    return errorResponseText(id, { code: ErrorCode.MessageTooLarge, message: `Message too large: ${problem}` });
  }

  /** Builds the response to send, applying the size and depth rules of spec §10.1. */
  function responseText(id: string, outcome: { result: unknown } | { error: ErrorObject }): string {
    if ('error' in outcome) {
      const text = errorResponseText(id, outcome.error);
      if (countNestingDepth(text) > MAX_DEPTH) {
        return tooLargeText(id, `the error response nests deeper than the limit of ${MAX_DEPTH} levels`);
      }
      if (!exceedsUtf8Limit(text, maxMessageSize)) return text;
      return tooLargeText(id, `the error response exceeds ${maxMessageSize} bytes`);
    }
    const resultText = toJsonText(outcome.result === undefined ? null : outcome.result);
    if (resultText === undefined) {
      report({ kind: 'handlerError', message: 'A handler returned a result that cannot be serialized as JSON' });
      return internalErrorText(id);
    }
    const text = `{"id":${JSON.stringify(id)},"result":${resultText}}`;
    if (countNestingDepth(text) > MAX_DEPTH) {
      return tooLargeText(id, `the result nests deeper than the limit of ${MAX_DEPTH} levels`);
    }
    if (!exceedsUtf8Limit(text, maxMessageSize)) return text;
    return tooLargeText(id, `the result exceeds ${maxMessageSize} bytes`);
  }

  function sendResponse(text: string): void {
    if (closed) return;
    try {
      transmit(text);
    } catch (error) {
      report({ kind: 'deliveryError', message: 'The transport failed to send a response', error });
    }
  }

  function respondWithError(id: string, code: number, message: string): void {
    sendResponse(responseText(id, { error: { code, message } }));
  }

  // ---- Receiving --------------------------------------------------------

  async function runHandler(id: string, handler: MethodHandler, params: JsonObject): Promise<void> {
    let outcome: { result: unknown } | { error: ErrorObject };
    try {
      outcome = { result: await handler(params) };
    } catch (error) {
      if (error instanceof BridgeError) {
        outcome = { error: toErrorObject(error) };
      } else {
        report({ kind: 'handlerError', message: 'A handler threw an error', error });
        outcome = { error: { code: ErrorCode.InternalError, message: 'Internal error' } };
      }
    }
    sendResponse(responseText(id, outcome));
  }

  function deliverEvent(event: string, data: unknown): void {
    const registered = listeners.get(event);
    if (!registered) return; // No listener: drop silently (spec §6).
    for (const listener of [...registered.keys()]) {
      // A listener may close the bridge; the rest of the snapshot must not run then.
      if (closed) return;
      try {
        listener(data);
      } catch (error) {
        report({ kind: 'listenerError', message: `A listener for ${event} threw an error`, error });
      }
    }
  }

  function settle(id: string, outcome: { result: unknown } | { error: ErrorObject; hasData: boolean }): void {
    const call = pending.get(id);
    if (!call) {
      // Includes a response to a request that timed out or was aborted.
      report({ kind: 'unknownResponse', message: `Dropped a response that matches no outstanding request: ${id}` });
      return;
    }
    forget(id, call);
    if ('result' in outcome) {
      call.resolve(outcome.result);
    } else {
      const { code, message, data } = outcome.error;
      call.reject(new BridgeError(code, message, outcome.hasData ? { data } : undefined));
    }
  }

  /** Handles one received message by the rows of the spec §11 table, in order. */
  function handleMessage(text: unknown): void {
    if (typeof text !== 'string') {
      report({ kind: 'parseError', code: ErrorCode.ParseError, message: 'Dropped a message that is not a string' });
      return;
    }
    if (exceedsUtf8Limit(text, maxMessageSize)) {
      report({
        kind: 'messageTooLarge',
        code: ErrorCode.MessageTooLarge,
        message: `Dropped a message over the size limit of ${maxMessageSize} bytes`,
      });
      return;
    }
    if (countNestingDepth(text) > MAX_DEPTH) {
      report({
        kind: 'tooDeep',
        message: `Dropped a message nested deeper than the limit of ${MAX_DEPTH} levels`,
      });
      return;
    }
    const parsed = parseMessageText(text);
    if (parsed.kind === 'invalidJson') {
      report({ kind: 'parseError', code: ErrorCode.ParseError, message: 'Dropped a message that is not valid JSON' });
      return;
    }
    if (parsed.kind === 'duplicateMember') {
      report({ kind: 'duplicateMember', message: `Dropped a message with a duplicate member name: ${parsed.name}` });
      return;
    }
    if (!isJsonObject(parsed.value)) {
      report({ kind: 'notAnObject', message: 'Dropped a message whose top-level value is not an object' });
      return;
    }

    const message = classifyMessage(parsed.value);
    switch (message.kind) {
      case 'invalidMessage':
        respondWithError(message.id, ErrorCode.InvalidMessage, 'Invalid message: not a valid request');
        return;
      case 'invalidParams':
        respondWithError(message.id, ErrorCode.InvalidParams, 'Invalid params: params must be an object');
        return;
      case 'missingId':
        report({ kind: 'missingId', message: 'Dropped a request with a missing or invalid id' });
        return;
      case 'request': {
        // Only the JS side sends hellos (§13.3), in every state.
        if (message.method === HELLO_METHOD) {
          respondWithError(message.id, ErrorCode.MethodNotFound, `Method not found: ${message.method}`);
          return;
        }
        // Checked before the handler lookup, so the answer tells nothing about
        // which methods exist (§13.7).
        if (state !== 'connected') {
          respondWithError(message.id, ErrorCode.NotConnected, 'Not connected: the handshake is not complete');
          return;
        }
        // Other slimbridge.* methods can have no handler, so they get -32601 here.
        const handler = handlers.get(message.method)?.handler;
        if (!handler) {
          respondWithError(message.id, ErrorCode.MethodNotFound, `Method not found: ${message.method}`);
          return;
        }
        runHandler(message.id, handler, message.params ?? {}).catch((error: unknown) => {
          report({ kind: 'handlerError', message: 'Failed to answer a request', error });
        });
        return;
      }
      case 'invalid':
        report({ kind: 'invalidMessage', message: 'Dropped a message that matches no message kind' });
        return;
      case 'result':
      case 'error': {
        const { id } = message;
        const outcome =
          message.kind === 'result'
            ? { result: message.result }
            : { error: message.error, hasData: message.hasData };
        if (hellos.has(id)) {
          // Answered meanwhile (a duplicate), it is handled like any other unknown response.
          afterSettling(() => (hellos.has(id) ? handleHelloResponse(id, outcome) : settle(id, outcome)));
        } else settle(id, outcome);
        return;
      }
      case 'event':
        if (message.event === READY_EVENT) {
          afterSettling(handleReady);
          return;
        }
        if (state !== 'connected') {
          report({
            kind: 'receivedBeforeHandshake',
            code: ErrorCode.NotConnected,
            message: `Dropped the event ${message.event}: the handshake is not complete`,
          });
          return;
        }
        // Other slimbridge.* events can have no listener, so they are dropped silently.
        deliverEvent(message.event, message.data);
        return;
    }
  }

  // ---- Handshake (spec §13) ---------------------------------------------

  /** Runs a handshake transition now, or once the transition being settled is (see `settling`). */
  function afterSettling(transition: () => void): void {
    if (settling) deferred.push(transition);
    else transition();
  }

  /**
   * Runs `settle` with handshake messages deferred (see `settling`), then
   * handles the deferred ones in arrival order. Nested in another settlement,
   * it leaves them to the outer one.
   */
  function settleTransition(settle: () => void): void {
    if (settling) {
      settle();
      return;
    }
    settling = true;
    try {
      settle();
    } finally {
      settling = false;
    }
    // In arrival order; a later failure settles before the rest are handled.
    // Messages received meanwhile, from listeners or from inside `send`, wait
    // behind the remaining ones (see `receive`).
    const outerDraining = draining;
    draining = true;
    try {
      while (deferred.length > 0) {
        const transition = deferred.shift() as () => void;
        // Dropped if a hook or listener closed the bridge.
        if (closed) continue;
        try {
          transition();
        } catch (error) {
          report({ kind: 'invalidMessage', message: 'Dropped a message that could not be handled', error });
        }
      }
    } finally {
      draining = outerDraining;
    }
  }

  /** Sends a hello with the next request ID (§13.4). */
  function sendHello(): void {
    const id = `${idPrefix}${nextRequestNumber(channel)}`;
    hellos.add(id);
    try {
      transmit(helloRequestText(id, PROTOCOL_VERSIONS));
    } catch (error) {
      // Not sent: a later slimbridge.ready sends a new hello.
      hellos.delete(id);
      report({ kind: 'deliveryError', message: 'The transport failed to send the handshake hello', error });
    }
  }

  function startWait(): void {
    waitTimer = setTimeout(() => {
      waitTimer = undefined;
      if (closed || state !== 'connecting') return;
      fail('unavailable', ErrorCode.NotConnected, 'Not connected: no native side answered the handshake');
    }, handshakeTimeout);
  }

  function stopWait(): void {
    if (waitTimer === undefined) return;
    clearTimeout(waitTimer);
    waitTimer = undefined;
  }

  function handleReady(): void {
    if (state === 'connecting') {
      sendHello();
    } else if (state === 'unavailable') {
      state = 'connecting';
      refusal = undefined;
      startWait();
      // Notify before sending: a transport may deliver the hello result from
      // inside `send`, and listeners must see `connecting` before `connected`.
      // A listener may also deliver the result of an earlier hello; it is
      // handled once every listener has seen `connecting`.
      settleTransition(notifyState);
      // A listener, or a deferred message, may have closed the bridge or connected it.
      if (!closed && state === 'connecting') sendHello();
    }
    // Ignored while `connected` or `incompatible` (§13.5).
  }

  function handleHelloResponse(id: string, outcome: { result: unknown } | { error: ErrorObject }): void {
    hellos.delete(id);
    if (state === 'connected' || state === 'incompatible') return; // Ignored (§13.5).

    if ('result' in outcome) {
      const parsed = parseHelloResult(outcome.result, PROTOCOL_VERSIONS);
      if (parsed !== undefined) {
        connect(parsed.version);
        return;
      }
      fail('incompatible', ErrorCode.UnsupportedProtocolVersion, 'Unsupported protocol version: no version in common', {
        kind: 'handshakeError',
        code: ErrorCode.UnsupportedProtocolVersion,
        message: 'The native side answered the hello with a result that is not an object with an offered version',
      });
      return;
    }

    const { code, data } = outcome.error;
    if (code === ErrorCode.UnsupportedProtocolVersion) {
      // A mismatch is recognized by its code alone (§13.5).
      const versions = isJsonObject(data) ? data['versions'] : undefined;
      const valid = isVersionList(versions);
      if (valid) nativeVersions = Object.freeze([...versions]);
      fail(
        'incompatible',
        code,
        'Unsupported protocol version: no version in common',
        valid
          ? undefined
          : {
              kind: 'handshakeError',
              code,
              message: 'The native side refused the hello with -32005 but without a valid error.data.versions',
            },
      );
      return;
    }

    const diagnostic: Diagnostic = {
      kind: 'handshakeError',
      code,
      message: `The native side answered the hello with error ${code}`,
    };
    if (state === 'connecting') {
      fail('unavailable', ErrorCode.NotConnected, 'Not connected: the native side refused the handshake', diagnostic);
    } else {
      report(diagnostic);
    }
  }

  function connect(chosen: number): void {
    state = 'connected';
    version = chosen;
    refusal = undefined;
    stopWait();
    // The queue goes first, before anything else the bridge sends (§13.6),
    // and before listeners run, since they may make calls of their own.
    announcePending = true;
    drainQueue();
  }

  /**
   * Sends the queue, then announces `connected` if that is still to be done
   * and the queue is empty. A call still setting up its signal stops the
   * queue; the end of its setup drains it again.
   */
  function drainQueue(): void {
    flushQueue();
    if (!announcePending || queue.length > 0 || closed || state !== 'connected') return;
    announcePending = false;
    notifyState();
  }

  /**
   * Enters `unavailable` or `incompatible`, and empties the queue (§13.5).
   * `diagnostic` is reported only once the new state is committed and the
   * queue is taken, so a hook that reenters the bridge (a second hello
   * result, a call, or `close()`) sees the failed state, and nothing queued
   * can be sent. A hello result or `slimbridge.ready` that a hook or state
   * listener delivers is handled only after the failure's waiters and
   * listeners are settled, so it cannot replace the failed state midway.
   */
  function fail(next: 'unavailable' | 'incompatible', code: number, message: string, diagnostic?: Diagnostic): void {
    state = next;
    refusal = { code, message };
    stopWait();
    const dropped = queue;
    queue = [];
    queuedBytes = 0;
    settleTransition(() => {
      if (diagnostic !== undefined) report(diagnostic);
      for (const item of dropped) {
        if (item.kind === 'call') {
          if (queuedCalls.get(item.id) !== item.entry) continue; // Timed out, aborted, or rejected by close().
          forget(item.id, item.entry);
          item.entry.reject(new BridgeError(code, message));
        } else if (!closed) {
          reportDroppedEvent(item.event, code);
        }
      }
      notifyState();
    });
  }

  function reportDroppedEvent(event: string, code: number): void {
    report({
      kind: 'eventDropped',
      code,
      message: `Dropped the event ${event}: the bridge is ${code === ErrorCode.UnsupportedProtocolVersion ? 'incompatible' : 'unavailable'}`,
    });
  }

  /** Sends the queue, in order (§13.6). Messages queued meanwhile are sent after it. */
  function flushQueue(): void {
    flushing = true;
    try {
      while (queue.length > 0 && !closed) {
        const item = queue[0] as QueuedMessage;
        // A call still setting up its signal is sent once that ends; nothing passes it.
        if (item.kind === 'call' && item.settingUp) break;
        queue.shift();
        queuedBytes -= item.bytes;
        if (item.kind === 'event') {
          try {
            transmit(item.text);
          } catch (error) {
            report({ kind: 'deliveryError', message: `The transport failed to send the queued event ${item.event}`, error });
          }
          continue;
        }
        const { id, entry, text } = item;
        if (queuedCalls.get(id) !== entry) continue; // Timed out or aborted while queued: never sent.
        queuedCalls.delete(id);
        pending.set(id, entry);
        try {
          transmit(text, id);
        } catch (error) {
          if (pending.get(id) !== entry) continue;
          forget(id, entry);
          entry.reject(error);
        }
      }
    } finally {
      flushing = false;
    }
  }

  /** Settles `whenConnected()` waiters, then calls the state listeners. */
  function notifyState(): void {
    const current = state;
    if (current !== 'connecting') {
      const waiters = connectWaiters.splice(0);
      for (const waiter of waiters) {
        if (current === 'connected') waiter.resolve();
        else waiter.reject(refusedError());
      }
    }
    for (const registration of [...stateListeners]) {
      // A listener may close the bridge, or change the state again.
      if (closed || state !== current) return;
      if (!stateListeners.has(registration)) continue;
      try {
        registration.listener(current);
      } catch (error) {
        report({ kind: 'listenerError', message: 'A state listener threw an error', error });
      }
    }
  }

  /** Handles a message from the transport, through `onMessage` or as a reply. */
  function receive(text: unknown): void {
    if (closed) return;
    if (early !== undefined) {
      early.push(text);
      return;
    }
    route(text);
  }

  /** Handles a message now, or queues it behind the deferred messages. */
  function route(text: unknown): void {
    if (closed) return;
    // Once a handshake message waits in `deferred`, every later message waits
    // behind it until `deferred` is empty, so messages are handled in receive
    // order (§13.7).
    if ((settling || draining) && deferred.length > 0) {
      // Handled directly once dequeued: waiting again would put it behind later ones.
      deferred.push(() => handleReceived(text));
      return;
    }
    handleReceived(text);
  }

  /** Handles a message from the transport now. */
  function handleReceived(text: unknown): void {
    if (closed) return;
    try {
      handleMessage(text);
    } catch (error) {
      // Not expected; a bad message must never stop later messages (spec §11).
      report({ kind: 'invalidMessage', message: 'Dropped a message that could not be handled', error });
    }
  }

  /**
   * Sends `text` and handles the transport's reply, if it returns one.
   * Throws what `transport.send` throws.
   *
   * @param callId the ID of the call that `text` requests, so that a failed
   *   reply can reject the call if it is still waiting
   */
  function transmit(text: string, callId?: string): void {
    const reply: unknown = transport.send(text);
    if (reply === undefined || reply === null) return;
    const onFailure = (error: unknown): void => {
      if (closed) return;
      const call = callId === undefined ? undefined : pending.get(callId);
      if (call && callId !== undefined) {
        // A failed reply ends the call like any other path: no timer and no
        // abort listener may outlive it.
        forget(callId, call);
        call.reject(error);
        return;
      }
      report({ kind: 'replyError', message: 'The transport failed to deliver a reply', error });
    };
    let then: unknown;
    try {
      then = (reply as { then?: unknown }).then;
    } catch (error) {
      onFailure(error);
      return;
    }
    if (typeof then !== 'function') return; // Not a thenable: there is no reply.
    // Call the `then` read above, once, with the reply as its receiver: reading
    // it again could give a different value. Like Promise.resolve, call it in
    // a later job, and follow the value it resolves with if that is a thenable.
    Promise.resolve()
      .then(
        () =>
          new Promise<unknown>((resolve, reject) => {
            // Reflect.apply, not then.call: a callable may have its own `call` property.
            Reflect.apply(then, reply, [resolve, reject]);
          }),
      )
      .then((message) => {
        if (message === undefined || message === null) return;
        receive(message);
      }, onFailure);
  }

  /**
   * Messages a transport delivers from inside `onMessage`, such as a buffered
   * `slimbridge.ready`. They arrive before the bridge is set up, so they are
   * handled in arrival order once the first hello is sent.
   */
  let early: unknown[] | undefined = [];
  const stopListening = transport.onMessage(receive);
  // Request numbers are counted per channel and page, not per bridge, because
  // spec §7 forbids reusing an ID for the lifetime of the page, and a page can
  // close a bridge and create another on the same channel.
  const channel = channelOf(transport);

  // ---- Public API -------------------------------------------------------

  const bridge: Bridge = {
    call<T = unknown>(method: string, params?: object, options?: CallOptions): Promise<T> {
      // Every check below throws, and the catch at the end turns the throw
      // into the rejection: nothing may escape `call()` synchronously.
      try {
        if (closed) throw closedError();
        checkName(method, 'method');

        // Options are read before params, so an aborted signal rejects the
        // call before any params getter or toJSON() hook runs.
        const { timeout, signal } = readCallOptions(options, DEFAULT_TIMEOUT);
        const paramsText = toParamsText(params);
        // A getter or toJSON() hook may also have aborted the signal before the
        // listener below was attached, so its abort event cannot be observed.
        // A throwing `aborted` getter rejects the call.
        if (signal?.aborted) throw abortedError();
        // Reading the options or the params runs getters and toJSON() hooks, which
        // may have closed the bridge in the meantime.
        if (closed) throw closedError();

        const id = `${idPrefix}${nextRequestNumber(channel)}`;
        const head = `{"id":${JSON.stringify(id)},"method":${JSON.stringify(method)}`;
        const text = paramsText === undefined ? `${head}}` : `${head},"params":${paramsText}}`;
        if (exceedsUtf8Limit(text, maxMessageSize)) {
          throw new BridgeError(ErrorCode.MessageTooLarge, `Message too large: the request exceeds ${maxMessageSize} bytes`);
        }
        if (countNestingDepth(text) > MAX_DEPTH) {
          throw new BridgeError(ErrorCode.MessageTooLarge, `Message too large: the request nests deeper than the limit of ${MAX_DEPTH} levels`);
        }

        // The handshake decides whether the call is sent now, queued, or refused (§13.5, §13.6).
        if (state === 'unavailable' || state === 'incompatible') throw refusedError();

        return new Promise<T>((resolve, reject) => {
          // The queue bound (spec §13.6): a call that does not fit rejects
          // locally with -32004 and is never sent, so nothing is registered and
          // no timer or abort listener is armed for it.
          const queueing = mustQueue();
          const bytes = queueing ? utf8ByteLength(text) : 0;
          if (queueing && queuedBytes + bytes > queueSizeLimit) {
            reject(new BridgeError(ErrorCode.NotConnected, 'Not connected: the pre-handshake queue is full'));
            return;
          }
          const entry: PendingCall = {
            resolve: resolve as (result: unknown) => void,
            reject,
            timer: undefined,
            detachAbort: undefined,
          };
          // Queued until `connected`, and behind any queue still being sent.
          // While its signal is set up below, the queue does not send it: setup
          // may deliver the hello result, and an aborted call must never be sent.
          const record: QueuedMessage | undefined = queueing
            ? { kind: 'call', id, text, bytes, entry, settingUp: signal !== undefined }
            : undefined;
          if (record !== undefined) {
            queuedCalls.set(id, entry);
            queuedBytes += bytes;
            queue.push(record);
          } else {
            pending.set(id, entry);
          }
          /** Ends the call before it was sent or settled, and rejects it with `error`. */
          const abandon = (error: unknown): void => {
            forget(id, entry);
            reject(error);
          };
          // The timeout runs from now, even while the call is queued (§9.3).
          if (timeout > 0) {
            entry.timer = setTimeout(() => {
              if (!isOutstanding(id, entry)) return; // The response arrived first.
              entry.timer = undefined;
              forget(id, entry);
              entry.reject(timeoutError(timeout));
            }, timeout);
          }
          /** Watches the signal; returns once the call is settled or safe to send. */
          const watch = (watched: AbortSignalLike): void => {
            const onAbort = (): void => {
              if (!isOutstanding(id, entry)) return; // Settled first.
              // A once listener: it has removed itself, so only the timer needs clearing.
              entry.detachAbort = undefined;
              forget(id, entry);
              entry.reject(abortedError());
            };
            // Detaching is best effort: a structural signal's
            // removeEventListener may throw, and that must not stop this call
            // or a later one from settling with its real outcome.
            const detach = (): void => {
              try {
                watched.removeEventListener('abort', onAbort);
              } catch {
                // The listener may stay attached; the call is settled either way.
              }
            };
            // Set up cleanup before calling into the signal: registration may
            // throw, and it may synchronously close the bridge (close() detaches
            // the listener it finds on the entry).
            entry.detachAbort = detach;
            try {
              watched.addEventListener('abort', onAbort, { once: true });
            } catch (error) {
              abandon(error); // Also rolls back any registration that did succeed.
              return;
            }
            // Registration may have closed the bridge; close() has already
            // rejected this call, so its request must not be sent. close() ran
            // detach before the listener existed, and a wrapper may register the
            // listener after calling it, so detach once registration is done.
            if (!isOutstanding(id, entry)) {
              detach();
              return;
            }
            // Registration may also have aborted the signal: a wrapper that
            // aborts its underlying controller just before forwarding
            // `addEventListener` fires the abort event before the listener
            // exists, so `onAbort` never runs and the entry is still outstanding.
            // Re-read `aborted` before sending; a throwing getter cannot have
            // settled the call, so it rejects it and cleans up instead.
            let reAborted: boolean;
            try {
              reAborted = watched.aborted;
            } catch (error) {
              abandon(error);
              return;
            }
            // The `aborted` getter may have side effects of its own: it may
            // call close() or fire the abort listener, settling the call,
            // while still returning false. Re-check the entry; a settled call
            // must not send, so detach and return.
            if (!isOutstanding(id, entry)) {
              detach();
              return;
            }
            if (reAborted) {
              abandon(abortedError());
              return;
            }
          };
          if (signal !== undefined) watch(signal);
          if (record !== undefined) {
            // A queued call is sent by the queue, once the bridge is `connected`.
            // Setup is over: release it, and send the queue if it waited for it.
            record.settingUp = false;
            if (state === 'connected' && !flushing && !closed) drainQueue();
            return;
          }
          if (pending.get(id) !== entry) return;
          try {
            transmit(text, id);
          } catch (error) {
            abandon(error);
          }
        });
      } catch (error) {
        return Promise.reject(error);
      }
    },

    on(event: string, listener: EventListener): () => void {
      checkName(event, 'event');
      if (typeof listener !== 'function') throw new TypeError('listener must be a function');
      if (closed) return () => {};
      let registered = listeners.get(event);
      if (!registered) {
        registered = new Map();
        listeners.set(event, registered);
      }
      // Adding a listener that is already registered keeps its registration
      // (re-setting an existing key keeps its place in the delivery order).
      const token = registered.get(listener) ?? {};
      registered.set(listener, token);
      return () => {
        const current = listeners.get(event);
        if (!current || current.get(listener) !== token) return;
        current.delete(listener);
        if (current.size === 0) listeners.delete(event);
      };
    },

    handle(method: string, handler: MethodHandler): () => void {
      checkName(method, 'method');
      if (typeof handler !== 'function') throw new TypeError('handler must be a function');
      if (closed) return () => {};
      if (handlers.has(method)) throw new Error(`A handler is already registered for ${method}`);
      const registration = { handler };
      handlers.set(method, registration);
      return () => {
        if (handlers.get(method) === registration) handlers.delete(method);
      };
    },

    emit(event: string, data?: unknown): void {
      if (closed) throw closedError();
      checkName(event, 'event');
      let text: string;
      if (data === undefined) {
        text = `{"event":${JSON.stringify(event)}}`;
      } else {
        const dataText = toJsonText(data);
        if (dataText === undefined) throw new TypeError('data cannot be serialized as JSON');
        // A getter or toJSON() hook may have closed the bridge during serialization.
        if (closed) throw closedError();
        text = `{"event":${JSON.stringify(event)},"data":${dataText}}`;
      }
      if (exceedsUtf8Limit(text, maxMessageSize)) {
        report({
          kind: 'eventTooLarge',
          code: ErrorCode.MessageTooLarge,
          message: `Did not send the event ${event}: it exceeds ${maxMessageSize} bytes`,
        });
        throw new BridgeError(ErrorCode.MessageTooLarge, `Message too large: the event exceeds ${maxMessageSize} bytes`);
      }
      if (countNestingDepth(text) > MAX_DEPTH) {
        report({
          kind: 'eventTooLarge',
          code: ErrorCode.MessageTooLarge,
          message: `Did not send the event ${event}: it nests deeper than the limit of ${MAX_DEPTH} levels`,
        });
        throw new BridgeError(ErrorCode.MessageTooLarge, `Message too large: the event nests deeper than the limit of ${MAX_DEPTH} levels`);
      }
      if (state === 'unavailable' || state === 'incompatible') {
        reportDroppedEvent(event, refusedError().code);
        return;
      }
      // Queued until `connected`, and behind any queue still being sent (§13.6).
      if (mustQueue()) {
        const bytes = utf8ByteLength(text);
        if (queuedBytes + bytes > queueSizeLimit) {
          // The queue is full: the event is dropped and reported, and never sent (§13.6).
          reportQueueOverflow(event);
          return;
        }
        queuedBytes += bytes;
        queue.push({ kind: 'event', event, text, bytes });
        return;
      }
      transmit(text);
    },

    close(): void {
      if (closed) return;
      closed = true;
      try {
        stopListening();
      } catch {
        // The bridge is closed either way.
      }
      stopWait();
      hellos.clear();
      deferred.length = 0;
      // Queued calls are rejected with the sent ones; queued events are dropped.
      const calls = [...pending.values(), ...queuedCalls.values()];
      pending.clear();
      queuedCalls.clear();
      queue = [];
      queuedBytes = 0;
      listeners.clear();
      handlers.clear();
      stateListeners.clear();
      const waiters = connectWaiters.splice(0);
      for (const call of calls) {
        // Nothing may outlive the bridge: no timer, no abort listener.
        release(call);
        call.reject(closedError());
      }
      for (const waiter of waiters) waiter.reject(closedError());
    },

    get closed(): boolean {
      return closed;
    },

    get state(): BridgeState {
      return state;
    },

    onStateChange(listener: (state: BridgeState) => void): () => void {
      if (typeof listener !== 'function') throw new TypeError('listener must be a function');
      if (closed) return () => {};
      // Each registration is its own object, so the returned function removes only it.
      const registration = { listener };
      stateListeners.add(registration);
      return () => {
        stateListeners.delete(registration);
      };
    },

    whenConnected(): Promise<void> {
      if (closed) return Promise.reject(closedError());
      if (state === 'connected') return Promise.resolve();
      if (state !== 'connecting') return Promise.reject(refusedError());
      return new Promise<void>((resolve, reject) => {
        connectWaiters.push({ resolve, reject });
      });
    },

    get protocolVersion(): number | undefined {
      return version;
    },

    get nativeVersions(): readonly number[] | undefined {
      return nativeVersions;
    },
  };

  // Start the handshake (§13.4). The Transport interface has no "can send"
  // signal, so the bridge sends the first hello as soon as it exists.
  startWait();
  sendHello();
  // Buffering stays on while the buffer drains, so that a message delivered
  // while one is handled, such as a reply that `send()` delivers to a hello
  // sent for a buffered ready, waits behind the messages already buffered
  // (§13.7).
  const received = early;
  while (received.length > 0) route(received.shift());
  early = undefined;
  // @internal Test-only seam (spec §13.6): lets the package's tests read the
  // queue byte total. Not re-exported from the package index.
  testQueuedBytes.set(bridge, () => queuedBytes);
  return bridge;
}
