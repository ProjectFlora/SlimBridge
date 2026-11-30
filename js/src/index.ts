/**
 * SlimBridge for web content: call native methods, listen for native events,
 * and answer calls from native code, over the SlimBridge protocol
 * (spec/protocol.md).
 */

export {
  createBridge,
  DEFAULT_MAX_MESSAGE_SIZE,
  DEFAULT_TIMEOUT,
  type AbortSignalLike,
  type Bridge,
  type BridgeOptions,
  type CallOptions,
  type Diagnostic,
  type DiagnosticKind,
  type EventListener,
  type MethodHandler,
  type Transport,
} from './bridge.ts';
export { BridgeError, ErrorCode, type BridgeErrorOptions, type ErrorObject, type ReservedErrorCode } from './errors.ts';
export type { JsonObject } from './protocol.ts';
export { PROTOCOL_VERSIONS } from './version.ts';
