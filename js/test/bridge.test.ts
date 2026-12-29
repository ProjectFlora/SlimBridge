import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  BridgeError,
  createBridge,
  DEFAULT_MAX_MESSAGE_SIZE,
  DEFAULT_TIMEOUT,
  ErrorCode,
  type AbortSignalLike,
  type Bridge,
  type BridgeOptions,
  type CallOptions,
  type Diagnostic,
  type Transport,
} from '../src/index.ts';
import { flush, MockTransport } from './mock-transport.ts';

interface Setup {
  bridge: Bridge;
  transport: MockTransport;
  diagnostics: Diagnostic[];
}

/**
 * Creates a bridge on a MockTransport. By default the bridge is `connected`:
 * the hello (`js-2`) is answered, and `sent` is cleared, so the bridge's own
 * requests start at `js-3`. Pass `connect: false` to keep it `connecting`.
 */
function setup(options: Partial<BridgeOptions> & { connect?: boolean } = {}): Setup {
  const { connect = true, ...bridgeOptions } = options;
  const transport = new MockTransport();
  const diagnostics: Diagnostic[] = [];
  const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d), ...bridgeOptions });
  if (connect) {
    transport.answerHello();
    assert.equal(bridge.state, 'connected');
    transport.sent.length = 0;
  }
  return { bridge, transport, diagnostics };
}

function kinds(diagnostics: Diagnostic[]): string[] {
  return diagnostics.map((d) => d.kind);
}

async function rejection(promise: Promise<unknown>): Promise<unknown> {
  try {
    await promise;
  } catch (error) {
    return error;
  }
  assert.fail('Expected the promise to reject');
}

describe('createBridge options', () => {
  test('rejects an invalid idPrefix', () => {
    const transport = new MockTransport();
    for (const idPrefix of ['js 1-', 'x'.repeat(49), 'js-\n']) {
      assert.throws(() => createBridge({ transport, idPrefix }), TypeError, JSON.stringify(idPrefix));
    }
  });

  test('rejects a size limit below 1 MiB', () => {
    const transport = new MockTransport();
    for (const maxMessageSize of [0, DEFAULT_MAX_MESSAGE_SIZE - 1, 1.5e6 + 0.5, Number.NaN]) {
      assert.throws(() => createBridge({ transport, maxMessageSize }), RangeError, String(maxMessageSize));
    }
    createBridge({ transport, maxMessageSize: 2 * DEFAULT_MAX_MESSAGE_SIZE }).close();
  });
});

describe('call', () => {
  test('sends a request and resolves with the result', async () => {
    const { bridge, transport } = setup();
    const promise = bridge.call('camera.takePhoto', { quality: 0.8 });
    assert.deepEqual(transport.lastSent(), { id: 'js-2', method: 'camera.takePhoto', params: { quality: 0.8 } });
    transport.deliverJson({ id: 'js-2', result: { uri: 'file:///tmp/photo.jpg' } });
    assert.deepEqual(await promise, { uri: 'file:///tmp/photo.jpg' });
  });

  test('omits params when none are given', async () => {
    const { bridge, transport } = setup();
    const promise = bridge.call('device.getInfo');
    assert.equal(transport.sent[0], '{"id":"js-2","method":"device.getInfo"}');
    transport.deliverJson({ id: 'js-2', result: null });
    assert.equal(await promise, null);
  });

  test('rejects with a BridgeError for an error response', async () => {
    const { bridge, transport } = setup();
    const promise = bridge.call('camera.takePhoto');
    transport.deliverJson({
      id: 'js-2',
      error: { code: 1001, message: 'Camera permission denied', data: { permission: 'camera' } },
    });
    const error = await rejection(promise);
    assert.ok(error instanceof BridgeError);
    assert.ok(error instanceof Error);
    assert.equal(error.name, 'BridgeError');
    assert.equal(error.code, 1001);
    assert.equal(error.message, 'Camera permission denied');
    assert.equal(error.hasData, true);
    assert.deepEqual(error.data, { permission: 'camera' });
  });

  test('keeps the difference between absent and null error data', async () => {
    const { bridge, transport } = setup();
    const withoutData = bridge.call('a.b');
    const withNull = bridge.call('a.b');
    transport.deliverJson({ id: 'js-2', error: { code: -32601, message: 'Method not found: a.b' } });
    transport.deliverJson({ id: 'js-3', error: { code: 7, message: 'x', data: null } });
    const first = (await rejection(withoutData)) as BridgeError;
    const second = (await rejection(withNull)) as BridgeError;
    assert.equal(first.code, ErrorCode.MethodNotFound);
    assert.equal(first.hasData, false);
    assert.equal(first.data, undefined);
    assert.equal(second.hasData, true);
    assert.equal(second.data, null);
  });

  test('passes unknown reserved codes through unchanged', async () => {
    const { bridge, transport } = setup();
    const promise = bridge.call('a.b');
    transport.deliverJson({ id: 'js-2', error: { code: -32050, message: 'Future error' } });
    assert.equal(((await rejection(promise)) as BridgeError).code, -32050);
  });

  test('correlates responses that arrive out of order', async () => {
    const { bridge, transport } = setup();
    const calls = [bridge.call('a.one'), bridge.call('a.two'), bridge.call('a.three')];
    const ids = transport.sentMessages().map((m) => m['id']);
    assert.deepEqual(ids, ['js-2', 'js-3', 'js-4']);
    transport.deliverJson({ id: 'js-4', result: 3 });
    transport.deliverJson({ id: 'js-2', result: 1 });
    transport.deliverJson({ id: 'js-3', result: 2 });
    assert.deepEqual(await Promise.all(calls), [1, 2, 3]);
  });

  test('never reuses an ID, even after a call settles', async () => {
    const { bridge, transport } = setup({ idPrefix: 'page-' });
    for (let i = 0; i < 5; i++) {
      const promise = bridge.call('a.b');
      transport.deliverJson({ id: transport.lastSent()['id'], result: i });
      assert.equal(await promise, i);
    }
    const ids = transport.sentMessages().map((m) => m['id']);
    // page-1 is the hello.
    assert.deepEqual(ids, ['page-2', 'page-3', 'page-4', 'page-5', 'page-6']);
  });

  test('ignores unknown, duplicate, and late responses, and keeps handling later messages', async () => {
    const { bridge, transport, diagnostics } = setup();
    const first = bridge.call('a.b');
    transport.deliverJson({ id: 'js-100', result: 'unknown' });
    transport.deliverJson({ id: 'native-1', result: 'other side' });
    transport.deliverJson({ id: 'js-2', result: 'first' });
    transport.deliverJson({ id: 'js-2', result: 'duplicate' });
    transport.deliverJson({ id: 'js-2', error: { code: 1, message: 'late error' } });
    assert.equal(await first, 'first');

    const second = bridge.call('a.b');
    transport.deliverJson({ id: 'js-3', result: 'second' });
    assert.equal(await second, 'second');
    assert.deepEqual(kinds(diagnostics), ['unknownResponse', 'unknownResponse', 'unknownResponse', 'unknownResponse']);
  });

  test('rejects invalid method names with a TypeError and sends nothing', async () => {
    const { bridge, transport } = setup();
    for (const method of ['getInfo', 'Device.getInfo', 'a.b\n', '', 'slimbridge.hello']) {
      assert.ok((await rejection(bridge.call(method))) instanceof TypeError, method);
    }
    assert.ok((await rejection(bridge.call(5 as unknown as string))) instanceof TypeError);
    assert.deepEqual(transport.sent, []);
  });

  test('rejects params that are not a JSON object with a TypeError', async () => {
    const { bridge, transport } = setup();
    const invalid: unknown[] = [null, [1], 'x', 5, new Date(0), { toJSON: () => [1] }, { n: 1n }];
    for (const params of invalid) {
      assert.ok((await rejection(bridge.call('a.b', params as object))) instanceof TypeError, String(params));
    }
    assert.deepEqual(transport.sent, []);
  });

  test('accepts class instances and null-prototype objects that serialize to objects', async () => {
    class Point {
      x = 1;
      y = 2;
    }
    const { bridge, transport } = setup();
    bridge.call('a.b', new Point()).catch(() => {});
    bridge.call('a.b', Object.assign(Object.create(null) as object, { z: 3 })).catch(() => {});
    assert.deepEqual(
      transport.sentMessages().map((m) => m['params']),
      [{ x: 1, y: 2 }, { z: 3 }],
    );
    bridge.close();
  });

  test('rejects with the transport error when send throws, and forgets the call', async () => {
    const { bridge, transport, diagnostics } = setup();
    const failure = new Error('transport down');
    transport.failNextSend = failure;
    assert.equal(await rejection(bridge.call('a.b')), failure);
    transport.deliverJson({ id: 'js-2', result: 1 });
    assert.deepEqual(kinds(diagnostics), ['unknownResponse']);
  });

  test('rejects an oversized request locally with -32003 and sends nothing', async () => {
    const { bridge, transport } = setup();
    const error = await rejection(bridge.call('a.b', { blob: 'x'.repeat(DEFAULT_MAX_MESSAGE_SIZE) }));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.MessageTooLarge);
    assert.deepEqual(transport.sent, []);
  });

  test('accepts a request of exactly the size limit', async () => {
    const { bridge, transport } = setup();
    const overhead = '{"id":"js-2","method":"a.b","params":{"s":""}}'.length;
    bridge.call('a.b', { s: 'x'.repeat(DEFAULT_MAX_MESSAGE_SIZE - overhead) }).catch(() => {});
    assert.equal(transport.sent[0]?.length, DEFAULT_MAX_MESSAGE_SIZE);
    bridge.close();
  });

  test('measures the size in UTF-8 bytes', async () => {
    const { bridge, transport } = setup();
    // About 0.4 Mi code units, but 3 bytes each in UTF-8: over 1 MiB.
    const error = await rejection(bridge.call('a.b', { s: '€'.repeat(400_000) }));
    assert.equal((error as BridgeError).code, ErrorCode.MessageTooLarge);
    assert.deepEqual(transport.sent, []);
  });

  test('rejects a too-deep request locally with -32003 and sends nothing', async () => {
    const { bridge, transport } = setup();
    // 600 levels of arrays, over the 512-level limit.
    let nested: unknown = 1;
    for (let i = 0; i < 600; i++) nested = [nested];
    const error = await rejection(bridge.call('a.b', { x: nested }));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.MessageTooLarge);
    assert.deepEqual(transport.sent, []);
  });
});

describe('call (timeout and cancellation)', () => {
  const wait = (ms: number): Promise<void> => new Promise((resolve) => setTimeout(resolve, ms));

  test('DEFAULT_TIMEOUT is 30 seconds', () => {
    assert.equal(DEFAULT_TIMEOUT, 30_000);
  });

  test('rejects with -32001 when no response arrives within the timeout', async () => {
    const { bridge, transport } = setup();
    const promise = bridge.call('a.b', undefined, { timeout: 30 });
    const error = await rejection(promise);
    assert.ok(error instanceof BridgeError);
    assert.ok(error instanceof Error);
    assert.equal(error.name, 'BridgeError');
    assert.equal(error.code, ErrorCode.Timeout);
    assert.match(error.message, /30 ms/);
    assert.deepEqual(transport.sent, ['{"id":"js-2","method":"a.b"}']);
  });

  test('resolves a response that arrives before the timeout', async () => {
    const { bridge, transport } = setup();
    const promise = bridge.call('a.b', undefined, { timeout: 100 });
    await wait(10);
    transport.deliverJson({ id: 'js-2', result: 'on time' });
    assert.equal(await promise, 'on time');
  });

  test('drops a response that arrives after the timeout, and keeps working', async () => {
    const { bridge, transport, diagnostics } = setup();
    const error = await rejection(bridge.call('a.b', undefined, { timeout: 20 }));
    assert.equal((error as BridgeError).code, ErrorCode.Timeout);
    transport.deliverJson({ id: 'js-2', result: 'late' });
    assert.deepEqual(kinds(diagnostics), ['unknownResponse']);
    const second = bridge.call('a.b');
    transport.deliverJson({ id: 'js-3', result: 'ok' });
    assert.equal(await second, 'ok');
  });

  test('does not reuse the id of a timed-out call', async () => {
    const { bridge, transport } = setup();
    await rejection(bridge.call('a.b', undefined, { timeout: 10 }));
    const second = bridge.call('a.b');
    assert.equal(transport.lastSent()['id'], 'js-3');
    transport.deliverJson({ id: 'js-3', result: 2 });
    assert.equal(await second, 2);
  });

  test('rejects an already-aborted signal with -32002, without sending or consuming an id', async () => {
    const { bridge, transport } = setup();
    const controller = new AbortController();
    controller.abort();
    const error = await rejection(bridge.call('a.b', undefined, { signal: controller.signal }));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.deepEqual(transport.sent, []);
    const next = bridge.call('a.b');
    assert.equal(transport.lastSent()['id'], 'js-2'); // the aborted call consumed no id
    transport.deliverJson({ id: 'js-2', result: 1 });
    assert.equal(await next, 1);
  });

  test('rejects a signal aborted while serializing params, without sending or consuming an id', async () => {
    const { bridge, transport } = setup();
    const controller = new AbortController();
    const params = {
      get value() {
        controller.abort();
        return 1;
      },
    };
    const error = await rejection(bridge.call('a.b', params, { signal: controller.signal, timeout: 0 }));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.deepEqual(transport.sent, []);
    const next = bridge.call('a.b');
    assert.equal(transport.lastSent()['id'], 'js-2'); // the aborted call consumed no id
    transport.deliverJson({ id: 'js-2', result: 1 });
    assert.equal(await next, 1);
  });

  test('rejects with -32002 when the signal aborts while pending', async () => {
    const { bridge, transport, diagnostics } = setup();
    const controller = new AbortController();
    const promise = bridge.call('a.b', undefined, { signal: controller.signal, timeout: 10_000 });
    await wait(10);
    controller.abort();
    const error = await rejection(promise);
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.deepEqual(transport.sent, ['{"id":"js-2","method":"a.b"}']);
    transport.deliverJson({ id: 'js-2', result: 'late' });
    assert.deepEqual(kinds(diagnostics), ['unknownResponse']);
  });

  test('one signal cancels every call that uses it', async () => {
    const { bridge } = setup();
    const controller = new AbortController();
    const first = bridge.call('a.one', undefined, { signal: controller.signal, timeout: 10_000 });
    const second = bridge.call('a.two', undefined, { signal: controller.signal, timeout: 10_000 });
    await wait(10);
    controller.abort();
    const [firstError, secondError] = await Promise.all([first, second].map((p) => rejection(p)));
    assert.equal((firstError as BridgeError).code, ErrorCode.Cancelled);
    assert.equal((secondError as BridgeError).code, ErrorCode.Cancelled);
  });

  test('close() beats a pending timeout', async () => {
    const { bridge } = setup();
    const promise = bridge.call('a.b', undefined, { timeout: 500 });
    bridge.close();
    const error = await rejection(promise);
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.match(error.message, /closed/);
  });

  test('timeout 0 waits until the response arrives, without a timeout', async () => {
    const { bridge, transport } = setup();
    let settled = false;
    const promise = bridge
      .call('a.b', undefined, { timeout: 0 })
      .then(
        () => {
          settled = true;
        },
        () => {
          settled = true;
        },
      );
    await wait(50);
    assert.equal(settled, false);
    transport.deliverJson({ id: 'js-2', result: 'late but fine' });
    await promise;
    assert.equal(settled, true);
  });

  test('rejects an invalid timeout with a RangeError and sends nothing', async () => {
    const { bridge, transport } = setup();
    const invalid: unknown[] = [-1, Number.NaN, Number.POSITIVE_INFINITY, 2 ** 31, '30', null, { ms: 30 }];
    for (const timeout of invalid) {
      assert.ok(
        (await rejection(bridge.call('a.b', undefined, { timeout: timeout as number }))) instanceof RangeError,
        String(timeout),
      );
    }
    assert.deepEqual(transport.sent, []);
  });

  test('accepts a timeout at the 2^31-1 ms maximum', async () => {
    const { bridge, transport } = setup();
    bridge.call('a.b', undefined, { timeout: 2 ** 31 - 1 }).catch(() => {});
    assert.equal(transport.sent[0], '{"id":"js-2","method":"a.b"}');
    bridge.close();
  });

  test('rejects a signal that is not an AbortSignal with a TypeError and sends nothing', async () => {
    const { bridge, transport } = setup();
    const invalid: unknown[] = [
      { aborted: true }, // missing the listener methods
      { aborted: false, addEventListener: () => {} }, // missing removeEventListener
      'abort',
      5,
      null,
    ];
    for (const signal of invalid) {
      assert.ok(
        (await rejection(bridge.call('a.b', undefined, { signal: signal as AbortSignalLike }))) instanceof TypeError,
        String(signal),
      );
    }
    assert.deepEqual(transport.sent, []);
  });

  test('rejects options that are not an object with a TypeError and sends nothing', async () => {
    const { bridge, transport } = setup();
    const invalid: unknown[] = ['30', 5, null, true];
    for (const options of invalid) {
      assert.ok(
        (await rejection(bridge.call('a.b', undefined, options as CallOptions))) instanceof TypeError,
        String(options),
      );
    }
    assert.deepEqual(transport.sent, []);
  });

  test('reads the timeout once, so a changing getter cannot disable it', async () => {
    const { bridge, transport } = setup();
    let reads = 0;
    const options: CallOptions = {
      get timeout() {
        reads++;
        return reads < 3 ? 10 : 0; // 0 (no timeout) from the third read on
      },
    };
    const error = await rejection(bridge.call('a.b', undefined, options));
    assert.equal(reads, 1);
    assert.ok(error instanceof BridgeError);
    assert.equal((error as BridgeError).code, ErrorCode.Timeout);
    assert.match((error as BridgeError).message, /10 ms/); // the first read is the one that counts
    assert.deepEqual(transport.sent, ['{"id":"js-2","method":"a.b"}']);
  });

  test('reads the signal once, so a changing getter cannot swap it', async () => {
    const { bridge, transport } = setup();
    const controller = new AbortController();
    let reads = 0;
    const options: CallOptions = {
      timeout: 10,
      get signal() {
        reads++;
        return reads === 1 ? controller.signal : (null as unknown as AbortSignalLike);
      },
    };
    const error = await rejection(bridge.call('a.b', undefined, options));
    assert.equal(reads, 1);
    assert.ok(error instanceof BridgeError);
    assert.equal((error as BridgeError).code, ErrorCode.Timeout);
    assert.deepEqual(transport.sent, ['{"id":"js-2","method":"a.b"}']);
  });

  test('rejects with the thrown error when an options getter throws, instead of throwing synchronously', async () => {
    const { bridge, transport } = setup();
    const thrown = new Error('a getter in options threw');
    let promise: Promise<unknown> | undefined;
    assert.doesNotThrow(() => {
      promise = bridge.call('a.b', undefined, {
        get timeout(): number {
          throw thrown;
        },
      });
    });
    assert.ok(promise);
    assert.equal(await rejection(promise), thrown);
    assert.deepEqual(transport.sent, []);

    assert.doesNotThrow(() => {
      promise = bridge.call('a.b', undefined, {
        get signal(): AbortSignalLike {
          throw thrown;
        },
      });
    });
    assert.ok(promise);
    assert.equal(await rejection(promise), thrown);
    assert.deepEqual(transport.sent, []);
  });

  test('attaches the abort listener once and detaches it when the call settles', async () => {
    const { bridge, transport } = setup();
    const controller = new AbortController();
    const signal = controller.signal;
    let added = 0;
    let removed = 0;
    const add = signal.addEventListener.bind(signal);
    const remove = signal.removeEventListener.bind(signal);
    Object.assign(signal as unknown as Record<string, unknown>, {
      addEventListener: (type: string, listener: unknown, options?: unknown) => {
        added++;
        return add(type, listener as never, options as never);
      },
      removeEventListener: (type: string, listener: unknown) => {
        removed++;
        return remove(type, listener as never);
      },
    });

    const byResponse = bridge.call('a.b', undefined, { signal, timeout: 100 });
    assert.equal(added, 1);
    transport.deliverJson({ id: 'js-2', result: 1 });
    await byResponse;
    assert.equal(removed, 1);

    const byTimeout = bridge.call('a.b', undefined, { signal, timeout: 20 });
    assert.equal(added, 2);
    await rejection(byTimeout);
    assert.equal(removed, 2);

    const byAbort = bridge.call('a.b', undefined, { signal, timeout: 10_000 });
    assert.equal(added, 3);
    await wait(10);
    controller.abort(); // The once listener fires itself; the bridge need not remove it.
    await rejection(byAbort);
    assert.equal(removed, 2);
  });

  test('cleans up the timer and pending call when addEventListener throws', async () => {
    const { bridge, transport, diagnostics } = setup();
    const thrown = new Error('addEventListener threw');
    const signal: AbortSignalLike = {
      aborted: false,
      addEventListener: () => {
        throw thrown;
      },
      removeEventListener: () => {},
    };
    const realSetTimeout = globalThis.setTimeout;
    const realClearTimeout = globalThis.clearTimeout;
    let armed = 0;
    let cleared = 0;
    globalThis.setTimeout = ((handler: () => void, timeout?: number) => {
      armed++;
      return realSetTimeout(handler, timeout);
    }) as typeof setTimeout;
    globalThis.clearTimeout = ((handle: unknown) => {
      cleared++;
      realClearTimeout(handle as Parameters<typeof realClearTimeout>[0]);
    }) as typeof clearTimeout;
    try {
      const promise = bridge.call('a.b', undefined, { signal, timeout: 100 });
      assert.equal(armed, 1);
      assert.equal(await rejection(promise), thrown);
      assert.equal(cleared, 1);
      assert.deepEqual(transport.sent, []);
      // The call is gone: a late response is unknown, not a settlement.
      transport.deliverJson({ id: 'js-2', result: 1 });
      assert.deepEqual(kinds(diagnostics), ['unknownResponse']);
    } finally {
      globalThis.setTimeout = realSetTimeout;
      globalThis.clearTimeout = realClearTimeout;
    }
  });

  test('does not send when registering the abort listener closes the bridge', async () => {
    const { bridge, transport } = setup();
    const signal: AbortSignalLike = {
      aborted: false,
      addEventListener: () => {
        bridge.close();
      },
      removeEventListener: () => {},
    };
    const error = await rejection(bridge.call('a.b', undefined, { signal, timeout: 100 }));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.match(error.message, /closed/);
    assert.deepEqual(transport.sent, []);
  });

  test('detaches a listener a wrapper registers after it closes the bridge', async () => {
    const { bridge, transport } = setup();
    const controller = new AbortController();
    const attached = new Set<unknown>();
    const signal: AbortSignalLike = {
      get aborted(): boolean {
        return controller.signal.aborted;
      },
      addEventListener: (type: string, listener: unknown) => {
        // A wrapper may close first and forward the registration to the real
        // signal afterwards, when close() has already tried to detach it.
        bridge.close();
        attached.add(listener);
        controller.signal.addEventListener(type, listener as never);
      },
      removeEventListener: (type: string, listener: unknown) => {
        attached.delete(listener);
        controller.signal.removeEventListener(type, listener as never);
      },
    };
    const error = await rejection(bridge.call('a.b', undefined, { signal, timeout: 100 }));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.match(error.message, /closed/);
    assert.deepEqual(transport.sent, []);
    assert.equal(attached.size, 0);
  });

  test('cancels without sending when a wrapper aborts before forwarding registration', async () => {
    const { bridge, transport, diagnostics } = setup();
    const controller = new AbortController();
    const retained = new Set<unknown>();
    const signal: AbortSignalLike = {
      get aborted(): boolean {
        return controller.signal.aborted;
      },
      addEventListener: (type: string, listener: unknown, options?: { once?: boolean }) => {
        // A wrapper may abort its underlying controller just before forwarding
        // the registration: the abort event then fires before the real
        // listener exists, so the bridge's listener never runs.
        controller.abort();
        retained.add(listener);
        controller.signal.addEventListener(type, listener as never, options);
      },
      removeEventListener: (type: string, listener: unknown) => {
        retained.delete(listener);
        controller.signal.removeEventListener(type, listener as never);
      },
    };
    // With timeout: 0 the call would otherwise stay pending until close().
    const error = await rejection(bridge.call('a.b', undefined, { signal, timeout: 0 }));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.match(error.message, /aborted/);
    assert.deepEqual(transport.sent, []);
    assert.equal(retained.size, 0);
    // The id was consumed before the cancellation, so a late response for it
    // is unknown, and the bridge keeps working.
    transport.deliverJson({ id: 'js-2', result: 1 });
    assert.deepEqual(kinds(diagnostics), ['unknownResponse']);
    const later = bridge.call('a.c');
    transport.deliverJson({ id: 'js-3', result: 'ok' });
    assert.equal(await later, 'ok');
  });

  test('does not send when the final aborted read closes the bridge', async () => {
    const { bridge, transport } = setup();
    const controller = new AbortController();
    const retained = new Set<unknown>();
    let registered = false;
    const signal: AbortSignalLike = {
      get aborted(): boolean {
        // A late `aborted` read (after registration) may close the bridge
        // and still report that the signal is not aborted.
        if (registered) bridge.close();
        return false;
      },
      addEventListener: (type: string, listener: unknown, options?: { once?: boolean }) => {
        registered = true;
        retained.add(listener);
        controller.signal.addEventListener(type, listener as never, options);
      },
      removeEventListener: (type: string, listener: unknown) => {
        retained.delete(listener);
        controller.signal.removeEventListener(type, listener as never);
      },
    };
    const error = await rejection(bridge.call('a.b', undefined, { signal, timeout: 0 }));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.match(error.message, /closed/);
    assert.deepEqual(transport.sent, []);
    assert.equal(retained.size, 0);
    assert.equal(bridge.closed, true);
  });

  test('a response settles a call even when removeEventListener throws', async () => {
    const { bridge, transport } = setup();
    const signal: AbortSignalLike = {
      aborted: false,
      addEventListener: () => {},
      removeEventListener: () => {
        throw new Error('removeEventListener threw');
      },
    };
    const promise = bridge.call('a.b', undefined, { signal, timeout: 10_000 });
    transport.deliverJson({ id: 'js-2', result: 'ok' });
    assert.equal(await promise, 'ok');
  });

  test('close() rejects every pending call when removeEventListener throws', async () => {
    const { bridge } = setup();
    const throwing: AbortSignalLike = {
      aborted: false,
      addEventListener: () => {},
      removeEventListener: () => {
        throw new Error('removeEventListener threw');
      },
    };
    const controller = new AbortController();
    const first = bridge.call('a.one', undefined, { signal: throwing, timeout: 10_000 });
    const second = bridge.call('a.two', undefined, { signal: controller.signal, timeout: 10_000 });
    bridge.close();
    const [firstError, secondError] = await Promise.all([first, second].map((promise) => rejection(promise)));
    assert.ok(firstError instanceof BridgeError);
    assert.equal(firstError.code, ErrorCode.Cancelled);
    assert.match(firstError.message, /closed/);
    assert.ok(secondError instanceof BridgeError);
    assert.equal(secondError.code, ErrorCode.Cancelled);
    assert.match(secondError.message, /closed/);
  });
});

describe('on (events from the native side)', () => {
  test('delivers events to every listener, in order', () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    bridge.on('network.statusChanged', (data) => received.push(['first', data]));
    bridge.on('network.statusChanged', (data) => received.push(['second', data]));
    transport.deliverJson({ event: 'network.statusChanged', data: { online: false } });
    transport.deliverJson({ event: 'network.statusChanged', data: { online: true } });
    assert.deepEqual(received, [
      ['first', { online: false }],
      ['second', { online: false }],
      ['first', { online: true }],
      ['second', { online: true }],
    ]);
  });

  test('passes undefined for absent data and null for null data', () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    bridge.on('app.didBecomeActive', (data) => received.push(data));
    transport.deliverJson({ event: 'app.didBecomeActive' });
    transport.deliverJson({ event: 'app.didBecomeActive', data: null });
    assert.deepEqual(received, [undefined, null]);
    assert.equal(received.length, 2);
  });

  test('drops events without a listener silently', () => {
    const { transport, diagnostics } = setup();
    transport.deliverJson({ event: 'nobody.listens' });
    assert.deepEqual(diagnostics, []);
    assert.deepEqual(transport.sent, []);
  });

  test('stops delivering after unsubscribe, and unsubscribing twice is harmless', () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    const off = bridge.on('a.b', (data) => received.push(data));
    transport.deliverJson({ event: 'a.b', data: 1 });
    off();
    off();
    transport.deliverJson({ event: 'a.b', data: 2 });
    assert.deepEqual(received, [1]);
  });

  test('an old unsubscribe does not remove a later registration of the same listener', () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    const listener = (data: unknown) => received.push(data);
    const off = bridge.on('a.b', listener);
    off();
    const offAgain = bridge.on('a.b', listener);
    off(); // The old unsubscribe must not remove the new registration.
    transport.deliverJson({ event: 'a.b', data: 1 });
    offAgain();
    transport.deliverJson({ event: 'a.b', data: 2 });
    assert.deepEqual(received, [1]);
  });

  test('adds the same listener only once', () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    const listener = (data: unknown) => received.push(data);
    bridge.on('a.b', listener);
    bridge.on('a.b', listener);
    transport.deliverJson({ event: 'a.b', data: 1 });
    assert.deepEqual(received, [1]);
  });

  test('a throwing listener does not stop the others or later messages', () => {
    const { bridge, transport, diagnostics } = setup();
    const received: unknown[] = [];
    bridge.on('a.b', () => {
      throw new Error('listener failed');
    });
    bridge.on('a.b', (data) => received.push(data));
    transport.deliverJson({ event: 'a.b', data: 1 });
    transport.deliverJson({ event: 'a.b', data: 2 });
    assert.deepEqual(received, [1, 2]);
    assert.deepEqual(kinds(diagnostics), ['listenerError', 'listenerError']);
  });

  test('a listener added during delivery gets the next event, not the current one', () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    bridge.on('a.b', () => {
      bridge.on('a.b', (data) => received.push(data));
    });
    transport.deliverJson({ event: 'a.b', data: 1 });
    transport.deliverJson({ event: 'a.b', data: 2 });
    assert.deepEqual(received, [2]);
  });

  test('rejects invalid and reserved event names', () => {
    const { bridge } = setup();
    for (const event of ['changed', 'A.b', 'slimbridge.ready']) {
      assert.throws(() => bridge.on(event, () => {}), TypeError, event);
    }
  });
});

describe('emit (events to the native side)', () => {
  test('sends an event with or without data', () => {
    const { bridge, transport } = setup();
    bridge.emit('page.visibilityChanged', { visible: true });
    bridge.emit('page.loaded');
    bridge.emit('page.loaded', undefined);
    bridge.emit('page.cleared', null);
    assert.deepEqual(transport.sent, [
      '{"event":"page.visibilityChanged","data":{"visible":true}}',
      '{"event":"page.loaded"}',
      '{"event":"page.loaded"}',
      '{"event":"page.cleared","data":null}',
    ]);
  });

  test('throws a BridgeError for an oversized event and reports it', () => {
    const { bridge, transport, diagnostics } = setup();
    assert.throws(
      () => bridge.emit('page.dump', 'x'.repeat(DEFAULT_MAX_MESSAGE_SIZE)),
      (error: unknown) => error instanceof BridgeError && error.code === ErrorCode.MessageTooLarge,
    );
    assert.deepEqual(transport.sent, []);
    assert.deepEqual(kinds(diagnostics), ['eventTooLarge']);
    assert.equal(diagnostics[0]?.code, ErrorCode.MessageTooLarge);
  });

  test('throws a BridgeError for a too-deep event and reports it', () => {
    const { bridge, transport, diagnostics } = setup();
    // 600 levels of arrays, over the 512-level limit.
    let data: unknown = 1;
    for (let i = 0; i < 600; i++) data = [data];
    assert.throws(
      () => bridge.emit('page.dump', data),
      (error: unknown) => error instanceof BridgeError && error.code === ErrorCode.MessageTooLarge,
    );
    assert.deepEqual(transport.sent, []);
    assert.deepEqual(kinds(diagnostics), ['eventTooLarge']);
    assert.equal(diagnostics[0]?.code, ErrorCode.MessageTooLarge);
  });

  test('throws a TypeError for invalid names and data that is not JSON', () => {
    const { bridge, transport } = setup();
    assert.throws(() => bridge.emit('loaded'), TypeError);
    assert.throws(() => bridge.emit('slimbridge.ready'), TypeError);
    assert.throws(() => bridge.emit('a.b', () => {}), TypeError);
    assert.throws(() => bridge.emit('a.b', 1n), TypeError);
    assert.deepEqual(transport.sent, []);
  });
});

describe('handle (calls from the native side)', () => {
  test('answers with the handler result', async () => {
    const { bridge, transport } = setup();
    bridge.handle('page.getScrollPosition', () => ({ x: 0, y: 480 }));
    transport.deliverJson({ id: 'native-1', method: 'page.getScrollPosition' });
    await flush();
    assert.deepEqual(transport.sentMessages(), [{ id: 'native-1', result: { x: 0, y: 480 } }]);
  });

  test('passes params, and {} when params are absent', async () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    bridge.handle('page.scrollTo', (params) => {
      received.push(params);
    });
    transport.deliverJson({ id: 'native-1', method: 'page.scrollTo', params: { y: 10 } });
    transport.deliverJson({ id: 'native-2', method: 'page.scrollTo' });
    transport.deliverJson({ id: 'native-3', method: 'page.scrollTo', params: {} });
    await flush();
    assert.deepEqual(received, [{ y: 10 }, {}, {}]);
  });

  test('sends null for a handler that returns nothing', async () => {
    const { bridge, transport } = setup();
    bridge.handle('page.reset', () => {});
    transport.deliverJson({ id: 'native-1', method: 'page.reset' });
    await flush();
    assert.equal(transport.sent[0], '{"id":"native-1","result":null}');
  });

  test('waits for an async handler, and answers requests in completion order', async () => {
    const { bridge, transport } = setup();
    let release: (value: string) => void = () => {};
    bridge.handle('a.slow', () => new Promise<string>((resolve) => (release = resolve)));
    bridge.handle('a.fast', async () => 'fast');
    transport.deliverJson({ id: 'native-1', method: 'a.slow' });
    transport.deliverJson({ id: 'native-2', method: 'a.fast' });
    await flush();
    assert.deepEqual(transport.sentMessages(), [{ id: 'native-2', result: 'fast' }]);
    release('slow');
    await flush();
    assert.deepEqual(transport.sentMessages()[1], { id: 'native-1', result: 'slow' });
  });

  test('answers with the error object of a thrown BridgeError', async () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.handle('a.fail', () => {
      throw new BridgeError(1001, 'Denied', { data: { reason: 'user' } });
    });
    bridge.handle('a.failAsync', async () => {
      throw new BridgeError(ErrorCode.InvalidParams, 'Invalid params: y must be a number');
    });
    transport.deliverJson({ id: 'native-1', method: 'a.fail' });
    transport.deliverJson({ id: 'native-2', method: 'a.failAsync' });
    await flush();
    assert.deepEqual(transport.sentMessages(), [
      { id: 'native-1', error: { code: 1001, message: 'Denied', data: { reason: 'user' } } },
      { id: 'native-2', error: { code: -32602, message: 'Invalid params: y must be a number' } },
    ]);
    assert.deepEqual(diagnostics, []);
  });

  test('answers other exceptions with -32603 without their details', async () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.handle('a.crash', () => {
      throw new Error('secret token abc');
    });
    bridge.handle('a.reject', () => Promise.reject(new Error('secret')));
    transport.deliverJson({ id: 'native-1', method: 'a.crash' });
    transport.deliverJson({ id: 'native-2', method: 'a.reject' });
    await flush();
    assert.deepEqual(transport.sentMessages(), [
      { id: 'native-1', error: { code: -32603, message: 'Internal error' } },
      { id: 'native-2', error: { code: -32603, message: 'Internal error' } },
    ]);
    assert.ok(!transport.sent.join('').includes('secret'));
    assert.deepEqual(kinds(diagnostics), ['handlerError', 'handlerError']);
  });

  test('answers -32603 for a result that is not JSON', async () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.handle('a.fn', () => () => {});
    bridge.handle('a.big', () => 1n);
    const cyclic: Record<string, unknown> = {};
    cyclic['self'] = cyclic;
    bridge.handle('a.cycle', () => cyclic);
    for (const [i, method] of ['a.fn', 'a.big', 'a.cycle'].entries()) {
      transport.deliverJson({ id: `native-${i + 1}`, method });
    }
    await flush();
    assert.deepEqual(
      transport.sentMessages().map((m) => m['error']),
      [1, 2, 3].map(() => ({ code: -32603, message: 'Internal error' })),
    );
    assert.deepEqual(kinds(diagnostics), ['handlerError', 'handlerError', 'handlerError']);
  });

  test('answers without data when the error data is not JSON', async () => {
    const { bridge, transport } = setup();
    bridge.handle('a.fail', () => {
      throw new BridgeError(5, 'Failed', { data: 1n });
    });
    transport.deliverJson({ id: 'native-1', method: 'a.fail' });
    await flush();
    assert.deepEqual(transport.lastSent(), { id: 'native-1', error: { code: 5, message: 'Failed' } });
  });

  test('replaces an oversized result with -32003', async () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.handle('a.big', () => 'x'.repeat(DEFAULT_MAX_MESSAGE_SIZE));
    transport.deliverJson({ id: 'native-1', method: 'a.big' });
    await flush();
    const response = transport.lastSent();
    assert.equal(response['id'], 'native-1');
    assert.equal((response['error'] as { code: number }).code, ErrorCode.MessageTooLarge);
    assert.ok(!('result' in response));
    assert.deepEqual(kinds(diagnostics), ['responseTooLarge']);
    assert.equal(diagnostics[0]?.code, ErrorCode.MessageTooLarge);
  });

  test('replaces an oversized error response with -32003 and no data', async () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.handle('a.big', () => {
      throw new BridgeError(9, 'Big', { data: 'x'.repeat(DEFAULT_MAX_MESSAGE_SIZE) });
    });
    transport.deliverJson({ id: 'native-1', method: 'a.big' });
    await flush();
    const error = transport.lastSent()['error'] as Record<string, unknown>;
    assert.equal(error['code'], ErrorCode.MessageTooLarge);
    assert.ok(!('data' in error));
    assert.deepEqual(kinds(diagnostics), ['responseTooLarge']);
    assert.equal(diagnostics[0]?.code, ErrorCode.MessageTooLarge);
  });

  test('replaces a too-deep result with -32003', async () => {
    const { bridge, transport, diagnostics } = setup();
    // 600 levels of arrays, over the 512-level limit.
    let result: unknown = 1;
    for (let i = 0; i < 600; i++) result = [result];
    bridge.handle('a.big', () => result);
    transport.deliverJson({ id: 'native-1', method: 'a.big' });
    await flush();
    const response = transport.lastSent();
    assert.equal(response['id'], 'native-1');
    assert.equal((response['error'] as { code: number }).code, ErrorCode.MessageTooLarge);
    assert.ok(!('result' in response));
    assert.deepEqual(kinds(diagnostics), ['responseTooLarge']);
    assert.equal(diagnostics[0]?.code, ErrorCode.MessageTooLarge);
  });

  test('replaces a too-deep error response with -32003 and no data', async () => {
    const { bridge, transport, diagnostics } = setup();
    // 511 levels of arrays in the error's data: with the two response objects,
    // the message reaches 513 levels, over the 512-level limit.
    let data: unknown = 1;
    for (let i = 0; i < 511; i++) data = [data];
    bridge.handle('a.deep', () => {
      throw new BridgeError(9, 'Deep', { data });
    });
    transport.deliverJson({ id: 'native-1', method: 'a.deep' });
    await flush();
    const error = transport.lastSent()['error'] as Record<string, unknown>;
    assert.equal(error['code'], ErrorCode.MessageTooLarge);
    assert.ok(!('data' in error));
    assert.deepEqual(kinds(diagnostics), ['responseTooLarge']);
    assert.equal(diagnostics[0]?.code, ErrorCode.MessageTooLarge);
  });

  test('reports no replaced response once the bridge is closed', async () => {
    const { bridge, transport, diagnostics } = setup();
    const sent = transport.sent.length;
    bridge.handle('a.big', () => {
      bridge.close();
      return 'x'.repeat(DEFAULT_MAX_MESSAGE_SIZE);
    });
    transport.deliverJson({ id: 'native-1', method: 'a.big' });
    await flush();
    assert.equal(transport.sent.length, sent);
    assert.deepEqual(diagnostics, []);
  });

  test('sends an error response at the depth limit unchanged', async () => {
    const { bridge, transport } = setup();
    // 510 levels of arrays in the error's data: with the two response objects,
    // the message reaches exactly 512 levels, the limit, so it is sent as is.
    let data: unknown = 1;
    for (let i = 0; i < 510; i++) data = [data];
    bridge.handle('a.deep', () => {
      throw new BridgeError(9, 'Deep', { data });
    });
    transport.deliverJson({ id: 'native-1', method: 'a.deep' });
    await flush();
    const response = transport.lastSent();
    assert.equal(response['id'], 'native-1');
    const error = response['error'] as Record<string, unknown>;
    assert.equal(error['code'], 9);
    assert.ok('data' in error);
  });

  test('answers -32601 for a method that is not registered, including reserved ones', async () => {
    const { bridge, transport } = setup();
    transport.deliverJson({ id: 'native-1', method: 'camera.zoom' });
    transport.deliverJson({ id: 'native-2', method: 'slimbridge.hello' });
    const off = bridge.handle('a.b', () => 1);
    off();
    transport.deliverJson({ id: 'native-3', method: 'a.b' });
    await flush();
    assert.deepEqual(transport.sentMessages(), [
      { id: 'native-1', error: { code: -32601, message: 'Method not found: camera.zoom' } },
      { id: 'native-2', error: { code: -32601, message: 'Method not found: slimbridge.hello' } },
      { id: 'native-3', error: { code: -32601, message: 'Method not found: a.b' } },
    ]);
  });

  test('allows one handler per method, and a new one after unregistering', () => {
    const { bridge } = setup();
    const off = bridge.handle('a.b', () => 1);
    assert.throws(() => bridge.handle('a.b', () => 2), /already registered/);
    off();
    const offAgain = bridge.handle('a.b', () => 3);
    off(); // The old unsubscribe must not remove the new handler.
    assert.throws(() => bridge.handle('a.b', () => 4), /already registered/);
    offAgain();
  });

  test('an old unregister does not remove a later registration of the same handler', async () => {
    const { bridge, transport } = setup();
    const handler = () => 'ok';
    const off = bridge.handle('a.b', handler);
    off();
    const offAgain = bridge.handle('a.b', handler);
    off(); // The old unregister must not remove the new registration.
    transport.deliverJson({ id: 'native-1', method: 'a.b' });
    await flush();
    offAgain();
    transport.deliverJson({ id: 'native-2', method: 'a.b' });
    await flush();
    assert.deepEqual(transport.sentMessages(), [
      { id: 'native-1', result: 'ok' },
      { id: 'native-2', error: { code: -32601, message: 'Method not found: a.b' } },
    ]);
  });

  test('rejects invalid and reserved method names', () => {
    const { bridge } = setup();
    for (const method of ['getInfo', 'a.B', 'slimbridge.hello']) {
      assert.throws(() => bridge.handle(method, () => {}), TypeError, method);
    }
  });

  test('reports a transport failure while answering, and keeps working', async () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.handle('a.b', () => 1);
    transport.failNextSend = new Error('down');
    transport.deliverJson({ id: 'native-1', method: 'a.b' });
    await flush();
    transport.deliverJson({ id: 'native-2', method: 'a.b' });
    await flush();
    assert.deepEqual(transport.sentMessages(), [{ id: 'native-2', result: 1 }]);
    assert.deepEqual(kinds(diagnostics), ['deliveryError']);
  });

  test('copies the request id unchanged into the response', async () => {
    const { bridge, transport } = setup();
    bridge.handle('a.b', () => 1);
    const id = '!"#$%&\'()*+,-./0123456789:;<=>?@[\\]^_`{|}~';
    transport.deliverJson({ id, method: 'a.b' });
    await flush();
    assert.equal(transport.lastSent()['id'], id);
  });
});

describe('malformed and unexpected messages (spec §11)', () => {
  test('drops messages that cannot be read, reports them, and answers nothing', () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.handle('device.getInfo', () => 1);
    transport.deliver('not json');
    transport.deliver('{"id":"native-1","method":"device.getInfo","id":"native-2"}');
    transport.deliver('{"id":"native-1","method":"device.getInfo","params":{"a":1,"a":2}}');
    transport.deliver('[{"id":"native-1","method":"device.getInfo"}]');
    transport.deliver('"text"');
    transport.deliver(42);
    transport.deliverJson({ method: 'device.getInfo' });
    transport.deliverJson({ id: 7, method: 'device.getInfo' });
    transport.deliverJson({ id: 'native-1' });
    transport.deliverJson({ event: 'changed' });
    transport.deliverJson({ id: 'native-1', event: 'a.b' });
    transport.deliverJson({ id: 'js-2', result: 1, error: { code: 1, message: 'x' } });
    assert.deepEqual(transport.sent, []);
    assert.deepEqual(kinds(diagnostics), [
      'parseError',
      'duplicateMember',
      'duplicateMember',
      'notAnObject',
      'notAnObject',
      'parseError',
      'missingId',
      'missingId',
      'invalidMessage',
      'invalidMessage',
      'invalidMessage',
      'invalidMessage',
    ]);
    assert.equal(diagnostics[0]?.code, ErrorCode.ParseError);
  });

  test('answers -32600 for an invalid method name or members of several kinds', () => {
    const { transport } = setup();
    transport.deliverJson({ id: 'native-1', method: 'getInfo' });
    transport.deliverJson({ id: 'native-2', method: 'device.getInfo', event: 'device.changed' });
    transport.deliverJson({ id: 'native-3', method: 'device.getInfo', result: 1 });
    transport.deliverJson({ id: 'native-4', method: 'device.getInfo', params: [], event: 'device.changed' });
    assert.deepEqual(
      transport.sentMessages().map((m) => [m['id'], (m['error'] as { code: number }).code]),
      [
        ['native-1', -32600],
        ['native-2', -32600],
        ['native-3', -32600],
        ['native-4', -32600],
      ],
    );
  });

  test('answers -32602 for params that are not an object, before the method lookup', () => {
    const { transport } = setup();
    transport.deliverJson({ id: 'native-1', method: 'camera.takePhoto', params: [0.8] });
    transport.deliverJson({ id: 'native-2', method: 'camera.takePhoto', params: null });
    transport.deliverJson({ id: 'native-3', method: 'camera.takePhoto', params: 'x' });
    assert.deepEqual(
      transport.sentMessages().map((m) => (m['error'] as { code: number }).code),
      [-32602, -32602, -32602],
    );
  });

  test('a malformed response does not settle the call it names', async () => {
    const { bridge, transport } = setup();
    const promise = bridge.call('a.b');
    transport.deliverJson({ id: 'js-2', error: { code: 1.5, message: 'bad' } });
    transport.deliverJson({ id: 'js-2', error: { code: 1 } });
    transport.deliverJson({ id: 'js-2', result: 1, extra: true });
    assert.equal(await promise, 1);
  });

  test('a response with duplicate members does not settle the call', async () => {
    const { bridge, transport, diagnostics } = setup();
    const promise = bridge.call('a.b');
    transport.deliver('{"id":"js-2","result":1,"result":2}');
    transport.deliverJson({ id: 'js-2', result: 3 });
    assert.equal(await promise, 3);
    assert.deepEqual(kinds(diagnostics), ['duplicateMember']);
  });

  test('ignores unknown top-level members', async () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    bridge.on('a.b', (data) => received.push(data));
    bridge.handle('a.c', () => 'ok');
    transport.deliverJson({ event: 'a.b', data: 1, version: 2 });
    transport.deliverJson({ id: 'native-1', method: 'a.c', future: {} });
    await flush();
    assert.deepEqual(received, [1]);
    assert.deepEqual(transport.lastSent(), { id: 'native-1', result: 'ok' });
  });

  test('drops an oversized incoming message without parsing it', () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.on('a.b', () => assert.fail('must not be delivered'));
    transport.deliverJson({ event: 'a.b', data: 'x'.repeat(DEFAULT_MAX_MESSAGE_SIZE) });
    assert.deepEqual(kinds(diagnostics), ['messageTooLarge']);
    assert.equal(diagnostics[0]?.code, ErrorCode.MessageTooLarge);
  });

  test('drops a message nested too deep without parsing it, and reports it, not as a parse error', () => {
    const { bridge, transport, diagnostics } = setup();
    bridge.on('a.b', () => assert.fail('must not be delivered'));
    // 600 levels of arrays, over the 512-level limit.
    let data: unknown = 1;
    for (let i = 0; i < 600; i++) data = [data];
    transport.deliverJson({ event: 'a.b', data });
    assert.deepEqual(kinds(diagnostics), ['tooDeep']);
    assert.ok(!('code' in diagnostics[0]!));
  });

  test('accepts larger messages when the limit is raised', () => {
    const { bridge, transport, diagnostics } = setup({ maxMessageSize: 2 * DEFAULT_MAX_MESSAGE_SIZE });
    const received: unknown[] = [];
    bridge.on('a.b', (data) => received.push((data as string).length));
    transport.deliverJson({ event: 'a.b', data: 'x'.repeat(DEFAULT_MAX_MESSAGE_SIZE) });
    assert.deepEqual(received, [DEFAULT_MAX_MESSAGE_SIZE]);
    assert.deepEqual(diagnostics, []);
  });

  test('a failing diagnostics hook does not stop message handling', async () => {
    const { bridge, transport } = setup({
      onDiagnostic: () => {
        throw new Error('hook failed');
      },
    });
    const promise = bridge.call('a.b');
    transport.deliver('not json');
    transport.deliverJson({ id: 'js-2', result: 'still works' });
    assert.equal(await promise, 'still works');
  });

  test('works without a diagnostics hook', async () => {
    const transport = new MockTransport();
    const bridge = createBridge({ transport });
    transport.answerHello();
    const promise = bridge.call('a.b');
    transport.deliver('not json');
    transport.deliverJson({ id: 'js-100', result: 0 });
    transport.deliverJson({ id: 'js-2', result: 1 });
    assert.equal(await promise, 1);
  });
});

describe('transport replies', () => {
  test('a string reply settles the call', async () => {
    const { bridge, transport, diagnostics } = setup();
    transport.reply = (message) => JSON.stringify({ id: JSON.parse(message).id, result: { ok: true } });
    assert.deepEqual(await bridge.call('a.b'), { ok: true });
    assert.equal(transport.sent.length, 1);
    assert.deepEqual(diagnostics, []);
  });

  test('an error-response reply rejects the call with its BridgeError', async () => {
    const { bridge, transport } = setup();
    transport.reply = () => JSON.stringify({ id: 'js-2', error: { code: 1001, message: 'Denied' } });
    const error = await rejection(bridge.call('a.b'));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, 1001);
  });

  test('a null or undefined reply is ignored, and onMessage still settles the call', async () => {
    for (const value of [null, undefined]) {
      const { bridge, transport, diagnostics } = setup();
      transport.reply = () => value;
      const promise = bridge.call('a.b');
      await flush();
      transport.deliverJson({ id: 'js-2', result: 7 });
      assert.equal(await promise, 7);
      assert.deepEqual(diagnostics, [], String(value));
    }
  });

  test('a rejected reply rejects the outstanding call with the same error', async () => {
    const { bridge, transport, diagnostics } = setup();
    const failure = new Error('reply failed');
    transport.reply = () => {
      throw failure;
    };
    assert.equal(await rejection(bridge.call('a.b')), failure);
    // The call is forgotten: a late response is unknown.
    transport.deliverJson({ id: 'js-2', result: 1 });
    assert.deepEqual(kinds(diagnostics), ['unknownResponse']);
  });

  test('a rejected reply clears the call timer and detaches its abort listener', async () => {
    const { bridge, transport } = setup();
    const controller = new AbortController();
    const signal = controller.signal;
    let added = 0;
    let removed = 0;
    const add = signal.addEventListener.bind(signal);
    const remove = signal.removeEventListener.bind(signal);
    Object.assign(signal as unknown as Record<string, unknown>, {
      addEventListener: (type: string, listener: unknown, options?: unknown) => {
        added++;
        return add(type, listener as never, options as never);
      },
      removeEventListener: (type: string, listener: unknown) => {
        removed++;
        return remove(type, listener as never);
      },
    });
    const realSetTimeout = globalThis.setTimeout;
    const realClearTimeout = globalThis.clearTimeout;
    let armed = 0;
    let cleared = 0;
    globalThis.setTimeout = ((handler: () => void, timeout?: number) => {
      armed++;
      return realSetTimeout(handler, timeout);
    }) as typeof setTimeout;
    globalThis.clearTimeout = ((handle: unknown) => {
      cleared++;
      realClearTimeout(handle as Parameters<typeof realClearTimeout>[0]);
    }) as typeof clearTimeout;
    try {
      const failure = new Error('reply failed');
      transport.reply = () => {
        throw failure;
      };
      const promise = bridge.call('a.b', undefined, { signal, timeout: 100 });
      assert.equal(armed, 1);
      assert.equal(added, 1);
      assert.equal(await rejection(promise), failure);
      assert.equal(cleared, 1);
      assert.equal(removed, 1);
      // The call is gone: aborting afterwards fires nothing and settles nothing.
      controller.abort();
      await flush();
      assert.equal(removed, 1);
    } finally {
      globalThis.setTimeout = realSetTimeout;
      globalThis.clearTimeout = realClearTimeout;
    }
  });

  test('a rejected reply after the call was answered reports replyError', async () => {
    const { bridge, transport, diagnostics } = setup();
    let fail: (error: unknown) => void = () => {};
    transport.send = (message: string) => {
      transport.sent.push(message);
      return new Promise((_, reject) => (fail = reject));
    };
    const promise = bridge.call('a.b');
    transport.deliverJson({ id: 'js-2', result: 1 });
    assert.equal(await promise, 1);
    const failure = new Error('late failure');
    fail(failure);
    await flush();
    assert.deepEqual(kinds(diagnostics), ['replyError']);
    assert.equal(diagnostics[0]?.error, failure);
  });

  test('a rejected reply to an event or a response reports replyError', async () => {
    const { bridge, transport, diagnostics } = setup();
    const failure = new Error('reply failed');
    transport.reply = () => {
      throw failure;
    };
    bridge.emit('a.b', 1);
    bridge.handle('a.c', () => 'done');
    transport.deliverJson({ id: 'native-1', method: 'a.c' });
    await flush();
    await flush();
    assert.equal(transport.sent.length, 2);
    assert.deepEqual(kinds(diagnostics), ['replyError', 'replyError']);
    assert.ok(diagnostics.every((d) => d.error === failure));
  });

  test('a reply to an event is handled as a received message', async () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    bridge.on('a.echo', (data) => received.push(data));
    transport.reply = () => JSON.stringify({ event: 'a.echo', data: 'hi' });
    bridge.emit('a.b');
    await flush();
    assert.deepEqual(received, ['hi']);
  });

  test('a non-string or malformed reply is reported like a received message', async () => {
    const { bridge, transport, diagnostics } = setup();
    transport.reply = () => 42;
    bridge.emit('a.b');
    transport.reply = () => 'not json';
    bridge.emit('a.b');
    await flush();
    assert.deepEqual(kinds(diagnostics), ['parseError', 'parseError']);
  });

  test('replies and reply failures after close are ignored', async () => {
    const { bridge, transport, diagnostics } = setup();
    const received: unknown[] = [];
    bridge.on('a.echo', (data) => received.push(data));
    transport.reply = () => JSON.stringify({ event: 'a.echo' });
    bridge.emit('a.b');
    transport.reply = () => {
      throw new Error('reply failed');
    };
    bridge.emit('a.b');
    bridge.close();
    await flush();
    assert.deepEqual(received, []);
    assert.deepEqual(diagnostics, []);
  });

  test('a thenable whose then getter throws counts as a failed reply', async () => {
    const { bridge, transport } = setup();
    const failure = new Error('bad thenable');
    transport.send = () =>
      ({
        get then(): unknown {
          throw failure;
        },
      }) as unknown as Promise<unknown>;
    assert.equal(await rejection(bridge.call('a.b')), failure);
  });

  test('reads then once and calls it with the reply as its receiver', async () => {
    const { bridge, transport } = setup();
    let reads = 0;
    const reply = {
      get then(): unknown {
        reads++;
        if (reads > 1) return undefined;
        return function (this: unknown, resolve: (value: unknown) => void) {
          assert.equal(this, reply);
          resolve('{"id":"js-2","result":"once"}');
        };
      },
    };
    transport.send = () => reply as unknown as Promise<unknown>;
    assert.equal(await bridge.call('a.b'), 'once');
    assert.equal(reads, 1);
  });

  test('calls a then function that has its own call property', async () => {
    const { bridge, transport } = setup();
    const then = (resolve: (value: unknown) => void): void => resolve('{"id":"js-2","result":"direct"}');
    Object.defineProperty(then, 'call', { value: undefined });
    transport.send = () => ({ then }) as unknown as Promise<unknown>;
    assert.equal(await bridge.call('a.b'), 'direct');
  });

  test('a then method that throws counts as a failed reply', async () => {
    const { bridge, transport } = setup();
    const failure = new Error('then failed');
    transport.send = () =>
      ({
        then() {
          throw failure;
        },
      }) as unknown as Promise<unknown>;
    assert.equal(await rejection(bridge.call('a.b')), failure);
  });

  test('a transport that returns an unrelated value compiles and has no reply', async () => {
    const queue: string[] = [];
    let deliver: (message: string) => void = () => {};
    const transport: Transport = {
      send: (text) => queue.push(text),
      onMessage: (listener) => {
        deliver = listener;
        return () => {};
      },
    };
    const bridge = createBridge({ transport });
    deliver('{"id":"js-1","result":{"version":1}}');
    assert.equal(bridge.state, 'connected');
    const pending = bridge.call('a.b').catch((error: unknown) => error);
    await flush();
    assert.equal(queue.length, 2); // The hello and the call.
    bridge.close();
    assert.equal(((await pending) as BridgeError).code, ErrorCode.Cancelled);
  });

  test('a send that returns a value that is not a thenable means no reply', async () => {
    const { bridge, transport, diagnostics } = setup();
    transport.send = (message: string) => {
      transport.sent.push(message);
      return 'ignored' as unknown as void;
    };
    const promise = bridge.call('a.b');
    await flush();
    transport.deliverJson({ id: 'js-2', result: 2 });
    assert.equal(await promise, 2);
    assert.deepEqual(diagnostics, []);
  });
});

describe('close', () => {
  test('rejects outstanding calls with -32002 and stops listening', async () => {
    const { bridge, transport } = setup();
    const received: unknown[] = [];
    bridge.on('a.b', (data) => received.push(data));
    const promise = bridge.call('a.b');
    assert.equal(transport.listenerCount, 1);
    bridge.close();
    assert.equal(bridge.closed, true);
    assert.equal(transport.listenerCount, 0);
    const error = await rejection(promise);
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    transport.deliverJson({ event: 'a.b', data: 1 });
    assert.deepEqual(received, []);
  });

  test('rejects later calls and emits, and is idempotent', async () => {
    const { bridge, transport } = setup();
    bridge.close();
    bridge.close();
    assert.equal(((await rejection(bridge.call('a.b'))) as BridgeError).code, ErrorCode.Cancelled);
    assert.throws(() => bridge.emit('a.b'), (error: unknown) => (error as BridgeError).code === ErrorCode.Cancelled);
    assert.deepEqual(transport.sent, []);
  });

  test('rejects a call and an emit whose payload closes the bridge during serialization', async () => {
    const { bridge, transport } = setup();
    const closing = {
      toJSON() {
        bridge.close();
        return {};
      },
    };
    const error = await rejection(bridge.call('a.b', closing));
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);

    const other = setup();
    const getter = {
      get value() {
        other.bridge.close();
        return 1;
      },
    };
    assert.throws(
      () => other.bridge.emit('a.b', getter),
      (thrown: unknown) => thrown instanceof BridgeError && thrown.code === ErrorCode.Cancelled,
    );
    assert.deepEqual(transport.sent, []);
    assert.deepEqual(other.transport.sent, []);
  });

  test('rejects a call with no params whose options close the bridge, without sending or consuming an id', async () => {
    const { bridge, transport } = setup();
    const error = await rejection(
      bridge.call('a.b', undefined, {
        get timeout() {
          bridge.close();
          return 0;
        },
      }),
    );
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.Cancelled);
    assert.match(error.message, /closed/);
    assert.deepEqual(transport.sent, []);

    // The failed call consumed no id: after the first bridge's hello (js-1),
    // a later bridge on the same channel sends its hello as js-2 and the call as js-3.
    const diagnostics: Diagnostic[] = [];
    const next = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    assert.equal(transport.answerHello(), 'js-2');
    const call = next.call('a.b');
    assert.equal(transport.lastSent()['id'], 'js-3');
    transport.deliverJson({ id: 'js-3', result: 1 });
    assert.equal(await call, 1);
    next.close();
  });

  test('stops delivering an event when a listener closes the bridge', () => {
    const { bridge, transport } = setup();
    const received: string[] = [];
    bridge.on('a.b', () => {
      received.push('first');
      bridge.close();
    });
    bridge.on('a.b', () => received.push('second'));
    transport.deliverJson({ event: 'a.b', data: 1 });
    assert.deepEqual(received, ['first']);
  });

  test('does not answer a request whose handler finishes after close', async () => {
    const { bridge, transport } = setup();
    let release: () => void = () => {};
    bridge.handle('a.slow', () => new Promise<void>((resolve) => (release = resolve)));
    transport.deliverJson({ id: 'native-1', method: 'a.slow' });
    bridge.close();
    release();
    await flush();
    assert.deepEqual(transport.sent, []);
  });

  test('a later bridge on the same transport continues the request IDs (spec §7)', async () => {
    const { bridge, transport } = setup();
    const outstanding = bridge.call('a.b');
    bridge.close();
    await rejection(outstanding);

    const diagnostics: Diagnostic[] = [];
    const next = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    // js-1 and js-2 were the first bridge's hello and call.
    assert.equal(transport.answerHello(), 'js-3');
    const call = next.call('a.b');
    assert.equal(transport.lastSent()['id'], 'js-4');
    // The late response to the closed bridge's call matches nothing.
    transport.deliverJson({ id: 'js-2', result: 'old' });
    transport.deliverJson({ id: 'js-4', result: 'new' });
    assert.equal(await call, 'new');
    assert.deepEqual(kinds(diagnostics), ['unknownResponse']);

    // Another transport has its own counter: js-1 is its hello.
    const other = setup();
    const otherCall = other.bridge.call('a.b');
    assert.equal(other.transport.lastSent()['id'], 'js-2');
    other.bridge.close();
    await rejection(otherCall);
    next.close();
  });
});

describe('BridgeError', () => {
  test('requires a 32-bit signed integer code and a string message', () => {
    assert.throws(() => new BridgeError(1.5, 'x'), RangeError);
    assert.throws(() => new BridgeError(2 ** 31, 'x'), RangeError);
    assert.throws(() => new BridgeError(Number.NaN, 'x'), RangeError);
    assert.throws(() => new BridgeError(1, 5 as unknown as string), TypeError);
    assert.equal(new BridgeError(-(2 ** 31), 'x').code, -(2 ** 31));
  });

  test('records whether data was given', () => {
    assert.equal(new BridgeError(1, 'x').hasData, false);
    assert.equal(new BridgeError(1, 'x', {}).hasData, false);
    assert.equal(new BridgeError(1, 'x', { data: undefined }).hasData, false);
    assert.equal(new BridgeError(1, 'x', { data: 0 }).hasData, true);
    assert.equal(new BridgeError(1, 'x', { data: null }).data, null);
  });
});
