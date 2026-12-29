import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';
import { pathToFileURL, fileURLToPath } from 'node:url';
import vm from 'node:vm';

import { buildShim, findStaleCopies, JS_DIR, SHIM_SIZE_BUDGET } from '../scripts/shim-build.ts';
import { flush } from './mock-transport.ts';

const shim = await buildShim();

/**
 * The mapped build the behavior tests run (#203): the production build plus
 * an inline source map. The tests write it to js/shim-coverage.js and run it
 * with that filename, so c8 maps the vm coverage back to the sources
 * (`src/...`, `shim/entry.ts`) instead of the minified bundle. The file must
 * sit directly under js/: c8 resolves the map's sources relative to the
 * script's directory, and js/ is where they resolve to the real sources.
 */
const coverageShim = await buildShim({ sourcemap: true });
const SHIM_COVERAGE_PATH = fileURLToPath(new URL('shim-coverage.js', JS_DIR));
await writeFile(SHIM_COVERAGE_PATH, coverageShim, 'utf8');

/** The shim's API, as the page sees it (objects come from the context's realm). */
interface ShimApi {
  /** The bridge the shim created for the page, or `undefined` when it could not create one. */
  bridge: ShimBridge | undefined;
  createBridge(options: { transport: StubTransport; onDiagnostic?: (diagnostic: { kind: string }) => void }): {
    call(method: string, params?: object, options?: { timeout?: number }): Promise<unknown>;
    on(event: string, listener: (data: unknown) => void): () => void;
    close(): void;
    whenConnected(): Promise<void>;
    readonly state: string;
  };
  BridgeError: new (...args: never[]) => Error & { code: number };
  ErrorCode: Record<string, number>;
  DEFAULT_MAX_MESSAGE_SIZE: number;
  DEFAULT_TIMEOUT: number;
  DEFAULT_HANDSHAKE_TIMEOUT: number;
  protocolVersions: readonly number[];
  detectTransport(): (StubTransport & { kind: string }) | undefined;
  createWebKitTransport: unknown;
  createAndroidTransport: unknown;
  createWebView2Transport: unknown;
}

/** A bridge the shim created for the page, as the page sees it. */
interface ShimBridge {
  call(method: string, params?: object, options?: { timeout?: number }): Promise<unknown>;
  on(event: string, listener: (data: unknown) => void): () => void;
  handle(method: string, handler: (params: object) => unknown): () => void;
  emit(event: string, data?: unknown): void;
  close(): void;
  readonly closed: boolean;
  readonly state: string;
  onStateChange(listener: (state: string) => void): () => void;
  whenConnected(): Promise<void>;
  readonly protocolVersion: number | undefined;
  readonly nativeVersions: readonly number[] | undefined;
}

interface StubTransport {
  send(message: string): void;
  onMessage(listener: (message: string) => void): () => void;
}

/**
 * Runs the shim in a fresh context, like a native adapter injecting it into a
 * page. A page provides the timer globals (a bare vm context does not), and
 * the bridge needs them for a call's timeout.
 */
function runShim(context: vm.Context): void {
  // The filename is what c8 maps the coverage back through (see
  // coverageShim above); the artifact tests below assert on `shim`, the
  // production build, which differs from the mapped build only by the
  // trailing source map comment.
  vm.runInContext(coverageShim, context, { filename: SHIM_COVERAGE_PATH });
}

function inject(
  context: vm.Context = vm.createContext({ setTimeout, clearTimeout }),
): { context: vm.Context; api: ShimApi } {
  runShim(context);
  return { context, api: vm.runInContext('SlimBridge', context) as ShimApi };
}

/** The hello result that connects a bridge (spec §13.3), for the hello `id`. */
function helloResult(id: string): { id: string; result: { version: number } } {
  return { id, result: { version: 1 } };
}

function stubTransport(): { transport: StubTransport; sent: string[]; deliver: (message: unknown) => void } {
  const sent: string[] = [];
  let listener: ((message: string) => void) | undefined;
  return {
    sent,
    transport: {
      send: (message) => {
        sent.push(message);
      },
      onMessage: (l) => {
        listener = l;
        return () => {
          listener = undefined;
        };
      },
    },
    deliver: (message) => listener?.(JSON.stringify(message)),
  };
}

/**
 * A message channel object, as the page sees it: the object that Android's
 * `addWebMessageListener` injects, or `window.chrome.webview`.
 */
function messageChannel(): { object: object; sent: string[]; deliver: (message: unknown) => void } {
  const sent: string[] = [];
  const listeners = new Set<(event: { data: string }) => void>();
  return {
    sent,
    object: {
      postMessage: (text: string) => void sent.push(text),
      addEventListener: (_type: string, listener: (event: { data: string }) => void) => void listeners.add(listener),
      removeEventListener: (_type: string, listener: (event: { data: string }) => void) => void listeners.delete(listener),
    },
    deliver: (message) => {
      for (const listener of [...listeners]) listener({ data: JSON.stringify(message) });
    },
  };
}

/**
 * Loads another, independent copy of the shim into the page under another
 * global name, like a page that also bundles its own copy of the package:
 * the copies share the page but none of their module state.
 */
function loadCopy(context: vm.Context, name: string): ShimApi {
  const parts = coverageShim.split('"SlimBridge"');
  assert.equal(parts.length, 3, 'Expected the shim to name its global twice');
  // No filename here: the edited text no longer lines up with the source map,
  // and a vm script without a filename gets no file URL, so c8 drops this
  // copy's coverage. The copy runs the same code as the mapped build, whose
  // coverage the injected shims already record.
  vm.runInContext(parts.join(JSON.stringify(name)), context);
  return vm.runInContext(name, context) as ShimApi;
}

describe('shim artifact', () => {
  test('is one script with no module syntax or runtime dependency', () => {
    assert.doesNotMatch(shim, /\brequire\s*\(/);
    assert.doesNotMatch(shim, /\bimport\s*[({"'*]|\bimport\s+\w/);
    assert.doesNotMatch(shim, /\bexport\s*[{*]|\bexport\s+(?:default|const|function|class)\b/);
    // A classic script (not a module) in a page-like context (built-ins plus the
    // timer globals; see inject()).
    assert.doesNotThrow(() => inject());
  });

  test('names the package and protocol versions in its header', () => {
    const header = shim.slice(0, shim.indexOf('*/') + 2);
    assert.match(header, /^\/\*! SlimBridge shim \d+\.\d+\.\d+\S* \| protocol versions: 1 \|/);
  });

  test('is within its size budget', () => {
    assert.ok(Buffer.byteLength(shim, 'utf8') <= SHIM_SIZE_BUDGET);
  });

  test('the mapped test build is the production build plus its source map', () => {
    // The behavior tests run the mapped build; this keeps it from silently
    // diverging from the shipped artifact. The inline source map must be the
    // only difference: a trailing comment after the production text.
    assert.ok(coverageShim.startsWith(shim), 'Expected the mapped build to start with the production build');
    assert.match(coverageShim.slice(shim.length), /^\/\/# sourceMappingURL=data:[^\r\n]+\r?\n?$/);
  });

  test('fails the build when over the size budget', async () => {
    await assert.rejects(buildShim({ sizeBudget: 100 }), /over its size budget of 100 bytes/);
  });
});

describe('globalThis.SlimBridge', () => {
  test('exposes the API and the protocol versions', () => {
    const { api } = inject();
    assert.equal(typeof api.createBridge, 'function');
    assert.equal(typeof api.BridgeError, 'function');
    assert.equal(api.ErrorCode['MethodNotFound'], -32601);
    assert.equal(api.DEFAULT_MAX_MESSAGE_SIZE, 1_048_576);
    assert.equal(api.DEFAULT_TIMEOUT, 30_000);
    assert.equal(api.DEFAULT_HANDSHAKE_TIMEOUT, 10_000);
    assert.equal(api.ErrorCode['NotConnected'], -32004);
    assert.equal(api.ErrorCode['UnsupportedProtocolVersion'], -32005);
    assert.deepEqual([...api.protocolVersions], [1]);
    assert.ok(Object.isFrozen(api.protocolVersions));
    assert.ok(Object.isFrozen(api));
    for (const name of ['detectTransport', 'createWebKitTransport', 'createAndroidTransport', 'createWebView2Transport']) {
      assert.equal(typeof api[name as keyof ShimApi], 'function', name);
    }
  });

  test('detects the platform transport of the page it is injected into', async () => {
    const posted: string[] = [];
    const context = vm.createContext({
      webkit: { messageHandlers: { slimbridge: { postMessage: (text: string) => void posted.push(text) } } },
      setTimeout,
      clearTimeout,
    });
    const { api } = inject(context);
    assert.equal(inject().api.detectTransport(), undefined);
    const transport = api.detectTransport();
    assert.equal(transport?.kind, 'webkit');
    // The shim's own bridge already listens on the channel, so a page-created
    // bridge on the same channel is refused (one bridge per page).
    assert.throws(() => api.createBridge({ transport: transport as StubTransport }), /already in use/);
  });

  test('cannot be replaced by the page', () => {
    const { context, api } = inject();
    vm.runInContext('globalThis.SlimBridge = 1;', context);
    assert.equal(vm.runInContext('SlimBridge', context), api);
  });

  test('keeps the first shim when injected again', () => {
    const { context, api } = inject();
    assert.doesNotThrow(() => runShim(context));
    assert.equal(vm.runInContext('SlimBridge', context), api);
  });

  test('leaves an existing SlimBridge global alone', () => {
    const context = vm.createContext({});
    vm.runInContext('globalThis.SlimBridge = "page";', context);
    runShim(context);
    assert.equal(vm.runInContext('SlimBridge', context), 'page');
  });

  test('round-trips a call, an error, and an event over a transport', async () => {
    const { api } = inject();
    const { transport, sent, deliver } = stubTransport();
    const bridge = api.createBridge({ transport });
    deliver(helloResult((JSON.parse(sent[0] ?? '') as { id: string }).id));

    const call = bridge.call('demo.echo', { text: 'hi' });
    const request = JSON.parse(sent[1] ?? '') as { id: string; method: string; params: unknown };
    assert.equal(request.method, 'demo.echo');
    assert.deepEqual(request.params, { text: 'hi' });
    deliver({ id: request.id, result: { text: 'hi' } });
    assert.equal(((await call) as { text: string }).text, 'hi');

    const failing = bridge.call('demo.fail');
    const failingRequest = JSON.parse(sent[2] ?? '') as { id: string };
    deliver({ id: failingRequest.id, error: { code: 1001, message: 'Denied' } });
    const error = await failing.then(
      () => assert.fail('Expected the call to reject'),
      (reason: unknown) => reason,
    );
    assert.ok(error instanceof api.BridgeError);
    assert.equal((error as { code: number }).code, 1001);

    const received: unknown[] = [];
    bridge.on('demo.changed', (data) => received.push(data));
    deliver({ event: 'demo.changed', data: { value: 1 } });
    await flush();
    assert.equal(received.length, 1);
    assert.equal((received[0] as { value: number }).value, 1);
  });

  test('a call whose timeout ends rejects with -32001, and its late response is dropped', async () => {
    const { api } = inject();
    const { sent, transport, deliver } = stubTransport();
    const bridge = api.createBridge({ transport });
    deliver(helloResult((JSON.parse(sent[0] ?? '') as { id: string }).id));
    const error = await bridge.call('demo.slow', undefined, { timeout: 10 }).then(
      () => assert.fail('Expected the call to reject'),
      (reason: unknown) => reason,
    );
    assert.ok(error instanceof api.BridgeError);
    assert.equal((error as { code: number }).code, -32001);

    // A response to the timed-out call is dropped, and cannot settle a new call.
    const lateId = (JSON.parse(sent[1] ?? '') as { id: string }).id;
    let settled = false;
    const next = bridge
      .call('demo.next', undefined, { timeout: 50 })
      .then(
        (value: unknown) => {
          settled = true;
          return `resolved: ${String(value)}`;
        },
        (reason: unknown) => {
          settled = true;
          return `rejected: ${(reason as { code: number }).code}`;
        },
      );
    deliver({ id: lateId, result: 'late' });
    deliver({ id: 'no-such-id', result: 'unknown' });
    await flush();
    assert.equal(settled, false); // The late response settled nothing.
    assert.equal(await next, 'rejected: -32001');
  });
});

describe('the page bridge (SlimBridge.bridge)', () => {
  /** The context globals of each built-in transport, for the vm contexts below. */
  const webkitGlobals = (posted: string[]) => ({
    webkit: { messageHandlers: { slimbridge: { postMessage: (text: string) => void posted.push(text) } } },
    setTimeout,
    clearTimeout,
  });

  test('starts on the WebKit transport and connects after the hello result', async () => {
    const posted: string[] = [];
    // The WebKit transport delivers by calling window.__slimbridgeReceive, which
    // it installs in the page's context while the bridge listens.
    const context = vm.createContext(webkitGlobals(posted));
    const { api } = inject(context);
    const bridge = api.bridge;
    assert.ok(bridge, 'Expected the shim to create the page bridge');
    assert.equal(bridge.state, 'connecting');
    const connecting = bridge.whenConnected();

    const hello = JSON.parse(posted[0] ?? '') as { id: string; method: string; params: { versions: number[] } };
    assert.equal(hello.method, 'slimbridge.hello');
    assert.deepEqual(hello.params.versions, [1]);
    vm.runInContext(`__slimbridgeReceive(${JSON.stringify(JSON.stringify(helloResult(hello.id)))})`, context);
    await connecting;
    assert.equal(bridge.state, 'connected');
    assert.equal(bridge.protocolVersion, 1);

    const call = bridge.call('demo.echo', { text: 'hi' });
    const request = JSON.parse(posted[1] ?? '') as { id: string; method: string; params: unknown };
    assert.equal(request.method, 'demo.echo');
    vm.runInContext(
      `__slimbridgeReceive(${JSON.stringify(JSON.stringify({ id: request.id, result: { text: 'hi' } }))})`,
      context,
    );
    // The result object comes from the page's realm, so compare its members.
    assert.equal((await call as { text: string }).text, 'hi');
  });

  test('starts on the Android transport and connects after the hello result', async () => {
    const channel = messageChannel();
    const context = vm.createContext({ slimbridge: channel.object, setTimeout, clearTimeout });
    const { api } = inject(context);
    const bridge = api.bridge;
    assert.ok(bridge, 'Expected the shim to create the page bridge');
    assert.equal(bridge.state, 'connecting');
    const connecting = bridge.whenConnected();

    const hello = JSON.parse(channel.sent[0] ?? '') as { id: string; method: string };
    assert.equal(hello.method, 'slimbridge.hello');
    channel.deliver(helloResult(hello.id));
    await connecting;
    assert.equal(bridge.state, 'connected');
    assert.equal(bridge.protocolVersion, 1);

    const call = bridge.call('demo.echo', { text: 'hi' });
    const request = JSON.parse(channel.sent[1] ?? '') as { id: string; method: string; params: unknown };
    assert.equal(request.method, 'demo.echo');
    channel.deliver({ id: request.id, result: { text: 'hi' } });
    // The result object comes from the page's realm, so compare its members.
    assert.equal((await call as { text: string }).text, 'hi');
  });

  test('starts on the WebView2 transport and connects after the hello result', async () => {
    const channel = messageChannel();
    const context = vm.createContext({ chrome: { webview: channel.object }, setTimeout, clearTimeout });
    const { api } = inject(context);
    const bridge = api.bridge;
    assert.ok(bridge, 'Expected the shim to create the page bridge');
    assert.equal(bridge.state, 'connecting');
    const connecting = bridge.whenConnected();

    const hello = JSON.parse(channel.sent[0] ?? '') as { id: string; method: string };
    assert.equal(hello.method, 'slimbridge.hello');
    channel.deliver(helloResult(hello.id));
    await connecting;
    assert.equal(bridge.state, 'connected');

    const call = bridge.call('demo.echo');
    const request = JSON.parse(channel.sent[1] ?? '') as { id: string };
    channel.deliver({ id: request.id, result: 'ok' });
    assert.equal(await call, 'ok');
  });

  test('ignores a small ambient test hook: a message over the hook is still queued', async () => {
    const posted: string[] = [];
    // The page defines the internal test hook with a small bound before the
    // shim runs. The bridge the shim initializes must not read it: only
    // SlimBridge.__createBridgeForTesting lowers the bound, so the fixed
    // spec bound applies and an otherwise valid queued message is retained.
    const context = vm.createContext({
      __slimbridgeTestHooks: { queueLimitBytes: 100 },
      ...webkitGlobals(posted),
    });
    const { api } = inject(context);
    const bridge = api.bridge;
    assert.ok(bridge, 'Expected the shim to create the page bridge');
    bridge.emit('qb.ambient', 'a'.repeat(200)); // 232 bytes: over the ambient 100, within the fixed bound
    const hello = JSON.parse(posted[0] ?? '') as { id: string };
    vm.runInContext(`__slimbridgeReceive(${JSON.stringify(JSON.stringify(helloResult(hello.id)))})`, context);
    await bridge.whenConnected();
    // The event was queued under the fixed bound and flushed, not dropped by
    // the ambient hook.
    const flushed = JSON.parse(posted[1] ?? '') as { event?: string };
    assert.equal(flushed.event, 'qb.ambient');
  });

  test('is unavailable at once, without waiting, when no platform transport exists', async () => {
    const { api } = inject();
    assert.ok(Object.isFrozen(api));
    const bridge = api.bridge;
    assert.ok(bridge, 'Expected the shim to expose a bridge even without a transport');
    assert.equal(bridge.state, 'unavailable');
    assert.equal(bridge.closed, false);
    assert.equal(bridge.protocolVersion, undefined);
    assert.equal(bridge.nativeVersions, undefined);

    // It ends the handshake wait immediately (spec §13.5), not after 10 seconds.
    const started = Date.now();
    const error = await bridge.whenConnected().then(
      () => assert.fail('Expected whenConnected to reject'),
      (reason: unknown) => reason,
    );
    assert.ok(Date.now() - started < 1_000, 'Expected the bridge to fail fast, without the handshake wait');
    assert.ok(error instanceof api.BridgeError);
    assert.equal((error as { code: number }).code, -32004);

    // Calls reject the same way; events are dropped without throwing.
    const callError = await bridge.call('demo.echo').then(
      () => assert.fail('Expected the call to reject'),
      (reason: unknown) => reason,
    );
    assert.equal((callError as { code: number }).code, -32004);
    assert.doesNotThrow(() => bridge.emit('demo.changed'));

    // Registrations are accepted but never fire, and close() settles the bridge.
    const received: unknown[] = [];
    assert.doesNotThrow(() => bridge.on('demo.changed', (data) => void received.push(data)));
    assert.doesNotThrow(() => bridge.handle('demo.ping', () => 'pong'));
    bridge.close();
    assert.equal(bridge.closed, true);
    assert.equal(received.length, 0);
    const closedError = await bridge.whenConnected().then(
      () => assert.fail('Expected whenConnected to reject'),
      (reason: unknown) => reason,
    );
    assert.equal((closedError as { code: number }).code, -32002);
    assert.throws(() => bridge.emit('demo.changed'));
  });

  test('checks arguments like createBridge when no platform transport exists', async () => {
    const bridge = inject().api.bridge;
    assert.ok(bridge, 'Expected the shim to expose a bridge even without a transport');
    // Errors come from the page's realm, so they are matched by name, not by class.
    const rejection = (promise: Promise<unknown>): Promise<{ name: string; code?: number }> =>
      promise.then(
        () => assert.fail('Expected the call to reject'),
        (reason: unknown) => reason as { name: string; code?: number },
      );
    const typeError = { name: 'TypeError' };
    const anyBridge = bridge as unknown as Record<string, (...args: unknown[]) => unknown>;

    // call: invalid or reserved method names, options, and params reject with
    // the same errors as createBridge, not with -32004.
    for (const method of ['bad', 'demo.Bad', '', 42, 'slimbridge.hello']) {
      assert.equal((await rejection(anyBridge.call!(method) as Promise<unknown>)).name, 'TypeError', String(method));
    }
    assert.equal((await rejection(anyBridge.call!('demo.echo', undefined, 5) as Promise<unknown>)).name, 'TypeError');
    assert.equal((await rejection(bridge.call('demo.echo', undefined, { timeout: -1 }))).name, 'RangeError');
    assert.equal(
      (await rejection(anyBridge.call!('demo.echo', undefined, { signal: {} }) as Promise<unknown>)).name,
      'TypeError',
    );
    for (const params of [[1], 'text', { toJSON: () => 'text' }, { toJSON: () => { throw new Error('no'); } }]) {
      assert.equal((await rejection(anyBridge.call!('demo.echo', params) as Promise<unknown>)).name, 'TypeError');
    }
    // An aborted signal rejects with -32002 before -32004, as on any bridge.
    const controller = new AbortController();
    controller.abort();
    assert.equal(
      (await rejection(anyBridge.call!('demo.echo', undefined, { signal: controller.signal }) as Promise<unknown>)).code,
      -32002,
    );
    // Valid arguments still reject with -32004.
    assert.equal((await rejection(bridge.call('demo.echo', { a: 1 }, { timeout: 5 }))).code, -32004);

    // on / handle / onStateChange: invalid or reserved names and non-functions throw.
    assert.throws(() => bridge.on('bad', () => {}), typeError);
    assert.throws(() => bridge.on('slimbridge.ready', () => {}), typeError);
    assert.throws(() => anyBridge.on!('demo.changed', 42), typeError);
    assert.throws(() => bridge.handle('bad', () => 'pong'), typeError);
    assert.throws(() => bridge.handle('slimbridge.hello', () => 'pong'), typeError);
    assert.throws(() => anyBridge.handle!('demo.ping', 42), typeError);
    assert.throws(() => anyBridge.onStateChange!(42), typeError);
    assert.doesNotThrow(() => bridge.onStateChange(() => {}));

    // handle: a second handler for the same method throws, until the first is removed.
    const remove = bridge.handle('demo.ping', () => 'pong');
    assert.throws(() => bridge.handle('demo.ping', () => 'pong'), { name: 'Error', message: /already registered/ });
    remove();
    assert.doesNotThrow(() => bridge.handle('demo.ping', () => 'pong'));

    // emit: invalid or reserved names, and data with no JSON form, throw.
    assert.throws(() => bridge.emit('bad'), typeError);
    assert.throws(() => bridge.emit('slimbridge.ready'), typeError);
    assert.throws(() => bridge.emit('demo.changed', { toJSON: () => { throw new Error('no'); } }), typeError);
    assert.throws(() => bridge.emit('demo.changed', 1n), typeError);
    assert.throws(() => bridge.emit('demo.changed', () => {}), typeError);
    assert.doesNotThrow(() => bridge.emit('demo.changed', { a: 1 }));

    // After close(), handle accepts a duplicate (it is a no-op, as on createBridge),
    // and call and emit report the closed bridge first.
    bridge.close();
    assert.doesNotThrow(() => bridge.handle('demo.ping', () => 'pong'));
    assert.equal((await rejection(anyBridge.call!('bad') as Promise<unknown>)).code, -32002);
    assert.throws(() => bridge.emit('bad'), { code: -32002 });
  });

  test('a page creates its own bridge when the platform API appears after injection', async () => {
    const posted: string[] = [];
    const sandbox = { setTimeout, clearTimeout } as Record<string, unknown>;
    const context = vm.createContext(sandbox);
    const { api } = inject(context);
    const pageBridge = api.bridge;
    assert.ok(pageBridge, 'Expected the shim to expose a bridge even without a transport');
    assert.equal(pageBridge.state, 'unavailable');

    // The host registers its channel only after the shim ran (spec §13.4: the
    // native side attaches after the JS side starts), and the host's ready
    // signal reaches no channel, so the shim's bridge stays unavailable.
    sandbox.webkit = { messageHandlers: { slimbridge: { postMessage: (text: string) => void posted.push(text) } } };
    assert.equal(pageBridge.state, 'unavailable', 'The shim does not re-detect after injection');

    // The page creates its bridge on the channel that appeared; the native
    // side answers its hello, so it connects without another slimbridge.ready.
    const transport = api.detectTransport();
    assert.equal(transport?.kind, 'webkit');
    const bridge = api.createBridge({ transport: transport as StubTransport });
    assert.equal(bridge.state, 'connecting');
    assert.equal(posted.length, 1, 'The sentinel bridge never sent a hello; this is the first one');
    const connecting = bridge.whenConnected();
    const hello = JSON.parse(posted[0] ?? '') as { id: string; method: string };
    assert.equal(hello.method, 'slimbridge.hello');
    vm.runInContext(`__slimbridgeReceive(${JSON.stringify(JSON.stringify(helloResult(hello.id)))})`, context);
    await connecting;
    assert.equal(bridge.state, 'connected');

    const call = bridge.call('demo.echo');
    const request = JSON.parse(posted[1] ?? '') as { id: string };
    vm.runInContext(`__slimbridgeReceive(${JSON.stringify(JSON.stringify({ id: request.id, result: 'ok' }))})`, context);
    assert.equal(await call, 'ok');
    assert.equal(pageBridge.state, 'unavailable', 'The shim bridge is unchanged by the new one');
    bridge.close();
  });

  test('is created only by the first shim, when the page has a transport', () => {
    const channel = messageChannel();
    const context = vm.createContext({ slimbridge: channel.object, setTimeout, clearTimeout });
    const { context: page, api } = inject(context);
    const bridge = api.bridge;
    assert.ok(bridge, 'Expected the shim to create the page bridge');
    assert.equal(channel.sent.length, 1, 'The first hello');

    // A second injection is a no-op: same API, same bridge, no new hello.
    assert.doesNotThrow(() => runShim(page));
    assert.equal(vm.runInContext('SlimBridge', page), api);
    assert.equal(vm.runInContext('SlimBridge.bridge', page), bridge);
    assert.equal(channel.sent.length, 1, 'The second shim must not start a second bridge');
  });

  test('is missing, without throwing, when another library copy already owns the channel', () => {
    const channel = messageChannel();
    const context = vm.createContext({ slimbridge: channel.object, setTimeout, clearTimeout });
    // Like a bundled copy of the package whose bridge starts before the shim is
    // injected: the copy is itself a shim, so its page bridge takes the channel.
    const copy = loadCopy(context, 'SlimBridgeCopy');
    const copyBridge = copy.bridge;
    assert.ok(copyBridge, 'Expected the copy to create the page bridge');

    assert.doesNotThrow(() => runShim(context));
    const api = vm.runInContext('SlimBridge', context) as ShimApi;
    assert.equal(api.bridge, undefined, 'Expected no page bridge from the shim');
    assert.equal(typeof api.createBridge, 'function', 'The rest of the API is still there');

    // The other copy's bridge keeps working on the channel.
    channel.deliver(helloResult('js-1'));
    assert.equal(copyBridge.state, 'connected');
    copyBridge.close();
  });
});

describe('two copies of the library in one page', () => {
  test('share channel ownership and request IDs, across close and reopen', async () => {
    const channel = messageChannel();
    const context = vm.createContext({ slimbridge: channel.object, setTimeout, clearTimeout });
    const { api: first } = inject(context);
    const second = loadCopy(context, 'SlimBridgeCopy');
    assert.notEqual(second.createBridge, first.createBridge);

    // The shim's own bridge is first on the channel, like a page that uses it.
    const firstBridge = first.bridge;
    assert.ok(firstBridge, 'Expected the shim to create the page bridge');
    // The other copy cannot listen on the channel while the first bridge does.
    assert.throws(
      () => second.createBridge({ transport: second.detectTransport() as StubTransport }),
      /already has a listener/,
    );

    assert.equal((JSON.parse(channel.sent[0] ?? '') as { id: string }).id, 'js-1'); // The hello.
    channel.deliver(helloResult('js-1'));
    const outstanding = firstBridge.call('demo.slow');
    assert.equal((JSON.parse(channel.sent[1] ?? '') as { id: string }).id, 'js-2');
    firstBridge.close();
    await outstanding.then(
      () => assert.fail('Expected the call to reject'),
      () => undefined,
    );

    // After the close, the other copy takes over and continues the numbering.
    const diagnostics: string[] = [];
    const secondBridge = second.createBridge({
      transport: second.detectTransport() as StubTransport,
      onDiagnostic: (diagnostic) => diagnostics.push(diagnostic.kind),
    });
    assert.equal((JSON.parse(channel.sent[2] ?? '') as { id: string }).id, 'js-3'); // Its hello.
    channel.deliver(helloResult('js-3'));
    const call = secondBridge.call('demo.echo');
    assert.equal((JSON.parse(channel.sent[3] ?? '') as { id: string }).id, 'js-4');
    // The late response to the closed bridge's call matches nothing.
    channel.deliver({ id: 'js-2', result: 'old' });
    channel.deliver({ id: 'js-4', result: 'new' });
    assert.equal(await call, 'new');
    assert.deepEqual(diagnostics, ['unknownResponse']);

    // And the first copy is refused while the second one listens.
    assert.throws(
      () => first.createBridge({ transport: first.detectTransport() as StubTransport }),
      /already has a listener/,
    );
    secondBridge.close();
  });

  test('share the channel state under the names a bundled copy of the package reads', () => {
    // The shim build shortens internal property names; the channel state is
    // shared with copies built without it (src/channels.ts), so its names stay.
    const channel = messageChannel();
    const context = vm.createContext({ slimbridge: channel.object, setTimeout, clearTimeout });
    const { api } = inject(context);
    const state = vm.runInContext('globalThis[Symbol.for("slimbridge.channels.v1")]', context) as Record<string, unknown>;
    assert.deepEqual(Object.keys(state).sort(), ['channels', 'listening', 'nextIds']);
    const realm = (name: string): unknown => vm.runInContext(name, context);
    assert.ok(state['channels'] instanceof (realm('WeakMap') as WeakMapConstructor));
    assert.ok(state['listening'] instanceof (realm('WeakSet') as WeakSetConstructor));
    assert.ok(state['nextIds'] instanceof (realm('WeakMap') as WeakMapConstructor));
    // The page bridge is listening on the channel, and sent its hello as request 1.
    assert.equal((state['listening'] as WeakSet<object>).has(channel.object), true);
    assert.equal((state['nextIds'] as WeakMap<object, number>).get(channel.object), 2);
    api.bridge?.close();
  });

  test('keep separate state in separate pages', async () => {
    const pages = [messageChannel(), messageChannel()].map((channel) => {
      const { api } = inject(vm.createContext({ slimbridge: channel.object, setTimeout, clearTimeout }));
      // Each shim created the page's bridge on its own channel.
      const bridge = api.bridge as ShimBridge;
      return { channel, bridge, call: bridge.call('demo.echo') };
    });
    for (const { channel, bridge, call } of pages) {
      // Each page numbers from 1: its hello is js-1, and the queued call js-2.
      assert.equal((JSON.parse(channel.sent[0] ?? '') as { id: string }).id, 'js-1');
      channel.deliver(helloResult('js-1'));
      assert.equal((JSON.parse(channel.sent[1] ?? '') as { id: string }).id, 'js-2');
      channel.deliver({ id: 'js-2', result: 'ok' });
      assert.equal(await call, 'ok');
      bridge.close();
    }
  });
});

describe('shim copies', () => {
  test('are up to date in the native packages', async () => {
    assert.deepEqual(await findStaleCopies(shim), [], 'Run `npm run build:shim` in js/ and commit the result');
  });

  test('missing or changed copies are reported', async () => {
    const dir = await mkdtemp(join(tmpdir(), 'slimbridge-shim-'));
    try {
      await writeFile(join(dir, 'current.js'), shim, 'utf8');
      await writeFile(join(dir, 'changed.js'), `${shim}\n`, 'utf8');
      const root = pathToFileURL(`${dir}/`);
      assert.deepEqual(await findStaleCopies(shim, root, ['current.js', 'changed.js', 'missing.js']), [
        'changed.js',
        'missing.js',
      ]);
    } finally {
      await rm(dir, { recursive: true, force: true });
    }
  });
});
