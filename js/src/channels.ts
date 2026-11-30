/**
 * Internal bookkeeping per native channel, shared by the built-in transports
 * and the bridge. Not exported from the package.
 *
 * Several transport objects can wrap the same native channel (for example
 * when `detectTransport()` is called twice on one page). What must hold per
 * page, such as the uniqueness of request IDs (spec §7), is therefore kept
 * per channel, not per transport object. The state lives in this module, so
 * it is shared within one copy of the library.
 */

const channels = new WeakMap<object, object>();

/** Records that `transport` sends and receives over the native object `channel`. */
export function setChannel(transport: object, channel: object): void {
  channels.set(transport, channel);
}

/**
 * The native object that `transport` uses, for a built-in transport.
 * Any other transport is its own channel.
 */
export function channelOf(transport: object): object {
  return channels.get(transport) ?? transport;
}
