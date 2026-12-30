/**
 * Error codes reserved by the protocol (spec/protocol.md §9.2).
 *
 * Codes from -32768 to -32000 are reserved. Applications use any other
 * 32-bit signed integer; positive codes are recommended.
 */
export const ErrorCode = {
  /** The message is not valid JSON. Reported locally only; never sent. */
  ParseError: -32700,
  /** The message is JSON but not a valid request. */
  InvalidMessage: -32600,
  /** No method with this name is registered. */
  MethodNotFound: -32601,
  /** `params` is not an object, or the method rejected the parameters. */
  InvalidParams: -32602,
  /** The callee failed while running the method. */
  InternalError: -32603,
  /** The origin of the web content may not use this method's module. */
  OriginNotAllowed: -32000,
  /** No response arrived within the caller's timeout. Local only. */
  Timeout: -32001,
  /** The caller cancelled the request. Local only. */
  Cancelled: -32002,
  /** A message exceeded the size limit. */
  MessageTooLarge: -32003,
  /** The handshake has not completed, or it ended without a native side (spec §13.5–§13.7). */
  NotConnected: -32004,
  /** The two sides have no protocol version in common (spec §13.5). */
  UnsupportedProtocolVersion: -32005,
} as const;

/** One of the reserved codes listed in {@link ErrorCode}. */
export type ReservedErrorCode = (typeof ErrorCode)[keyof typeof ErrorCode];

const INT32_MIN = -2147483648;
const INT32_MAX = 2147483647;

/** Whether `value` is a valid error code: an integer in the 32-bit signed range. */
export function isErrorCode(value: unknown): value is number {
  return Number.isInteger(value) && (value as number) >= INT32_MIN && (value as number) <= INT32_MAX;
}

/** Options for {@link BridgeError}. */
export interface BridgeErrorOptions {
  /** Extra information sent as the error object's `data`. Omit it (or pass `undefined`) to send no `data`. */
  data?: unknown;
}

/**
 * A failed call, with the error object of the protocol (spec/protocol.md §9.1).
 *
 * The bridge rejects calls with a `BridgeError` both for error responses from
 * the other side and for errors it produces itself (such as -32003, Message
 * too large), so the application handles both the same way. Decide what to do
 * from `code`, never from `message`.
 *
 * A JS handler registered with `handle()` can throw a `BridgeError` to answer
 * with that error object.
 */
export class BridgeError extends Error {
  /** The error's name, always `BridgeError`. */
  override readonly name = 'BridgeError';
  /** What went wrong: a reserved code ({@link ErrorCode}) or an application code. */
  readonly code: number;
  /** Extra information, or `undefined` when the error has none (see {@link hasData}). */
  readonly data: unknown;
  /** Whether the error object has a `data` member. Distinguishes absent `data` from `"data": null`. */
  readonly hasData: boolean;

  constructor(code: number, message: string, options?: BridgeErrorOptions) {
    if (!isErrorCode(code)) {
      throw new RangeError(`BridgeError code must be a 32-bit signed integer, got ${String(code)}`);
    }
    if (typeof message !== 'string') {
      throw new TypeError('BridgeError message must be a string');
    }
    super(message);
    this.code = code;
    // `undefined` has no JSON form, so it means "no data", like an absent member.
    this.data = options?.data;
    this.hasData = this.data !== undefined;
  }
}

/** The error object as it goes on the wire. */
export interface ErrorObject {
  code: number;
  message: string;
  data?: unknown;
}

/** Converts a `BridgeError` to the error object sent in a response. */
export function toErrorObject(error: BridgeError): ErrorObject {
  return error.hasData
    ? { code: error.code, message: error.message, data: error.data }
    : { code: error.code, message: error.message };
}
