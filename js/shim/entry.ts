/**
 * The entry point of the injectable shim (js/scripts/shim.ts builds it into one
 * IIFE file). It defines `globalThis.SlimBridge`, the API that web content uses
 * when a native adapter injects the shim instead of the page bundling the package.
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

const api = Object.freeze({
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

// A shim injected again into the same page (for example by a second adapter
// setup) keeps the first one, so bridges already created keep their classes.
if (!Object.hasOwn(globalThis, 'SlimBridge')) {
  Object.defineProperty(globalThis, 'SlimBridge', { value: api, writable: false, enumerable: false, configurable: false });
}
