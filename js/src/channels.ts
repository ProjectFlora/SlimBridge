/**
 * Internal bookkeeping per native channel, shared by the built-in transports
 * and the bridge. Not exported from the package.
 *
 * Several transport objects can wrap the same native channel (for example
 * when `detectTransport()` is called twice on one page). What must hold per
 * page, such as the uniqueness of request IDs (spec §7) and one listener per
 * channel, is therefore kept per channel, not per transport object.
 *
 * A page can also hold more than one copy of this library: the injected shim
 * and a bundled copy of the package, or two bundles. The state is therefore
 * kept on the page's global object under a `Symbol.for` key, which every copy
 * in the page resolves to the same symbol, rather than in this module. Its
 * shape is part of the contract between copies: change the key's version
 * when the shape changes.
 */

interface ChannelState {
  /** The native object of each built-in transport. */
  readonly channels: WeakMap<object, object>;
  /** The channels that a transport is listening on. */
  readonly listening: WeakSet<object>;
  /** The next request number of each channel. */
  readonly nextIds: WeakMap<object, number>;
}

const STATE_KEY = Symbol.for('slimbridge.channels.v1');

/** Used only when the state cannot be stored on the global object (a frozen global). */
let fallback: ChannelState | undefined;

function newState(): ChannelState {
  return { channels: new WeakMap(), listening: new WeakSet(), nextIds: new WeakMap() };
}

function isState(value: unknown): value is ChannelState {
  if (typeof value !== 'object' || value === null) return false;
  const state = value as Record<string, unknown>;
  return state['channels'] instanceof WeakMap && state['listening'] instanceof WeakSet && state['nextIds'] instanceof WeakMap;
}

function pageState(): ChannelState {
  const slots = globalThis as unknown as Record<symbol, unknown>;
  const existing = slots[STATE_KEY];
  if (isState(existing)) return existing;
  const state = newState();
  try {
    // Not writable or configurable, so the page cannot swap it out from
    // under the copies that already use it.
    Object.defineProperty(slots, STATE_KEY, { value: state, writable: false, enumerable: false, configurable: false });
    return state;
  } catch {
    fallback ??= state;
    return fallback;
  }
}

/** Records that `transport` sends and receives over the native object `channel`. */
export function setChannel(transport: object, channel: object): void {
  pageState().channels.set(transport, channel);
}

/**
 * The native object that `transport` uses, for a built-in transport.
 * Any other transport is its own channel.
 */
export function channelOf(transport: object): object {
  return pageState().channels.get(transport) ?? transport;
}

/** Whether a transport is listening on `channel`. */
export function isListening(channel: object): boolean {
  return pageState().listening.has(channel);
}

/** Records whether a transport is listening on `channel`. */
export function setListening(channel: object, listening: boolean): void {
  const set = pageState().listening;
  if (listening) set.add(channel);
  else set.delete(channel);
}

/**
 * Returns the next request number of `channel`, starting at 1. Numbers are
 * never reused for the lifetime of the page (spec §7), even when a bridge
 * closes and another one opens on the same channel.
 */
export function nextRequestNumber(channel: object): number {
  const ids = pageState().nextIds;
  const next = ids.get(channel) ?? 1;
  ids.set(channel, next + 1);
  return next;
}
