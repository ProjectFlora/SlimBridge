import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  createAndroidTransport,
  createBridge,
  createWebKitTransport,
  createWebView2Transport,
  DEFAULT_RECEIVE_NAME,
  detectTransport,
} from '../src/index.ts';
import { flush } from './mock-transport.ts';

/** A stub of an object with `postMessage` and `message` events (Android, WebView2). */
class ChannelStub {
  readonly posted: unknown[] = [];
  readonly #listeners = new Set<(event: { data: unknown }) => void>();

  postMessage(message: unknown): void {
    // Called as a method, as the platform objects require.
    assert.ok(this instanceof ChannelStub);
    this.posted.push(message);
  }

  addEventListener(type: string, listener: (event: { data: unknown }) => void): void {
    if (type === 'message') this.#listeners.add(listener);
  }

  removeEventListener(type: string, listener: (event: { data: unknown }) => void): void {
    if (type === 'message') this.#listeners.delete(listener);
  }

  get listenerCount(): number {
    return this.#listeners.size;
  }

  /** Plays the native side sending a message. */
  dispatch(data: unknown): void {
    for (const listener of [...this.#listeners]) listener({ data });
  }
}

/** A stub of `window.webkit.messageHandlers[name]`. */
class WebKitHandlerStub {
  readonly posted: unknown[] = [];
  /** What `postMessage` returns: `undefined` without reply, a Promise with reply. */
  result: unknown = undefined;

  postMessage(message: unknown): unknown {
    assert.ok(this instanceof WebKitHandlerStub);
    this.posted.push(message);
    return this.result;
  }
}

function webkitGlobal(name = 'slimbridge'): { global: Record<string, unknown>; handler: WebKitHandlerStub } {
  const handler = new WebKitHandlerStub();
  return { global: { webkit: { messageHandlers: { [name]: handler } } }, handler };
}

function androidGlobal(name = 'slimbridge'): { global: Record<string, unknown>; channel: ChannelStub } {
  const channel = new ChannelStub();
  return { global: { [name]: channel }, channel };
}

function webview2Global(): { global: Record<string, unknown>; channel: ChannelStub } {
  const channel = new ChannelStub();
  return { global: { chrome: { webview: channel } }, channel };
}

describe('createWebKitTransport', () => {
  test('sends through the message handler', () => {
    const { global, handler } = webkitGlobal();
    const transport = createWebKitTransport({ global });
    assert.equal(transport.kind, 'webkit');
    assert.equal(transport.send('{"event":"a.b"}'), undefined);
    assert.deepEqual(handler.posted, ['{"event":"a.b"}']);
  });

  test('returns the reply Promise of a handler registered with reply', async () => {
    const { global, handler } = webkitGlobal();
    handler.result = Promise.resolve('{"id":"js-1","result":1}');
    const transport = createWebKitTransport({ global });
    assert.equal(await transport.send('{"id":"js-1","method":"a.b"}'), '{"id":"js-1","result":1}');
  });

  test('installs the receive function while it has its listener', () => {
    const { global } = webkitGlobal();
    const transport = createWebKitTransport({ global });
    assert.equal(global[DEFAULT_RECEIVE_NAME], undefined);
    const first: string[] = [];
    const second: string[] = [];
    const offFirst = transport.onMessage((message) => first.push(message));
    const receive: unknown = global[DEFAULT_RECEIVE_NAME];
    assert.ok(typeof receive === 'function');
    receive('one');
    offFirst();
    assert.equal(DEFAULT_RECEIVE_NAME in global, false);
    receive('dropped');

    // After the cleanup, the transport can listen again, and an old cleanup is harmless.
    const offSecond = transport.onMessage((message) => second.push(message));
    assert.equal(global[DEFAULT_RECEIVE_NAME], receive);
    offFirst();
    receive('two');
    offSecond();
    assert.equal(DEFAULT_RECEIVE_NAME in global, false);
    assert.deepEqual(first, ['one']);
    assert.deepEqual(second, ['two']);
  });

  test('refuses a second bridge on the same transport', async () => {
    const { global } = webkitGlobal();
    const transport = createWebKitTransport({ global });
    const first = createBridge({ transport });
    assert.throws(() => createBridge({ transport }), /already has a listener/);
    const call = first.call('a.b');
    (global[DEFAULT_RECEIVE_NAME] as (message: string) => void)('{"id":"js-1","result":1}');
    assert.equal(await call, 1);
    first.close();
    createBridge({ transport }).close();
  });

  test('does not remove a receive function that something else installed later', () => {
    const { global } = webkitGlobal();
    const transport = createWebKitTransport({ global });
    const off = transport.onMessage(() => {});
    const other = (): void => {};
    global[DEFAULT_RECEIVE_NAME] = other;
    off();
    assert.equal(global[DEFAULT_RECEIVE_NAME], other);
  });

  test('refuses a receive name that another transport is using, and keeps it working', async () => {
    const { global, handler } = webkitGlobal();
    const first = createBridge({ transport: createWebKitTransport({ global }) });
    const second = createWebKitTransport({ global });
    assert.throws(() => createBridge({ transport: second }), /__slimbridgeReceive is already in use/);
    assert.throws(() => second.onMessage(() => {}), Error);
    assert.equal(DEFAULT_RECEIVE_NAME in global, true);

    // The first bridge still receives responses through the receive function.
    const call = first.call('a.b');
    assert.equal(handler.posted.length, 1);
    (global[DEFAULT_RECEIVE_NAME] as (message: string) => void)('{"id":"js-1","result":1}');
    assert.equal(await call, 1);

    // Once the first bridge closes, the name is free again.
    first.close();
    assert.equal(DEFAULT_RECEIVE_NAME in global, false);
    const third = createBridge({ transport: second });
    assert.equal(typeof global[DEFAULT_RECEIVE_NAME], 'function');
    third.close();
  });

  test('refuses a receive name that the page already uses', () => {
    const { global } = webkitGlobal();
    const pageFunction = (): void => {};
    global[DEFAULT_RECEIVE_NAME] = pageFunction;
    assert.throws(() => createWebKitTransport({ global }).onMessage(() => {}), Error);
    assert.equal(global[DEFAULT_RECEIVE_NAME], pageFunction);
  });

  test('uses custom handler and receive names', () => {
    const { global, handler } = webkitGlobal('myApp');
    const transport = createWebKitTransport({ global, name: 'myApp', receiveName: 'myAppReceive' });
    const received: string[] = [];
    transport.onMessage((message) => received.push(message));
    (global['myAppReceive'] as (message: string) => void)('hello');
    transport.send('x');
    assert.deepEqual(received, ['hello']);
    assert.deepEqual(handler.posted, ['x']);
  });

  test('throws for invalid options and a missing handler', () => {
    const { global } = webkitGlobal();
    assert.throws(() => createWebKitTransport({ global, name: '' }), TypeError);
    assert.throws(() => createWebKitTransport({ global, receiveName: '' }), TypeError);
    assert.throws(() => createWebKitTransport({ global, name: 5 as unknown as string }), TypeError);
    assert.throws(() => createWebKitTransport({ global, name: 'other' }), /webkit\.messageHandlers\.other/);
    assert.throws(() => createWebKitTransport({ global: {} }), Error);
    assert.throws(() => createWebKitTransport({ global: { webkit: { messageHandlers: { slimbridge: {} } } } }), Error);
  });

  test('carries a call and its reply end to end through the bridge', async () => {
    const { global, handler } = webkitGlobal();
    handler.result = Promise.resolve('{"id":"js-1","result":"photo"}');
    const bridge = createBridge({ transport: createWebKitTransport({ global }) });
    assert.equal(await bridge.call('camera.takePhoto'), 'photo');

    // Messages from callAsyncJavaScript reach the bridge too.
    const received: unknown[] = [];
    bridge.on('network.statusChanged', (data) => received.push(data));
    (global[DEFAULT_RECEIVE_NAME] as (message: string) => void)('{"event":"network.statusChanged","data":true}');
    assert.deepEqual(received, [true]);
    bridge.close();
    assert.equal(DEFAULT_RECEIVE_NAME in global, false);
  });
});

describe('createAndroidTransport', () => {
  test('sends with postMessage and receives message events', () => {
    const { global, channel } = androidGlobal();
    const transport = createAndroidTransport({ global });
    assert.equal(transport.kind, 'android');
    transport.send('{"event":"a.b"}');
    assert.deepEqual(channel.posted, ['{"event":"a.b"}']);
    const received: unknown[] = [];
    const off = transport.onMessage((message) => received.push(message));
    channel.dispatch('one');
    off();
    channel.dispatch('two');
    assert.deepEqual(received, ['one']);
    assert.equal(channel.listenerCount, 0);
  });

  test('refuses a second bridge on the same transport, for Android and WebView2', async () => {
    const android = androidGlobal();
    const webview2 = webview2Global();
    const cases = [
      { transport: createAndroidTransport({ global: android.global }), channel: android.channel },
      { transport: createWebView2Transport({ global: webview2.global }), channel: webview2.channel },
    ];
    for (const { transport, channel } of cases) {
      const first = createBridge({ transport });
      assert.throws(() => createBridge({ transport }), /already has a listener/, transport.kind);
      assert.equal(channel.listenerCount, 1);
      const call = first.call('a.b');
      channel.dispatch('{"id":"js-1","result":1}');
      assert.equal(await call, 1);
      first.close();
      assert.equal(channel.listenerCount, 0);
      createBridge({ transport }).close();
    }
  });

  test('uses a custom object name', () => {
    const { global, channel } = androidGlobal('myApp');
    createAndroidTransport({ global, name: 'myApp' }).send('x');
    assert.deepEqual(channel.posted, ['x']);
  });

  test('throws for an invalid name and a missing or incomplete object', () => {
    const { global } = androidGlobal();
    assert.throws(() => createAndroidTransport({ global, name: '' }), TypeError);
    assert.throws(() => createAndroidTransport({ global: {} }), /window\.slimbridge/);
    assert.throws(() => createAndroidTransport({ global: { slimbridge: { postMessage() {} } } }), Error);
  });

  test('carries a call end to end through the bridge', async () => {
    const { global, channel } = androidGlobal();
    const bridge = createBridge({ transport: createAndroidTransport({ global }) });
    const promise = bridge.call('a.b');
    assert.deepEqual(channel.posted, ['{"id":"js-1","method":"a.b"}']);
    channel.dispatch('{"id":"js-1","result":3}');
    assert.equal(await promise, 3);
    bridge.close();
    assert.equal(channel.listenerCount, 0);
  });
});

describe('createWebView2Transport', () => {
  test('sends with chrome.webview.postMessage and receives message events', () => {
    const { global, channel } = webview2Global();
    const transport = createWebView2Transport({ global });
    assert.equal(transport.kind, 'webview2');
    transport.send('{"event":"a.b"}');
    assert.deepEqual(channel.posted, ['{"event":"a.b"}']);
    const received: unknown[] = [];
    const off = transport.onMessage((message) => received.push(message));
    channel.dispatch('one');
    off();
    channel.dispatch('two');
    assert.deepEqual(received, ['one']);
  });

  test('throws when chrome.webview is missing', () => {
    assert.throws(() => createWebView2Transport({ global: {} }), /chrome\.webview/);
    assert.throws(() => createWebView2Transport({ global: { chrome: {} } }), Error);
  });

  test('passes on a non-string payload, which the bridge reports as a parse error', async () => {
    const { global, channel } = webview2Global();
    const kinds: string[] = [];
    const bridge = createBridge({
      transport: createWebView2Transport({ global }),
      onDiagnostic: (d) => kinds.push(d.kind),
    });
    // As sent with PostWebMessageAsJson instead of PostWebMessageAsString.
    channel.dispatch({ event: 'a.b' });
    await flush();
    assert.deepEqual(kinds, ['parseError']);
    bridge.close();
  });
});

describe('detectTransport', () => {
  test('picks the transport of each environment', () => {
    assert.equal(detectTransport({ global: webkitGlobal().global })?.kind, 'webkit');
    assert.equal(detectTransport({ global: androidGlobal().global })?.kind, 'android');
    assert.equal(detectTransport({ global: webview2Global().global })?.kind, 'webview2');
  });

  test('returns undefined outside a WebView', () => {
    assert.equal(detectTransport({ global: {} }), undefined);
    assert.equal(detectTransport(), undefined); // Node.js has none of the platform APIs.
  });

  test('ignores incomplete platform objects', () => {
    const incomplete: Record<string, unknown>[] = [
      { chrome: {} },
      { chrome: { webview: { postMessage() {} } } },
      { webkit: {} },
      { webkit: { messageHandlers: {} } },
      { webkit: { messageHandlers: { slimbridge: { postMessage: 'not a function' } } } },
      { slimbridge: { postMessage() {} } },
      { slimbridge: 'not an object' },
    ];
    for (const global of incomplete) assert.equal(detectTransport({ global }), undefined, JSON.stringify(global));
  });

  test('looks for the configured name', () => {
    assert.equal(detectTransport({ global: webkitGlobal('myApp').global }), undefined);
    assert.equal(detectTransport({ global: webkitGlobal('myApp').global, name: 'myApp' })?.kind, 'webkit');
    assert.equal(detectTransport({ global: androidGlobal('myApp').global, name: 'myApp' })?.kind, 'android');
  });

  test('prefers WebKit, then Android, then WebView2', () => {
    const all = { ...webview2Global().global, ...androidGlobal().global, ...webkitGlobal().global };
    assert.equal(detectTransport({ global: all })?.kind, 'webkit');
    const { webkit: _, ...withoutWebKit } = all;
    assert.equal(detectTransport({ global: withoutWebKit })?.kind, 'android');
  });

  test('throws for invalid options', () => {
    assert.throws(() => detectTransport({ global: {}, name: '' }), TypeError);
    assert.throws(() => detectTransport({ global: {}, receiveName: '' }), TypeError);
  });
});
