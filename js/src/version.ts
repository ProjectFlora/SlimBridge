/**
 * The protocol versions this package supports (spec/protocol.md §13.1–§13.2).
 */

/**
 * The protocol versions the JS side supports, in ascending order. The handshake
 * offers these in `slimbridge.hello`, and the injected shim embeds them.
 */
export const PROTOCOL_VERSIONS: readonly number[] = Object.freeze([1]);
