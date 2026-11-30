/**
 * The built-in transports for each platform's WebView, and their detection.
 *
 * Each transport only moves the JSON text of messages; the bridge builds and
 * checks every message. The names below are the contract with the native
 * adapters.
 */

import type { Transport } from './bridge.ts';

/** Which platform API a {@link PlatformTransport} uses. */
export type TransportKind =
  /** `window.webkit.messageHandlers`: WKWebView (iOS, iPadOS, macOS) and WebKitGTK. */
  | 'webkit'
  /** The object that Android's `WebViewCompat.addWebMessageListener` injects. */
  | 'android'
  /** `window.chrome.webview`: WebView2 (Windows). */
  | 'webview2';

/** A built-in transport. */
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

/**
 * A transport over an object that sends with `postMessage(text)` and delivers
 * with `message` events whose `data` is the text.
 */
function messageChannelTransport(kind: TransportKind, channel: MessageChannelLike): PlatformTransport {
  return {
    kind,
    send(message: string): void {
      channel.postMessage(message);
    },
    onMessage(listener: Listener): () => void {
      const onEvent = (event: unknown): void => {
        // A non-string payload (such as a WebView2 PostWebMessageAsJson
        // message) is passed on, and the bridge reports it as a parse error.
        listener((event as MessageEventLike | undefined)?.data as string);
      };
      channel.addEventListener('message', onEvent);
      return () => {
        channel.removeEventListener('message', onEvent);
      };
    },
  };
}

/**
 * Creates the transport for WKWebView (iOS, iPadOS, macOS) and WebKitGTK.
 *
 * - Sends with `window.webkit.messageHandlers[name].postMessage(text)`. When
 *   the handler was registered with reply (`WKScriptMessageHandlerWithReply`,
 *   or `register_script_message_handler_with_reply` on WebKitGTK),
 *   `postMessage` returns a Promise of the reply, which `send` returns
 * - Receives when the native side calls `window[receiveName](text)`. The
 *   function is installed while the transport has a listener. Only one
 *   transport can use a receive name at a time: `onMessage` throws an `Error`
 *   while another function is installed under it (for example by a second
 *   transport for the same page)
 *
 * @throws TypeError for an invalid option, and Error when the message handler is missing
 */
export function createWebKitTransport(options: WebKitTransportOptions = {}): PlatformTransport {
  const global = globalOf(options);
  const name = checkName(options.name ?? DEFAULT_TRANSPORT_NAME, 'name');
  const receiveName = checkName(options.receiveName ?? DEFAULT_RECEIVE_NAME, 'receiveName');
  const handler = findWebKitHandler(global, name);
  if (!handler) throw new Error(`No WebKit message handler named ${name} (window.webkit.messageHandlers.${name})`);

  const listeners = new Set<Listener>();
  const receive = (message: string): void => {
    for (const listener of [...listeners]) listener(message);
  };

  return {
    kind: 'webkit',
    send(message: string): void | PromiseLike<unknown> {
      return (handler['postMessage'] as AnyFunction).call(handler, message) as void | PromiseLike<unknown>;
    },
    onMessage(listener: Listener): () => void {
      const current = global[receiveName];
      if (current !== undefined && current !== receive) {
        // Replacing it would cut off the transport that installed it.
        throw new Error(`window.${receiveName} is already in use, for example by another SlimBridge transport`);
      }
      // A wrapper per registration, so that each cleanup removes only its own.
      const registration: Listener = (message) => listener(message);
      listeners.add(registration);
      global[receiveName] = receive;
      return () => {
        if (!listeners.delete(registration) || listeners.size > 0) return;
        if (global[receiveName] === receive) delete global[receiveName];
      };
    },
  };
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
