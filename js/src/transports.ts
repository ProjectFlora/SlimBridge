/**
 * The built-in transports for each platform's WebView, and their detection.
 *
 * Each transport only moves the JSON text of messages; the bridge builds and
 * checks every message. The names below are the contract with the native
 * adapters.
 */

import type { Transport } from './bridge.ts';
import { isListening, setChannel, setListening } from './channels.ts';

/** Which platform API a {@link PlatformTransport} uses. */
export type TransportKind =
  /** `window.webkit.messageHandlers`: WKWebView (iOS, iPadOS, macOS) and WebKitGTK. */
  | 'webkit'
  /** The object that Android's `WebViewCompat.addWebMessageListener` injects. */
  | 'android'
  /** `window.chrome.webview`: WebView2 (Windows). */
  | 'webview2';

/**
 * A built-in transport. Its native channel serves one bridge at a time:
 * `onMessage` throws an `Error` while the channel already has a listener,
 * whether through this transport or another one for the same channel (such
 * as a second result of `detectTransport()`, or a transport from another
 * copy of the library in the page), because two bridges on one channel would
 * both receive every response.
 */
export interface PlatformTransport extends Transport {
  /** The platform API it uses. */
  readonly kind: TransportKind;
}

/** Options shared by every built-in transport. */
export interface TransportOptions {
  /**
   * The channel name the native side registered: the script message handler
   * name on WebKit, and the JS object name on Android. Default `"slimbridge"`.
   * WebView2 has a single channel and ignores it.
   */
  name?: string;
  /** The global object to find the platform API on. Default `globalThis`; tests pass a stub. */
  global?: object;
}

/** Options for {@link createWebKitTransport}. */
export interface WebKitTransportOptions extends TransportOptions {
  /**
   * The name of the global function that the native side calls with the JSON
   * text of each message it sends (for example with `callAsyncJavaScript`).
   * Default `"__slimbridgeReceive"`.
   */
  receiveName?: string;
}

/** Options for {@link detectTransport}: the options of every built-in transport. */
export type DetectTransportOptions = WebKitTransportOptions;

/** The default channel name. */
export const DEFAULT_TRANSPORT_NAME = 'slimbridge';
/** The default name of the global receive function of the WebKit transport. */
export const DEFAULT_RECEIVE_NAME = '__slimbridgeReceive';

type Listener = (message: string) => void;
type AnyFunction = (...args: unknown[]) => unknown;

interface MessageEventLike {
  data?: unknown;
}

/** An object with `postMessage` and the `message` event, as on Android and WebView2. */
interface MessageChannelLike {
  postMessage: AnyFunction;
  addEventListener: AnyFunction;
  removeEventListener: AnyFunction;
}

function isObject(value: unknown): value is Record<string, unknown> {
  return (typeof value === 'object' || typeof value === 'function') && value !== null;
}

function memberOf(value: unknown, key: string): unknown {
  return isObject(value) ? value[key] : undefined;
}

function checkName(value: unknown, option: string): string {
  if (typeof value !== 'string' || value.length === 0) {
    throw new TypeError(`${option} must be a non-empty string`);
  }
  return value;
}

function globalOf(options: TransportOptions): Record<string, unknown> {
  const global = options.global ?? globalThis;
  if (!isObject(global)) throw new TypeError('global must be an object');
  return global;
}

/** Returns `window.webkit.messageHandlers[name]` if it can post messages. */
function findWebKitHandler(global: Record<string, unknown>, name: string): Record<string, unknown> | undefined {
  const handler = memberOf(memberOf(memberOf(global, 'webkit'), 'messageHandlers'), name);
  return isObject(handler) && typeof handler['postMessage'] === 'function' ? handler : undefined;
}

function isMessageChannel(value: unknown): value is MessageChannelLike {
  return (
    isObject(value) &&
    typeof value['postMessage'] === 'function' &&
    typeof value['addEventListener'] === 'function' &&
    typeof value['removeEventListener'] === 'function'
  );
}

/** Returns `window[name]` if it is the object that Android's `addWebMessageListener` injects. */
function findAndroidChannel(global: Record<string, unknown>, name: string): MessageChannelLike | undefined {
  const channel = global[name];
  return isMessageChannel(channel) ? channel : undefined;
}

/** Returns `window.chrome.webview` if it is present. */
function findWebView2Channel(global: Record<string, unknown>): MessageChannelLike | undefined {
  const channel = memberOf(memberOf(global, 'chrome'), 'webview');
  return isMessageChannel(channel) ? channel : undefined;
}

const ALREADY_LISTENING =
  'This transport, or another one for the same native channel, already has a listener: use one bridge per page';

/**
 * A transport over an object that sends with `postMessage(text)` and delivers
 * with `message` events whose `data` is the text.
 */
function messageChannelTransport(kind: TransportKind, channel: MessageChannelLike): PlatformTransport {
  const transport: PlatformTransport = {
    kind,
    send(message: string): void {
      channel.postMessage(message);
    },
    onMessage(listener: Listener): () => void {
      if (isListening(channel)) throw new Error(ALREADY_LISTENING);
      const onEvent = (event: unknown): void => {
        // A non-string payload (such as a WebView2 PostWebMessageAsJson
        // message) is passed on, and the bridge reports it as a parse error.
        listener((event as MessageEventLike | undefined)?.data as string);
      };
      channel.addEventListener('message', onEvent);
      setListening(channel, true);
      let stopped = false;
      return () => {
        if (stopped) return;
        stopped = true;
        setListening(channel, false);
        channel.removeEventListener('message', onEvent);
      };
    },
  };
  setChannel(transport, channel);
  return transport;
}

/**
 * Creates the transport for WKWebView (iOS, iPadOS, macOS) and WebKitGTK.
 *
 * - Sends with `window.webkit.messageHandlers[name].postMessage(text)`. When
 *   the handler was registered with reply (`WKScriptMessageHandlerWithReply`,
 *   or `register_script_message_handler_with_reply` on WebKitGTK),
 *   `postMessage` returns a Promise of the reply, which `send` returns
 * - Receives when the native side calls `window[receiveName](text)`. The
 *   function is installed while the transport has its listener. Only one
 *   transport can use a receive name at a time: `onMessage` throws an `Error`
 *   while another function is installed under it (for example by a second
 *   transport for the same page), or while this transport, or another one for
 *   the same message handler, already has a listener
 *
 * @throws TypeError for an invalid option, and Error when the message handler is missing
 */
export function createWebKitTransport(options: WebKitTransportOptions = {}): PlatformTransport {
  const global = globalOf(options);
  const name = checkName(options.name ?? DEFAULT_TRANSPORT_NAME, 'name');
  const receiveName = checkName(options.receiveName ?? DEFAULT_RECEIVE_NAME, 'receiveName');
  const handler = findWebKitHandler(global, name);
  if (!handler) throw new Error(`No WebKit message handler named ${name} (window.webkit.messageHandlers.${name})`);

  let current: Listener | undefined;
  const receive = (message: string): void => {
    current?.(message);
  };

  const transport: PlatformTransport = {
    kind: 'webkit',
    send(message: string): void | PromiseLike<unknown> {
      return Reflect.apply(handler['postMessage'] as AnyFunction, handler, [message]) as void | PromiseLike<unknown>;
    },
    onMessage(listener: Listener): () => void {
      if (current) throw new Error(ALREADY_LISTENING);
      const installed = global[receiveName];
      if (installed !== undefined && installed !== receive) {
        // Replacing it would cut off the transport that installed it.
        throw new Error(`window.${receiveName} is already in use, for example by another SlimBridge transport`);
      }
      // Another transport for the same handler, with another receive name.
      if (isListening(handler)) throw new Error(ALREADY_LISTENING);
      // Install the callback before recording anything, so that a receive name
      // that cannot be written (read-only, or a setter that ignores the value)
      // leaves the transport and the handler free for another attempt.
      global[receiveName] = receive;
      if (global[receiveName] !== receive) {
        throw new Error(`Could not install window.${receiveName}: use a writable receive name`);
      }
      // A wrapper per registration, so that an old cleanup never removes a later one.
      const registration: Listener = (message) => listener(message);
      current = registration;
      setListening(handler, true);
      return () => {
        if (current !== registration) return;
        current = undefined;
        setListening(handler, false);
        // A slot the page declared (a top-level `var`, or a writable,
        // non-configurable property) cannot be deleted: clear it instead, so
        // that a later transport can install its callback there.
        if (global[receiveName] === receive && !Reflect.deleteProperty(global, receiveName)) {
          global[receiveName] = undefined;
        }
      };
    },
  };
  setChannel(transport, handler);
  return transport;
}

/**
 * Creates the transport for Android, over the JS object that
 * `WebViewCompat.addWebMessageListener` injects as `window[name]`.
 *
 * Sends with `window[name].postMessage(text)`, and receives the `message`
 * events of the same object (what the native side sends with
 * `JavaScriptReplyProxy.postMessage(text)`).
 *
 * @throws TypeError for an invalid option, and Error when the object is missing
 */
export function createAndroidTransport(options: TransportOptions = {}): PlatformTransport {
  const global = globalOf(options);
  const name = checkName(options.name ?? DEFAULT_TRANSPORT_NAME, 'name');
  const channel = findAndroidChannel(global, name);
  if (!channel) throw new Error(`No Android web message listener object named ${name} (window.${name})`);
  return messageChannelTransport('android', channel);
}

/**
 * Creates the transport for WebView2 (Windows), over `window.chrome.webview`.
 *
 * Sends with `chrome.webview.postMessage(text)` (read it on the native side
 * with `TryGetWebMessageAsString`), and receives the `message` events of
 * `chrome.webview` (send them with `PostWebMessageAsString`).
 *
 * @throws Error when `window.chrome.webview` is missing
 */
export function createWebView2Transport(options: TransportOptions = {}): PlatformTransport {
  const global = globalOf(options);
  const channel = findWebView2Channel(global);
  if (!channel) throw new Error('No WebView2 message channel (window.chrome.webview)');
  return messageChannelTransport('webview2', channel);
}

/**
 * Finds the platform API of the WebView the page runs in, and creates its
 * transport: WebKit, then Android, then WebView2. Returns `undefined` when
 * none is present, such as in a browser outside an app.
 *
 * It only looks at the globals present when it is called.
 *
 * @throws TypeError for an invalid option
 */
export function detectTransport(options: DetectTransportOptions = {}): PlatformTransport | undefined {
  const global = globalOf(options);
  const name = checkName(options.name ?? DEFAULT_TRANSPORT_NAME, 'name');
  checkName(options.receiveName ?? DEFAULT_RECEIVE_NAME, 'receiveName');
  if (findWebKitHandler(global, name)) return createWebKitTransport(options);
  if (findAndroidChannel(global, name)) return createAndroidTransport(options);
  if (findWebView2Channel(global)) return createWebView2Transport(options);
  return undefined;
}
