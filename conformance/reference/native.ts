/**
 * The reference native side for the conformance suite: the native half of
 * spec/protocol.md for one page, with the native test API of
 * conformance/README.md registered.
 *
 * It runs in Node against the runner page loaded in `node:vm` (see
 * harness.ts), so that the suite itself is tested without a WebView. It
 * reuses the wire helpers of the JS package (duplicate member names, ID and
 * name rules), and implements everything else on its own.
 *
 * `faults` breaks one behavior at a time, so that tests can check that the
 * matching cases fail.
 */

import { exceedsUtf8Limit, parseMessageText } from '../../js/src/json.ts';
import { classifyMessage, isJsonObject, isValidName, type JsonObject } from '../../js/src/protocol.ts';

/** The spec §10 minimum limits, which every native configuration uses (conformance/README.md). */
export const MAX_MESSAGE_SIZE = 1_048_576;
export const MAX_NESTING_DEPTH = 512;

/** The implementation name in the report. */
export const IMPLEMENTATION_NAME = 'SlimBridge Node reference native side';

/**
 * A deliberate bug, for the tests that check that a broken native side fails
 * the matching cases.
 */
export type Fault =
  /** `conformance.echo` without params answers `null` instead of `{}`. */
  | 'echoWithoutEmptyParams'
  /** `conformance.echo` with params sends its response twice. */
  | 'duplicateEchoResponse'
  /** `conformance.fail` drops `data` from the error. */
  | 'errorDropsData'
  /** `conformance.emit` answers before it sends the event. */
  | 'emitAfterResponse'
  /** Events from the page are not recorded for `conformance.events`. */
  | 'eventsNotRecorded'
  /** `conformance.callJs` calls the JS method without its params. */
  | 'callJsDropsParams'
  /** The next call to the page reuses the ID of a call that timed out. */
  | 'reusesTimedOutId'
  /** The queue goes out right after the hello result, without a ping (spec §13.4, "Connection check"). */
  | 'skipsConnectionCheck';

export const FAULTS: readonly Fault[] = [
  'echoWithoutEmptyParams',
  'duplicateEchoResponse',
  'errorDropsData',
  'emitAfterResponse',
  'eventsNotRecorded',
  'callJsDropsParams',
  'reusesTimedOutId',
  'skipsConnectionCheck',
];

/**
 * Whether the page is known to be connected (spec §13.4, "Connection check").
 * It decides only whether application messages go out.
 */
type Connection = 'unchecked' | 'checking' | 'confirmed' | 'failed';

/** How often a page that answers -32004 is asked to start its handshake again (spec §13.4). */
const MAX_CHECK_RETRIES = 3;

export interface ReferenceNativeOptions {
  /** Delivers the JSON text of one message to the page. */
  send: (text: string) => void;
  /** The protocol versions the native side offers. Default `[1]`. */
  versions?: readonly number[];
  /** Bugs to introduce. Default none. */
  faults?: readonly Fault[];
  /**
   * Delays the error responses to malformed requests (-32600 and -32602) by
   * this many milliseconds, so that runner tests can make them arrive late.
   * Default 0.
   */
  malformedReplyDelayMs?: number;
  /**
   * Answers every hello this many milliseconds later, so that runner tests
   * can make the answer to the shim's own hello arrive after the first case
   * has started (#133). Default 0.
   */
  helloResponseDelayMs?: number;
}

interface ErrorObject {
  code: number;
  message: string;
  data?: unknown;
}

const INT32_MIN = -2147483648;
const INT32_MAX = 2147483647;

const ErrorCode = {
  InvalidMessage: -32600,
  MethodNotFound: -32601,
  InvalidParams: -32602,
  Timeout: -32001,
  MessageTooLarge: -32003,
  NotConnected: -32004,
  UnsupportedVersion: -32005,
} as const;

function isInt32(value: unknown): value is number {
  return typeof value === 'number' && Number.isInteger(value) && value >= INT32_MIN && value <= INT32_MAX;
}

function hasOnly(object: JsonObject, allowed: readonly string[]): boolean {
  return Object.keys(object).every((key) => allowed.includes(key));
}

/**
 * Whether the arrays and objects in `text` nest deeper than `limit`. Scans
 * without parsing, outside strings, so that a message over the limit is
 * dropped before `JSON.parse` sees it (spec §10).
 */
export function exceedsNestingDepth(text: string, limit: number): boolean {
  let depth = 0;
  let inString = false;
  for (let i = 0; i < text.length; i++) {
    const char = text.charCodeAt(i);
    if (inString) {
      if (char === 0x5c) i++;
      else if (char === 0x22) inString = false;
    } else if (char === 0x22) {
      inString = true;
    } else if (char === 0x7b || char === 0x5b) {
      depth++;
      if (depth > limit) return true;
    } else if (char === 0x7d || char === 0x5d) {
      depth--;
    }
  }
  return false;
}

class InvalidParams extends Error {}

/** One native side, attached to one page. Create a new one for every page. */
export class ReferenceNative {
  /** Problems the native side reported to its diagnostics hook, for tests. */
  readonly diagnostics: string[] = [];

  readonly #send: (text: string) => void;
  readonly #versions: readonly number[];
  readonly #faults: ReadonlySet<Fault>;
  readonly #malformedReplyDelayMs: number;
  readonly #helloResponseDelayMs: number;
  /** The version fixed by the first hello result in this page (spec §13.4). */
  #fixedVersion: number | undefined;
  #connection: Connection = 'unchecked';
  /** The ID of the latest ping, while its answer counts. */
  #pingId: string | undefined;
  /** Never reset, so that an old answer cannot match a later ping. */
  #nextPing = 1;
  #checkRetries = 0;
  /** Requests and events waiting until the page is confirmed (spec §13.6). */
  readonly #queue: { text: string; callId?: string }[] = [];
  /** Native → JS requests waiting for their responses. */
  readonly #outstanding = new Map<string, { settle: (outcome: JsonObject) => void; timer: NodeJS.Timeout }>();
  readonly #timers = new Set<NodeJS.Timeout>();
  #nextId = 1;
  /** With the `reusesTimedOutId` fault, the ID that the next call reuses. */
  #timedOutId: string | undefined;
  #events: JsonObject[] = [];
  #closed = false;

  constructor(options: ReferenceNativeOptions) {
    this.#send = options.send;
    this.#versions = options.versions ?? [1];
    this.#faults = new Set(options.faults ?? []);
    this.#malformedReplyDelayMs = options.malformedReplyDelayMs ?? 0;
    this.#helloResponseDelayMs = options.helloResponseDelayMs ?? 0;
  }

  /** Whether the native side's handshake is complete in this page. */
  get handshakeComplete(): boolean {
    return this.#fixedVersion !== undefined;
  }

  /** Sends `slimbridge.ready` (spec §13.4). */
  sendReady(): void {
    this.#write(JSON.stringify({ event: 'slimbridge.ready' }));
  }

  /**
   * The page is gone: stops every timer, and settles outstanding calls with
   * Not connected (spec §13.6). Nothing is sent after this.
   */
  close(): void {
    if (this.#closed) return;
    for (const timer of this.#timers) clearTimeout(timer);
    this.#timers.clear();
    const outstanding = [...this.#outstanding.values()];
    this.#outstanding.clear();
    this.#queue.length = 0;
    this.#closed = true;
    for (const call of outstanding) {
      clearTimeout(call.timer);
      call.settle({ error: { code: ErrorCode.NotConnected, message: 'Not connected: the page is gone' } });
    }
  }

  /** Handles one message from the page, following the spec §11 table in order. */
  receive(text: unknown): void {
    if (this.#closed) return;
    if (typeof text !== 'string') return this.#diagnose('parse error: not a string');
    if (exceedsUtf8Limit(text, MAX_MESSAGE_SIZE)) return this.#diagnose('message too large');
    if (exceedsNestingDepth(text, MAX_NESTING_DEPTH)) return this.#diagnose('nested too deeply');
    const parsed = parseMessageText(text);
    if (parsed.kind === 'invalidJson') return this.#diagnose('parse error');
    if (parsed.kind === 'duplicateMember') return this.#diagnose(`duplicate member ${parsed.name}`);
    if (!isJsonObject(parsed.value)) return this.#diagnose('not an object');

    const message = classifyMessage(parsed.value);
    switch (message.kind) {
      case 'invalidMessage':
        return this.#answerMalformed(message.id, ErrorCode.InvalidMessage, 'Invalid message');
      case 'invalidParams':
        return this.#answerMalformed(message.id, ErrorCode.InvalidParams, 'Invalid params: params must be an object');
      case 'missingId':
        return this.#diagnose('request without a valid id');
      case 'request':
        return this.#handleRequest(message.id, message.method, message.params ?? {});
      case 'result':
      case 'error': {
        if (message.id === this.#pingId) {
          return this.#pingAnswered(message.kind === 'error' ? message.error['code'] : undefined);
        }
        const call = this.#outstanding.get(message.id);
        if (call === undefined) return this.#diagnose(`unknown response ${message.id}`);
        this.#outstanding.delete(message.id);
        clearTimeout(call.timer);
        this.#timers.delete(call.timer);
        call.settle(message.kind === 'result' ? { result: message.result } : { error: message.error });
        return;
      }
      case 'event':
        if (message.event === 'slimbridge.ready') return;
        if (!this.handshakeComplete) return this.#diagnose(`event ${message.event} before the handshake`);
        if (!message.event.startsWith('slimbridge.')) this.#confirm();
        if (this.#faults.has('eventsNotRecorded')) return;
        this.#events.push(message.hasData ? { event: message.event, data: message.data } : { event: message.event });
        return;
      case 'invalid':
        return this.#diagnose('matches no message kind');
    }
  }

  #diagnose(problem: string): void {
    this.diagnostics.push(problem);
  }

  #write(text: string): void {
    if (!this.#closed) this.#send(text);
  }

  #later(delayMs: number, action: () => void): void {
    const timer = setTimeout(() => {
      this.#timers.delete(timer);
      action();
    }, delayMs);
    this.#timers.add(timer);
  }

  #answerMalformed(id: string, code: number, message: string): void {
    const answer = (): void => this.#respond(id, { error: { code, message } });
    if (this.#malformedReplyDelayMs > 0) this.#later(this.#malformedReplyDelayMs, answer);
    else answer();
  }

  /**
   * Sends a response, replacing one over the size limit or nested deeper than
   * the depth limit with -32003 (spec §10.1).
   */
  #respond(id: string, outcome: { result: unknown } | { error: ErrorObject }): void {
    const text = JSON.stringify({ id, ...outcome });
    const what = 'result' in outcome ? 'the result' : 'the error';
    if (!exceedsUtf8Limit(text, MAX_MESSAGE_SIZE) && !exceedsNestingDepth(text, MAX_NESTING_DEPTH)) {
      return this.#write(text);
    }
    const why = exceedsNestingDepth(text, MAX_NESTING_DEPTH)
      ? `nests deeper than ${MAX_NESTING_DEPTH} levels`
      : `exceeds ${MAX_MESSAGE_SIZE} bytes`;
    this.#write(
      JSON.stringify({
        id,
        error: { code: ErrorCode.MessageTooLarge, message: `Message too large: ${what} ${why}` },
      }),
    );
  }

  /** Whether a message is within the limits of a sender (spec §10.1). */
  #fits(text: string): boolean {
    return !exceedsUtf8Limit(text, MAX_MESSAGE_SIZE) && !exceedsNestingDepth(text, MAX_NESTING_DEPTH);
  }

  /** Sends a request or an event, or queues it until the page is confirmed (spec §13.6). */
  #sendOrQueue(text: string, callId?: string): void {
    if (this.#connection === 'confirmed') this.#write(text);
    else this.#queue.push(callId === undefined ? { text } : { text, callId });
  }

  /** Starts a connection check: only the answer to this ping counts from now on (spec §13.4). */
  #check(): void {
    this.#connection = 'checking';
    this.#pingId = `native-ping-${this.#nextPing++}`;
    this.#write(JSON.stringify({ id: this.#pingId, method: 'slimbridge.ping' }));
  }

  #pingAnswered(code: unknown): void {
    this.#pingId = undefined;
    if (code !== ErrorCode.NotConnected) return this.#confirm();
    if (this.#checkRetries >= MAX_CHECK_RETRIES) return this.#failCheck();
    // Every message is handled as it arrives, so none waits ahead of the retry.
    this.#checkRetries++;
    this.sendReady();
    this.#check();
  }

  /** The page showed that it is connected: sends the queue first, in order. */
  #confirm(): void {
    if (this.#connection !== 'checking' && this.#connection !== 'failed') return;
    this.#connection = 'confirmed';
    this.#pingId = undefined;
    this.#checkRetries = 0;
    for (const { text } of this.#queue.splice(0)) this.#write(text);
  }

  #failCheck(): void {
    this.#connection = 'failed';
    for (const { callId } of this.#queue.splice(0)) {
      if (callId === undefined) this.#diagnose('event dropped: the page is not connected');
      else this.#settleNotConnected(callId);
    }
  }

  #settleNotConnected(callId: string): void {
    const call = this.#outstanding.get(callId);
    if (call === undefined) return;
    this.#outstanding.delete(callId);
    clearTimeout(call.timer);
    this.#timers.delete(call.timer);
    call.settle({ error: { code: ErrorCode.NotConnected, message: 'Not connected: the page is not connected' } });
  }

  #handleRequest(id: string, method: string, params: JsonObject): void {
    if (method === 'slimbridge.hello') return this.#hello(id, params);
    if (!this.handshakeComplete) {
      return this.#respond(id, { error: { code: ErrorCode.NotConnected, message: 'Not connected: the handshake is not complete' } });
    }
    if (!method.startsWith('slimbridge.')) this.#confirm();
    const run = this.#methods[method];
    if (run === undefined) {
      return this.#respond(id, { error: { code: ErrorCode.MethodNotFound, message: `Method not found: ${method}` } });
    }
    try {
      run(id, params);
    } catch (error) {
      if (!(error instanceof InvalidParams)) throw error;
      this.#respond(id, { error: { code: ErrorCode.InvalidParams, message: `Invalid params: ${error.message}` } });
    }
  }

  #hello(id: string, params: JsonObject): void {
    const answer = (): void => this.#answerHello(id, params);
    if (this.#helloResponseDelayMs > 0) this.#later(this.#helloResponseDelayMs, answer);
    else answer();
  }

  #answerHello(id: string, params: JsonObject): void {
    const versions = params['versions'];
    const valid =
      Array.isArray(versions) &&
      versions.length > 0 &&
      versions.every((v) => typeof v === 'number' && Number.isInteger(v) && v >= 1 && v <= INT32_MAX) &&
      new Set(versions).size === versions.length;
    if (!valid) {
      return this.#respond(id, { error: { code: ErrorCode.InvalidParams, message: 'Invalid params: versions' } });
    }
    const offered = versions as number[];
    if (this.#fixedVersion !== undefined) {
      if (offered.includes(this.#fixedVersion)) return this.#accept(id, this.#fixedVersion);
      return this.#respond(id, {
        error: {
          code: ErrorCode.UnsupportedVersion,
          message: 'Unsupported protocol version',
          data: { versions: [this.#fixedVersion] },
        },
      });
    }
    const common = offered.filter((v) => this.#versions.includes(v));
    if (common.length === 0) {
      return this.#respond(id, {
        error: { code: ErrorCode.UnsupportedVersion, message: 'Unsupported protocol version', data: { versions: [...this.#versions] } },
      });
    }
    this.#fixedVersion = Math.max(...common);
    this.#accept(id, this.#fixedVersion);
  }

  /** Sends a hello result. Each one starts a new connection check (spec §13.4). */
  #accept(id: string, version: number): void {
    this.#respond(id, { result: { version } });
    if (!this.#faults.has('skipsConnectionCheck')) return this.#check();
    this.#connection = 'checking';
    this.#confirm();
  }

  /** Sends an event to the page. */
  #emit(event: string, data: unknown, hasData: boolean): void {
    const text = JSON.stringify(hasData ? { event, data } : { event });
    if (!this.#fits(text)) return;
    if (this.#connection === 'failed') return this.#diagnose('event dropped: the page is not connected');
    this.#sendOrQueue(text);
  }

  /** Calls a JS method, and settles with `{ result }` or `{ error }`. */
  #callJs(method: string, params: JsonObject | undefined, timeoutMs: number, settle: (outcome: JsonObject) => void): void {
    const reused = this.#timedOutId;
    this.#timedOutId = undefined;
    const id = reused ?? `native-${this.#nextId++}`;
    const text = JSON.stringify(params === undefined ? { id, method } : { id, method, params });
    if (!this.#fits(text)) {
      settle({ error: { code: ErrorCode.MessageTooLarge, message: 'Message too large: the request exceeds the limit' } });
      return;
    }
    if (this.#connection === 'failed') {
      settle({ error: { code: ErrorCode.NotConnected, message: 'Not connected: the page is not connected' } });
      return;
    }
    this.#sendOrQueue(text, id);
    const timer = setTimeout(() => {
      this.#timers.delete(timer);
      this.#outstanding.delete(id);
      if (this.#faults.has('reusesTimedOutId')) this.#timedOutId = id;
      // A call that times out while queued is never sent (spec §13.6).
      const queued = this.#queue.findIndex((message) => message.callId === id);
      if (queued >= 0) this.#queue.splice(queued, 1);
      settle({ error: { code: ErrorCode.Timeout, message: `Timeout: ${method} did not answer within ${timeoutMs} ms` } });
    }, timeoutMs);
    this.#timers.add(timer);
    this.#outstanding.set(id, { settle, timer });
  }

  /** The native test API (conformance/README.md, "Native test API"). */
  readonly #methods: Record<string, (id: string, params: JsonObject) => void> = {
    'conformance.echo': (id, params) => {
      const empty = Object.keys(params).length === 0;
      const result = empty && this.#faults.has('echoWithoutEmptyParams') ? null : params;
      this.#respond(id, { result });
      if (!empty && this.#faults.has('duplicateEchoResponse')) this.#respond(id, { result });
    },
    'conformance.fail': (id, params) => {
      const { code, message } = params;
      if (!hasOnly(params, ['code', 'message', 'data'])) throw new InvalidParams('unknown parameter');
      if (!isInt32(code)) throw new InvalidParams('code must be a 32-bit integer');
      if (typeof message !== 'string') throw new InvalidParams('message must be a string');
      const withData = Object.hasOwn(params, 'data') && !this.#faults.has('errorDropsData');
      this.#respond(id, { error: withData ? { code, message, data: params['data'] } : { code, message } });
    },
    'conformance.emit': (id, params) => {
      const { event } = params;
      if (!hasOnly(params, ['event', 'data'])) throw new InvalidParams('unknown parameter');
      if (!isValidName(event) || event.startsWith('slimbridge.')) throw new InvalidParams('event must be a valid name');
      const emit = (): void => this.#emit(event, params['data'], Object.hasOwn(params, 'data'));
      if (this.#faults.has('emitAfterResponse')) {
        this.#respond(id, { result: null });
        emit();
      } else {
        emit();
        this.#respond(id, { result: null });
      }
    },
    'conformance.callJs': (id, params) => {
      const { method, timeoutMs } = params;
      if (!hasOnly(params, ['method', 'params', 'timeoutMs'])) throw new InvalidParams('unknown parameter');
      if (!isValidName(method)) throw new InvalidParams('method must be a valid name');
      const hasParams = Object.hasOwn(params, 'params');
      if (hasParams && !isJsonObject(params['params'])) throw new InvalidParams('params must be an object');
      if (timeoutMs !== undefined && (!isInt32(timeoutMs) || timeoutMs <= 0)) {
        throw new InvalidParams('timeoutMs must be a positive integer');
      }
      const callParams = hasParams && !this.#faults.has('callJsDropsParams') ? (params['params'] as JsonObject) : undefined;
      this.#callJs(method, callParams, timeoutMs ?? 5000, (outcome) => this.#respond(id, { result: outcome }));
    },
    'conformance.slowReply': (id, params) => {
      const { delayMs } = params;
      if (!hasOnly(params, ['delayMs', 'result'])) throw new InvalidParams('unknown parameter');
      if (!isInt32(delayMs) || delayMs < 0) throw new InvalidParams('delayMs must be a non-negative integer');
      const result = Object.hasOwn(params, 'result') ? params['result'] : null;
      this.#later(delayMs, () => this.#respond(id, { result }));
    },
    'conformance.events': (id, params) => {
      if (Object.keys(params).length > 0) throw new InvalidParams('conformance.events takes no parameters');
      const events = this.#events;
      this.#events = [];
      this.#respond(id, { result: { events } });
    },
  };
}
