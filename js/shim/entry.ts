/**
 * The entry point of the injectable shim (js/scripts/shim.ts builds it into one
 * IIFE file). It defines `globalThis.SlimBridge`, the API that web content uses
 * when a native adapter injects the shim instead of the page bundling the
 * package.
 *
 * On injection, the shim also creates the page's bridge on the detected
 * platform transport and starts the handshake (spec §13.4: the JS side starts
 * when the shim initializes), and exposes it as `SlimBridge.bridge`. A page
 * that has no platform transport gets a bridge that is already `unavailable`,
 * without the handshake wait (spec §13.5), so `whenConnected()` fails fast
 * instead of hanging.
 */

import {
  BridgeError,
  createAndroidTransport,
  createBridge,
  createWebKitTransport,
  createWebView2Transport,
  DEFAULT_HANDSHAKE_TIMEOUT,
  DEFAULT_MAX_MESSAGE_SIZE,
  DEFAULT_TIMEOUT,
  detectTransport,
  ErrorCode,
  PROTOCOL_VERSIONS,
} from '../src/index.ts';
import type { Bridge, BridgeState } from '../src/index.ts';

/**
 * A bridge for a page with no platform transport: `unavailable` from the
 * moment it exists, without the handshake wait. Spec §13.5 allows ending the
 * wait early when it can tell for certain that no native side can answer in
 * the page, for example when no transport exists.
 *
 * It has no channel, so it receives nothing: calls and `whenConnected()`
 * reject with -32004, events are dropped, and `on`/`handle`/`onStateChange`
 * registrations never fire. It never reconnects, because no
 * `slimbridge.ready` could reach it.
 */
function createNoTransportBridge(): Bridge {
  let closed = false;
  const notConnected = (): BridgeError =>
    new BridgeError(ErrorCode.NotConnected, 'Not connected: no platform transport was found, so no native side can answer');
  const closedError = (): BridgeError => new BridgeError(ErrorCode.Cancelled, 'Cancelled: the bridge is closed');
  return {
    call() {
      return Promise.reject(closed ? closedError() : notConnected());
    },
    on() {
      return () => {};
    },
    handle() {
      return () => {};
    },
    emit() {
      if (closed) throw closedError();
      // Dropped, like an event on an unavailable bridge, with no hook to report to.
    },
    close() {
      closed = true;
    },
    get closed() {
      return closed;
    },
    get state(): BridgeState {
      return 'unavailable';
    },
    onStateChange() {
      return () => {};
    },
    whenConnected() {
      return Promise.reject(closed ? closedError() : notConnected());
    },
    get version() {
      return undefined;
    },
    get nativeVersions() {
      return undefined;
    },
  };
}

/**
 * Creates the page's bridge. `undefined` when the detected platform channel
 * already has a bridge, for example when a bundled copy of the package created
 * one before this shim was injected: the page keeps that one.
 */
function createPageBridge(): Bridge | undefined {
  const transport = detectTransport();
  if (transport === undefined) return createNoTransportBridge();
  try {
    return createBridge({ transport });
  } catch (error) {
    // A minimal host may have no console; a bare reference must not throw.
    if (typeof console !== 'undefined' && typeof console.error === 'function') {
      console.error('SlimBridge: could not start the page bridge:', error);
    }
    return undefined;
  }
}

// A shim injected again into the same page (for example by a second adapter
// setup) keeps the first one, so bridges already created keep their classes,
// and no second bridge is started.
if (!Object.hasOwn(globalThis, 'SlimBridge')) {
  const api = Object.freeze({
    bridge: createPageBridge(),
    createBridge,
    BridgeError,
    ErrorCode,
    DEFAULT_MAX_MESSAGE_SIZE,
    DEFAULT_TIMEOUT,
    DEFAULT_HANDSHAKE_TIMEOUT,
    protocolVersions: PROTOCOL_VERSIONS,
    detectTransport,
    createWebKitTransport,
    createAndroidTransport,
    createWebView2Transport,
  });
  Object.defineProperty(globalThis, 'SlimBridge', { value: api, writable: false, enumerable: false, configurable: false });
}
