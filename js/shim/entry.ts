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
import type { Bridge, BridgeState, CallOptions, EventListener, MethodHandler } from '../src/index.ts';
import { createBridgeForTesting } from '../src/bridge.ts';
import { abortedError, checkName, readCallOptions, toJsonText, toParamsText } from '../src/validate.ts';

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
 *
 * It checks its arguments like the bridge from `createBridge`, so a mistake
 * such as an invalid name, a duplicate handler, or event data with no JSON
 * form throws in a plain browser too, not only in the app.
 */
function createNoTransportBridge(): Bridge {
  let closed = false;
  const notConnected = (): BridgeError =>
    new BridgeError(ErrorCode.NotConnected, 'Not connected: no platform transport was found, so no native side can answer');
  const closedError = (): BridgeError => new BridgeError(ErrorCode.Cancelled, 'Cancelled: the bridge is closed');
  // Only for the duplicate check of `handle`: nothing is ever dispatched.
  const handlers = new Map<string, object>();
  return {
    call<T = unknown>(method: string, params?: object, options?: CallOptions): Promise<T> {
      // The same checks, in the same order, as `createBridge`: each throw becomes the rejection.
      try {
        if (closed) throw closedError();
        checkName(method, 'method');
        const { signal } = readCallOptions(options, DEFAULT_TIMEOUT);
        toParamsText(params);
        if (signal?.aborted) throw abortedError();
        // Reading the options or the params runs getters and toJSON() hooks,
        // which may have closed the bridge in the meantime.
        if (closed) throw closedError();
        throw notConnected();
      } catch (error) {
        return Promise.reject(error);
      }
    },
    on(event: string, listener: EventListener) {
      checkName(event, 'event');
      if (typeof listener !== 'function') throw new TypeError('listener must be a function');
      return () => {};
    },
    handle(method: string, handler: MethodHandler) {
      checkName(method, 'method');
      if (typeof handler !== 'function') throw new TypeError('handler must be a function');
      if (closed) return () => {};
      if (handlers.has(method)) throw new Error(`A handler is already registered for ${method}`);
      const registration = {};
      handlers.set(method, registration);
      return () => {
        if (handlers.get(method) === registration) handlers.delete(method);
      };
    },
    emit(event: string, data?: unknown) {
      if (closed) throw closedError();
      checkName(event, 'event');
      if (data !== undefined) {
        if (toJsonText(data) === undefined) throw new TypeError('data cannot be serialized as JSON');
        // A getter or toJSON() hook may have closed the bridge during serialization.
        if (closed) throw closedError();
      }
      // Dropped, like an event on an unavailable bridge, with no hook to report to.
    },
    close() {
      closed = true;
      // Release the registry, like `createBridge` does, so a closed bridge holds
      // no method names. A disposer obtained before the close is then a no-op.
      handlers.clear();
    },
    get closed() {
      return closed;
    },
    get state(): BridgeState {
      return 'unavailable';
    },
    onStateChange(listener: (state: BridgeState) => void) {
      if (typeof listener !== 'function') throw new TypeError('listener must be a function');
      return () => {};
    },
    whenConnected() {
      return Promise.reject(closed ? closedError() : notConnected());
    },
    get protocolVersion() {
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
// and no second bridge is started. Not Object.hasOwn: the shim runs on the
// oldest WebView2 Runtime that passes the feature check (Chromium 86, #181),
// and Object.hasOwn needs Chromium 93.
if (!Object.prototype.hasOwnProperty.call(globalThis, 'SlimBridge')) {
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
    // Internal test seam for the conformance runner: creates a bridge with a
    // small queue bound (spec §13.6). Not the documented API; the page's own
    // bridges come from createBridge, which always uses the spec bound.
    __createBridgeForTesting: createBridgeForTesting,
  });
  Object.defineProperty(globalThis, 'SlimBridge', { value: api, writable: false, enumerable: false, configurable: false });
}
