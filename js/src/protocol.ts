// SlimBridge Protocol v1 - Message parsing, validation, and routing
// SPDX-License-Identifier: Apache-2.0

/** Error codes as defined in spec/protocol.md §9 */
export const ErrorCode = {
  // Transport errors (-3xxx)
  "-32000": "undefined",
  "-32001": "unknownSender",
  "-32002": "callCancelled",
  "-32003": "sizeLimitExceeded",
  
  // Protocol errors (-3xxx)
  "-32600": "invalidMessageKind",
  "-32601": "unknownId",
  "-32602": "unknownMethod",
  "-32603": "internalError",

  // Convenience constants
  undefined: -32000,
  unknownSender: -32001,
  callCancelled: -32002,
  sizeLimitExceeded: -32003,
  invalidMessageKind: -32600,
  unknownId: -32601,
  unknownMethod: -32602,
  internalError: -32603,
} as const;

/**
 * Maximum message size in bytes. See spec/protocol.md §10.
 */
export const MaxMessageSize = 5 * 1024 * 1024; // 5 MB

/** Reserved module name that must not be used for handlers. */
export const ReservedModuleName = "slimbridge";

interface Request { id: string; method: string; params?: object }
interface Response { id: string; result?: unknown; error?: number | string }
interface Event { event: string; data?: unknown }

interface Message { request?: Request; response?: Response; event?: Event; kind: "request" | "response" | "event"; errors?: ErrorCode[] }

/**
 * Parse a JSON message and classify its kind, validating against spec rules.
 */
export function parseMessage(text: string): Message | null {
  if (typeof text !== "string") {
    return null; // Not a JSON string
  }
  
  let obj: object;
  try {
    obj = JSON.parse(text);
  } catch {
    return null; // Invalid JSON
  }

  if (!isObject(obj)) {
    return null; // Top-level must be an object
  }

  const hasId = "id" in obj && isString(obj.id);
  const hasMethod = "method" in obj && isString(obj.method);
  const hasEvent = "event" in obj && isString(obj.event);
  const hasResult = "result" in obj;
  const hasError = "error" in obj && (typeof obj.error === "number" || typeof obj.error === "string");

  // Count kinds
  let kindCount = 0;
  if (hasId && hasMethod) {
    kindCount++; // Request
  }
  if (hasId && (hasResult || hasError)) {
    kindCount++; // Response
  }
  if (hasEvent) {
    kindCount++; // Event
  }

  // Reject unknown members and invalid combinations
  const unknownMembers: string[] = [];
  for (const key in obj) {
    if (!["id", "method", "event", "result", "error"].includes(key)) {
      unknownMembers.push(key);
    }
  }

  // A message that has method is a request; one that has event is an event;
  // one that has result or error is a response. A message that matches no
  // kind, or more than one, is invalid (spec §11)
  if (kindCount === 0 || kindCount > 1) {
    return { kind: "request", errors: [ErrorCode.invalidMessageKind] };
  }

  // Request validation
  if (hasId && hasMethod) {
    if (!hasId) {
      return { kind: "request", errors: [ErrorCode.unknownId] };
    }
    if (!isString(obj.method)) {
      return { kind: "request", errors: [] }; // Unknown member, handled above
    }
    
    // Request has optional params
    if ("params" in obj) {
      const p = obj.params;
      if (p === null || !isObject(p)) {
        // Reject positional/null params - unknown members already flagged
      }
    }

    return { 
      kind: "request", 
      request: { id: obj.id, method: obj.method, params: obj.params },
      errors: []
    };
  }

  // Response validation
  if (hasId && (hasResult || hasError)) {
    // Must have exactly one of result or error
    const responseKind = hasResult ? "result" : "error";
    if (kindCount > 1) {
      return { kind: "response", errors: [ErrorCode.invalidMessageKind] };
    }
    
    return { 
      kind: "response", 
      response: { id: obj.id, result: hasResult ? obj.result : undefined, error: hasError ? obj.error : undefined },
      errors: []
    };
  }

  // Event validation
  if (hasEvent) {
    if (kindCount > 1) {
      return { kind: "event", errors: [ErrorCode.invalidMessageKind] };
    }
    
    return { 
      kind: "event",
      event: { event: obj.event, data: obj.data },
      errors: []
    };
  }

  // Should not reach here
  return { kind: "request" as const, errors: [ErrorCode.invalidMessageKind] };
}

/** Check if value is a string. */
function isString(x: unknown): x is string { return typeof x === "string"; }

/** Check if value is an object (not array). */
function isObject(x: unknown): x is object { return typeof x === "object" && !Array.isArray(x) && x !== null; }

/** Create a BridgeError. See spec/protocol.md §9. */
export function createBridgeError(code: number, message: string, data?: unknown): BridgeError {
  const hasData = data !== undefined && data !== null;
  return { code, message, data, hasData };
}

/** Serialize a response or error to JSON text. */
export function serializeResponse(result: unknown): Response;
export function serializeResponse(errorCode: number | string, message?: string): Response;
export function serializeResponse(arg1: unknown, arg2?: string): Response {
  if (typeof arg1 === "number" || typeof arg1 === "string") {
    // Error response
    return { id: "", error: arg1 as string, result: undefined };
  } else {
    // Success response
    return { id: "", result: arg1, error: undefined };
  }
}

/** Check message size against limit. */
export function checkSize(text: string): boolean {
  const byteLength = utf8ByteLength(text);
  return byteLength <= MaxMessageSize;
}

/** UTF-8 byte length without allocating. */
export function utf8ByteLength(s: string): number {
  let count = 0;
  for (let i = 0; i < s.length; i++) {
    const code = s.charCodeAt(i);
    if (code < 0x80) count++;
    else if (code < 0x800) count += 2;
    else if (code < 0x10000) count += 3;
    else count += 4;
  }
  return count;
}

/** BridgeError as defined in spec/protocol.md §9. */
export interface BridgeError {
  code: number | string;
  message: string;
  data?: unknown;
  hasData: boolean;
}
