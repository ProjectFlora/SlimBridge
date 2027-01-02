import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { afterEach, beforeEach, describe, mock, test } from 'node:test';

import {
  BridgeError,
  createBridge,
  DEFAULT_HANDSHAKE_TIMEOUT,
  ErrorCode,
  type Bridge,
  type BridgeOptions,
  type BridgeState,
  type Diagnostic,
} from '../src/index.ts';
import { flush, MockTransport } from './mock-transport.ts';

interface Setup {
  bridge: Bridge;
  transport: MockTransport;
  diagnostics: Diagnostic[];
  states: BridgeState[];
}

/** Creates a bridge that has sent its first hello (`js-1`) and is `connecting`. */
function setup(options: Partial<BridgeOptions> = {}): Setup {
  const transport = new MockTransport();
  const diagnostics: Diagnostic[] = [];
  const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d), ...options });
  const states: BridgeState[] = [];
  bridge.onStateChange((state) => states.push(state));
  return { bridge, transport, diagnostics, states };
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

async function rejectionCode(promise: Promise<unknown>): Promise<number> {
  const error = await rejection(promise);
  assert.ok(error instanceof BridgeError, String(error));
  return error.code;
}

/** A transport that delivers buffered messages synchronously as soon as a listener subscribes. */
class BufferingTransport extends MockTransport {
  readonly #buffered: string[];

  constructor(buffered: string[]) {
    super();
    this.#buffered = buffered;
  }

  override onMessage(listener: (message: string) => void): () => void {
    const stop = super.onMessage(listener);
    for (const message of this.#buffered.splice(0)) listener(message);
    return stop;
  }
}

const HELLO_JS_1 ='{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}';
const MISMATCH = { error: { code: -32005, message: 'Unsupported protocol version: no version in common', data: { versions: [2] } } };

beforeEach(() => {
  mock.timers.enable({ apis: ['setTimeout'] });
});

afterEach(() => {
  mock.timers.reset();
});

describe('starting the handshake (§13.4)', () => {
  test('sends a hello with the next request ID as soon as the bridge exists, and is connecting', () => {
    const { bridge, transport } = setup();
    assert.deepEqual(transport.sent, [HELLO_JS_1]);
    assert.equal(bridge.state, 'connecting');
    assert.equal(bridge.protocolVersion, undefined);
    assert.equal(bridge.nativeVersions, undefined);
    bridge.close();
  });

  test('uses the configured ID prefix for the hello', () => {
    const { bridge, transport } = setup({ idPrefix: 'page-' });
    assert.equal(transport.lastSent()['id'], 'page-1');
    bridge.close();
  });

  test('stays connecting when the hello cannot be sent, and a ready sends a new one', () => {
    const transport = new MockTransport();
    transport.failNextSend = new Error('not yet');
    const diagnostics: Diagnostic[] = [];
    const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    assert.equal(bridge.state, 'connecting');
    assert.deepEqual(kinds(diagnostics), ['deliveryError']);
    assert.deepEqual(transport.sent, []);
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.deepEqual(transport.helloIds(), ['js-2']);
    transport.answerHello();
    assert.equal(bridge.state, 'connected');
    bridge.close();
  });

  test('a ready delivered from inside onMessage sends a new hello after the first one', () => {
    const transport = new BufferingTransport(['{"event":"slimbridge.ready"}']);
    const diagnostics: Diagnostic[] = [];
    const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    assert.deepEqual(diagnostics, []);
    assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
    transport.answerHello();
    assert.equal(bridge.state, 'connected');
    bridge.close();
  });

  test('a ready delivered from inside onMessage sends a hello when the first one cannot be sent', () => {
    const transport = new BufferingTransport(['{"event":"slimbridge.ready"}']);
    transport.failNextSend = new Error('not yet');
    const diagnostics: Diagnostic[] = [];
    const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    assert.deepEqual(kinds(diagnostics), ['deliveryError']);
    assert.deepEqual(transport.helloIds(), ['js-2']);
    transport.answerHello();
    assert.equal(bridge.state, 'connected');
    bridge.close();
  });

  test('messages delivered from inside onMessage are handled in arrival order', () => {
    const transport = new BufferingTransport(['{"event":"app.early"}', '{"event":"slimbridge.ready"}']);
    const diagnostics: Diagnostic[] = [];
    const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    assert.deepEqual(kinds(diagnostics), ['receivedBeforeHandshake']);
    assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
    bridge.close();
  });

  test('a hello result that send() delivers while buffered messages drain waits behind them', () => {
    // The native side answers the second hello synchronously, from inside send().
    class AnsweringTransport extends BufferingTransport {
      override send(message: string): void | Promise<unknown> {
        const result = super.send(message);
        const { id, method } = JSON.parse(message) as { id?: string; method?: string };
        if (method === 'slimbridge.hello' && id === 'js-2') this.deliverJson({ id, result: { version: 1 } });
        return result;
      }
    }
    const transport = new AnsweringTransport([
      '{"event":"slimbridge.ready"}',
      '{"id":"native-1","method":"page.unknown"}',
    ]);
    const diagnostics: Diagnostic[] = [];
    const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
    assert.deepEqual(transport.lastSent(), {
      id: 'native-1',
      error: { code: -32004, message: 'Not connected: the handshake is not complete' },
    });
    assert.deepEqual(diagnostics, []);
    assert.equal(bridge.state, 'connected');
    bridge.close();
  });

  test('connects on a hello result that arrives through the transport reply', async () => {
    const transport = new MockTransport();
    transport.reply = (message) => {
      const { id, method } = JSON.parse(message) as { id: string; method: string };
      return JSON.stringify(method === 'slimbridge.hello' ? { id, result: { version: 1 } } : { id, result: 'ok' });
    };
    const bridge = createBridge({ transport });
    const call = bridge.call('a.b');
    assert.equal(await call, 'ok');
    assert.equal(bridge.state, 'connected');
    assert.deepEqual(
      transport.sentMessages().map((m) => m['id']),
      ['js-1', 'js-2'],
    );
    bridge.close();
  });
});

describe('JS side states (§13.5)', () => {
  test('connecting → connected on a result with an offered version', () => {
    const { bridge, transport, states } = setup();
    transport.answerHello();
    assert.equal(bridge.state, 'connected');
    assert.equal(bridge.protocolVersion, 1);
    assert.deepEqual(states, ['connected']);
    bridge.close();
  });

  test('connecting → unavailable when the handshake wait ends (10 seconds by default)', () => {
    assert.equal(DEFAULT_HANDSHAKE_TIMEOUT, 10_000);
    const { bridge, states } = setup();
    mock.timers.tick(9_999);
    assert.equal(bridge.state, 'connecting');
    mock.timers.tick(1);
    assert.equal(bridge.state, 'unavailable');
    assert.deepEqual(states, ['unavailable']);
    bridge.close();
  });

  test('connecting → unavailable after a custom handshakeTimeout', () => {
    const { bridge } = setup({ handshakeTimeout: 500 });
    mock.timers.tick(499);
    assert.equal(bridge.state, 'connecting');
    mock.timers.tick(1);
    assert.equal(bridge.state, 'unavailable');
    bridge.close();
  });

  test('rejects an invalid handshakeTimeout', () => {
    const transport = new MockTransport();
    for (const handshakeTimeout of [0, -1, Number.NaN, Number.POSITIVE_INFINITY, 2 ** 31, '10' as unknown as number]) {
      assert.throws(() => createBridge({ transport, handshakeTimeout }), RangeError, String(handshakeTimeout));
    }
    assert.deepEqual(transport.sent, []);
    createBridge({ transport, handshakeTimeout: 2 ** 31 - 1 }).close();
  });

  for (const code of [-32603, -32000, -32601, 1001]) {
    test(`connecting → unavailable on a hello error ${code}, reported as handshakeError`, async () => {
      const { bridge, transport, diagnostics, states } = setup();
      const call = bridge.call('a.b');
      transport.answerHello({ error: { code, message: 'refused' } });
      assert.equal(bridge.state, 'unavailable');
      assert.deepEqual(states, ['unavailable']);
      assert.deepEqual(diagnostics.map((d) => [d.kind, d.code]), [['handshakeError', code]]);
      const error = await rejection(call);
      assert.ok(error instanceof BridgeError);
      assert.equal(error.code, ErrorCode.NotConnected);
      assert.match(error.message, /refused the handshake/);
      // The wait is over: its end changes nothing.
      mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
      assert.deepEqual(states, ['unavailable']);
      bridge.close();
    });
  }

  test('connecting → incompatible on a well-formed -32005, exposing the native versions', () => {
    const { bridge, transport, diagnostics, states } = setup();
    transport.answerHello(MISMATCH);
    assert.equal(bridge.state, 'incompatible');
    assert.deepEqual(states, ['incompatible']);
    assert.deepEqual(bridge.nativeVersions, [2]);
    assert.ok(Object.isFrozen(bridge.nativeVersions));
    assert.deepEqual(diagnostics, []);
    bridge.close();
  });

  for (const [name, error] of [
    ['without data', { code: -32005, message: 'x' }],
    ['with data null', { code: -32005, message: 'x', data: null }],
    ['without versions', { code: -32005, message: 'x', data: {} }],
    ['with empty versions', { code: -32005, message: 'x', data: { versions: [] } }],
    ['with invalid versions', { code: -32005, message: 'x', data: { versions: [1, 1] } }],
  ] as const) {
    test(`connecting → incompatible on -32005 ${name}, reported, with no native versions`, () => {
      const { bridge, transport, diagnostics } = setup();
      transport.answerHello({ error });
      assert.equal(bridge.state, 'incompatible');
      assert.equal(bridge.nativeVersions, undefined);
      assert.deepEqual(diagnostics.map((d) => [d.kind, d.code]), [['handshakeError', -32005]]);
      bridge.close();
    });
  }

  for (const result of [1, null, 'x', [], {}, { version: '1' }, { version: 1.5 }, { version: 0 }, { version: 2 }]) {
    test(`connecting → incompatible on the result ${JSON.stringify(result)}`, async () => {
      const { bridge, transport, diagnostics } = setup();
      const call = bridge.call('a.b');
      transport.answerHello({ result });
      assert.equal(bridge.state, 'incompatible');
      assert.equal(bridge.protocolVersion, undefined);
      assert.deepEqual(kinds(diagnostics), ['handshakeError']);
      assert.equal(await rejectionCode(call), ErrorCode.UnsupportedProtocolVersion);
      bridge.close();
    });
  }

  // The handshakeError hook runs after the failure is committed, so whatever it
  // does to the bridge sees the failed state, and nothing queued is sent.
  for (const [name, response] of [
    ['an invalid hello result', { result: { version: 2 } }],
    ['a -32005 without valid versions', { error: { code: -32005, message: 'x' } }],
  ] as const) {
    test(`on ${name}, a handshakeError hook that delivers a valid hello result changes nothing`, async () => {
      const transport = new MockTransport();
      const diagnostics: Diagnostic[] = [];
      const seen: BridgeState[] = [];
      let second: string | undefined;
      const bridge = createBridge({
        transport,
        onDiagnostic: (d) => {
          diagnostics.push(d);
          if (d.kind !== 'handshakeError') return;
          seen.push(bridge.state);
          transport.deliverJson({ id: second, result: { version: 1 } });
        },
      });
      const states: BridgeState[] = [];
      bridge.onStateChange((state) => states.push(state));
      transport.deliverJson({ event: 'slimbridge.ready' });
      second = transport.helloIds()[1];
      const call = bridge.call('a.b');
      bridge.emit('device.opened');
      transport.deliverJson({ id: 'js-1', ...response });
      assert.deepEqual(seen, ['incompatible']);
      assert.equal(bridge.state, 'incompatible');
      assert.equal(bridge.protocolVersion, undefined);
      assert.deepEqual(states, ['incompatible']);
      assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
      assert.equal(transport.sent.length, 2);
      assert.deepEqual(kinds(diagnostics), ['handshakeError', 'eventDropped']);
      assert.equal(await rejectionCode(call), ErrorCode.UnsupportedProtocolVersion);
      bridge.close();
    });

    test(`on ${name}, a handshakeError hook that closes the bridge leaves it incompatible`, async () => {
      const transport = new MockTransport();
      const diagnostics: Diagnostic[] = [];
      const bridge = createBridge({
        transport,
        onDiagnostic: (d) => {
          diagnostics.push(d);
          if (d.kind === 'handshakeError') bridge.close();
        },
      });
      const states: BridgeState[] = [];
      bridge.onStateChange((state) => states.push(state));
      const call = bridge.call('a.b');
      bridge.emit('device.opened');
      transport.deliverJson({ id: 'js-1', ...response });
      assert.equal(bridge.closed, true);
      assert.equal(bridge.state, 'incompatible');
      assert.deepEqual(states, []);
      assert.deepEqual(kinds(diagnostics), ['handshakeError']);
      assert.equal(await rejectionCode(call), ErrorCode.Cancelled);
      assert.deepEqual(transport.helloIds(), ['js-1']);
      assert.equal(transport.sent.length, 1);
    });
  }

  test('on a hello error while connecting, a handshakeError hook that closes the bridge leaves it unavailable', async () => {
    const transport = new MockTransport();
    const bridge = createBridge({
      transport,
      onDiagnostic: (d) => {
        if (d.kind === 'handshakeError') {
          assert.equal(bridge.state, 'unavailable');
          bridge.close();
        }
      },
    });
    const call = bridge.call('a.b');
    transport.answerHello({ error: { code: -32603, message: 'x' } });
    assert.equal(bridge.closed, true);
    assert.equal(bridge.state, 'unavailable');
    assert.equal(await rejectionCode(call), ErrorCode.Cancelled);
    assert.equal(transport.sent.length, 1);
  });

  // A late hello result that a hook delivers while the bridge fails is handled
  // only once the failure is settled: waiters reject and listeners see it first.
  for (const [name, hook, failWith] of [
    ['handshakeError', 'handshakeError', 'error'],
    ['eventDropped', 'eventDropped', 'timeout'],
  ] as const) {
    test(`a late hello result delivered from an ${name} hook during a failure connects only after it`, async () => {
      const transport = new MockTransport();
      const diagnostics: Diagnostic[] = [];
      let second: string | undefined;
      let delivered = false;
      const bridge = createBridge({
        transport,
        onDiagnostic: (d) => {
          diagnostics.push(d);
          if (d.kind !== hook || delivered) return;
          delivered = true;
          transport.deliverJson({ id: second, result: { version: 1 } });
          assert.equal(bridge.state, 'unavailable');
        },
      });
      const states: BridgeState[] = [];
      bridge.onStateChange((state) => states.push(state));
      const waiter = bridge.whenConnected();
      if (failWith === 'error') {
        transport.deliverJson({ event: 'slimbridge.ready' });
        second = transport.helloIds()[1];
        bridge.emit('device.opened');
        transport.deliverJson({ id: 'js-1', error: { code: -32603, message: 'x' } });
      } else {
        second = 'js-1';
        bridge.emit('device.opened');
        mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
      }
      assert.equal(delivered, true);
      assert.deepEqual(states, ['unavailable', 'connected']);
      assert.equal(bridge.state, 'connected');
      assert.equal(bridge.protocolVersion, 1);
      assert.equal(await rejectionCode(waiter), ErrorCode.NotConnected);
      await bridge.whenConnected();
      bridge.close();
    });
  }

  test('a hook that delivers a late hello result and then closes the bridge during a failure leaves it unavailable', async () => {
    const transport = new MockTransport();
    const bridge = createBridge({
      transport,
      onDiagnostic: (d) => {
        if (d.kind !== 'eventDropped') return;
        transport.deliverJson({ id: 'js-1', result: { version: 1 } });
        bridge.close();
      },
    });
    const states: BridgeState[] = [];
    bridge.onStateChange((state) => states.push(state));
    const waiter = bridge.whenConnected();
    bridge.emit('device.opened');
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.equal(bridge.closed, true);
    assert.equal(bridge.state, 'unavailable');
    assert.deepEqual(states, []);
    assert.equal(await rejectionCode(waiter), ErrorCode.Cancelled);
  });

  test('a state listener that delivers a late hello result on unavailable connects after the other listeners see unavailable', async () => {
    const { bridge, transport } = setup();
    const seen: BridgeState[] = [];
    let delivered = false;
    bridge.onStateChange((state) => {
      if (state === 'unavailable' && !delivered) {
        delivered = true;
        transport.deliverJson({ id: 'js-1', result: { version: 1 } });
      }
    });
    bridge.onStateChange((state) => seen.push(state));
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.deepEqual(seen, ['unavailable', 'connected']);
    assert.equal(bridge.state, 'connected');
    bridge.close();
  });

  test('unavailable → connecting on slimbridge.ready: a new hello with a new ID, and a new wait', () => {
    const { bridge, transport, states } = setup();
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.equal(bridge.state, 'unavailable');
    transport.deliverJson({ event: 'slimbridge.ready', data: { ignored: true } });
    assert.equal(bridge.state, 'connecting');
    assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
    assert.deepEqual(transport.lastSent()['params'], { versions: [1] });
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT - 1);
    assert.equal(bridge.state, 'connecting');
    mock.timers.tick(1);
    assert.deepEqual(states, ['unavailable', 'connecting', 'unavailable']);
    bridge.close();
  });

  test('after a ready, listeners see connecting before a hello result delivered from inside send', () => {
    const { bridge, transport, states } = setup();
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    const send = transport.send.bind(transport);
    transport.send = (message: string) => {
      const sent = send(message);
      const parsed = JSON.parse(message) as Record<string, unknown>;
      if (parsed['method'] === 'slimbridge.hello') transport.deliverJson({ id: parsed['id'], result: { version: 1 } });
      return sent;
    };
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(bridge.state, 'connected');
    assert.deepEqual(states, ['unavailable', 'connecting', 'connected']);
    bridge.close();
  });

  test('after a ready, a state listener that delivers an earlier hello result connects after every listener sees connecting', () => {
    const transport = new MockTransport();
    const bridge = createBridge({ transport });
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    const first: BridgeState[] = [];
    const second: BridgeState[] = [];
    bridge.onStateChange((state) => {
      first.push(state);
      // The reply to js-1, which is still outstanding.
      if (state === 'connecting') transport.deliverJson({ id: 'js-1', result: { version: 1 } });
    });
    bridge.onStateChange((state) => second.push(state));
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(bridge.state, 'connected');
    assert.deepEqual(first, ['connecting', 'connected']);
    assert.deepEqual(second, ['connecting', 'connected']);
    // Connected before the new hello would be sent: none is.
    assert.deepEqual(transport.helloIds(), ['js-1']);
    bridge.close();
  });

  test('after a ready, an event delivered right after a deferred hello result reaches its listener once connected', () => {
    const transport = new MockTransport();
    const diagnostics: Diagnostic[] = [];
    const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    const log: string[] = [];
    bridge.onStateChange((state) => {
      log.push(`first:${state}`);
      if (state === 'connecting') {
        // The reply to js-1, then an application event, in receive order.
        transport.deliverJson({ id: 'js-1', result: { version: 1 } });
        transport.deliverJson({ event: 'app.updated', data: { n: 1 } });
      }
    });
    bridge.onStateChange((state) => log.push(`second:${state}`));
    bridge.on('app.updated', (data) => log.push(`event:${JSON.stringify(data)}:${bridge.state}`));
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(bridge.state, 'connected');
    assert.deepEqual(log, [
      'first:connecting',
      'second:connecting',
      'first:connected',
      'second:connected',
      'event:{"n":1}:connected',
    ]);
    assert.deepEqual(kinds(diagnostics), []);
    bridge.close();
  });

  test('after a ready, an event a connected listener delivers waits behind events already deferred', () => {
    const transport = new MockTransport();
    const bridge = createBridge({ transport });
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    const events: unknown[] = [];
    bridge.onStateChange((state) => {
      if (state === 'connecting') {
        transport.deliverJson({ id: 'js-1', result: { version: 1 } });
        transport.deliverJson({ event: 'app.updated', data: 1 });
      } else if (state === 'connected') {
        transport.deliverJson({ event: 'app.updated', data: 2 });
      }
    });
    bridge.on('app.updated', (data) => events.push(data));
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(bridge.state, 'connected');
    assert.deepEqual(events, [1, 2]);
    bridge.close();
  });

  test('after a ready, an event delivered from inside send while flushing the queue waits behind events already deferred', () => {
    const transport = new MockTransport();
    const bridge = createBridge({ transport });
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    const events: unknown[] = [];
    const send = transport.send.bind(transport);
    transport.send = (message: string) => {
      const sent = send(message);
      const parsed = JSON.parse(message) as Record<string, unknown>;
      if (parsed['event'] === 'app.queued') transport.deliverJson({ event: 'app.updated', data: 2 });
      return sent;
    };
    bridge.onStateChange((state) => {
      if (state === 'connecting') {
        // Queued until connected; sending it delivers app.updated(2).
        bridge.emit('app.queued');
        transport.deliverJson({ id: 'js-1', result: { version: 1 } });
        transport.deliverJson({ event: 'app.updated', data: 1 });
      }
    });
    bridge.on('app.updated', (data) => events.push(data));
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(bridge.state, 'connected');
    assert.ok(transport.sentMessages().some((message) => message['event'] === 'app.queued'));
    assert.deepEqual(events, [1, 2]);
    bridge.close();
  });

  test('after a ready, a request delivered right after a deferred hello result is handled once connected', async () => {
    const transport = new MockTransport();
    const bridge = createBridge({ transport });
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    bridge.handle('app.ping', () => 'pong');
    bridge.onStateChange((state) => {
      if (state === 'connecting') {
        transport.deliverJson({ id: 'js-1', result: { version: 1 } });
        transport.deliverJson({ id: 'n-1', method: 'app.ping' });
      }
    });
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(bridge.state, 'connected');
    await flush();
    assert.deepEqual(transport.lastSent(), { id: 'n-1', result: 'pong' });
    bridge.close();
  });

  test('an event delivered before a hello result during the connecting broadcast is still dropped', () => {
    const transport = new MockTransport();
    const diagnostics: Diagnostic[] = [];
    const bridge = createBridge({ transport, onDiagnostic: (d) => diagnostics.push(d) });
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    const events: unknown[] = [];
    bridge.onStateChange((state) => {
      if (state === 'connecting') {
        transport.deliverJson({ event: 'app.updated', data: 1 });
        transport.deliverJson({ id: 'js-1', result: { version: 1 } });
      }
    });
    bridge.on('app.updated', (data) => events.push(data));
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(bridge.state, 'connected');
    assert.deepEqual(events, []);
    assert.ok(kinds(diagnostics).includes('receivedBeforeHandshake'));
    bridge.close();
  });

  test('a state listener that closes the bridge on connecting stops the new hello', () => {
    const { bridge, transport } = setup();
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    bridge.onStateChange((state) => {
      if (state === 'connecting') bridge.close();
    });
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(bridge.closed, true);
    assert.deepEqual(transport.helloIds(), ['js-1']);
  });

  test('a ready while connecting sends a new hello, and the wait keeps running', () => {
    const { bridge, transport } = setup();
    mock.timers.tick(6_000);
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
    mock.timers.tick(4_000);
    assert.equal(bridge.state, 'unavailable');
    bridge.close();
  });

  test('a hello result that arrives after the wait ended still connects', () => {
    const { bridge, transport, states } = setup();
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    transport.answerHello();
    assert.equal(bridge.state, 'connected');
    assert.deepEqual(states, ['unavailable', 'connected']);
    bridge.close();
  });

  test('a -32005 that arrives while unavailable makes the bridge incompatible', () => {
    const { bridge, transport } = setup();
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    transport.answerHello(MISMATCH);
    assert.equal(bridge.state, 'incompatible');
    bridge.close();
  });

  test('another hello error while unavailable keeps the bridge unavailable', () => {
    const { bridge, transport, diagnostics, states } = setup();
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    transport.answerHello({ error: { code: -32603, message: 'x' } });
    assert.equal(bridge.state, 'unavailable');
    assert.deepEqual(states, ['unavailable']);
    assert.deepEqual(kinds(diagnostics), ['handshakeError']);
    bridge.close();
  });

  test('connected ignores slimbridge.ready and later hello responses', () => {
    const { bridge, transport, diagnostics, states } = setup();
    transport.deliverJson({ event: 'slimbridge.ready' });
    const second = transport.helloIds()[1];
    transport.deliverJson({ id: 'js-1', result: { version: 1 } });
    transport.deliverJson({ event: 'slimbridge.ready' });
    transport.deliverJson({ id: second, ...MISMATCH });
    assert.equal(bridge.state, 'connected');
    assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
    assert.deepEqual(states, ['connected']);
    assert.deepEqual(diagnostics, []);
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.equal(bridge.state, 'connected');
    bridge.close();
  });

  test('incompatible ignores slimbridge.ready and later hello responses', () => {
    const { bridge, transport, diagnostics, states } = setup();
    transport.deliverJson({ event: 'slimbridge.ready' });
    transport.deliverJson({ id: 'js-1', ...MISMATCH });
    transport.deliverJson({ event: 'slimbridge.ready' });
    transport.deliverJson({ id: 'js-2', result: { version: 1 } });
    assert.equal(bridge.state, 'incompatible');
    assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
    assert.deepEqual(states, ['incompatible']);
    assert.deepEqual(diagnostics, []);
    bridge.close();
  });

  test('a hello is not subject to the call timeout', () => {
    const { bridge, transport } = setup({ handshakeTimeout: 2 ** 31 - 1 });
    mock.timers.tick(60_000);
    assert.equal(bridge.state, 'connecting');
    transport.answerHello();
    assert.equal(bridge.state, 'connected');
    bridge.close();
  });
});

describe('sequence examples (§13.8)', () => {
  test('normal start: the queued call goes out right after the hello result, as js-2', async () => {
    const transport = new MockTransport();
    // The ready sent at page start arrives before the bridge listens: nobody sees it.
    transport.deliverJson({ event: 'slimbridge.ready' });
    const bridge = createBridge({ transport });
    const call = bridge.call('device.getInfo');
    bridge.emit('device.opened');
    assert.deepEqual(transport.sent, [HELLO_JS_1]);
    transport.answerHello();
    assert.deepEqual(transport.sent.slice(1), ['{"id":"js-2","method":"device.getInfo"}', '{"event":"device.opened"}']);
    transport.deliverJson({ id: 'js-2', result: { os: 'test' } });
    assert.deepEqual(await call, { os: 'test' });
    bridge.close();
  });

  test('native side attaches late: the ready makes the bridge send a new hello', () => {
    const { bridge, transport, diagnostics } = setup();
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(transport.lastSent()['id'], 'js-2');
    assert.deepEqual(transport.lastSent()['params'], { versions: [1] });
    transport.deliverJson({ id: 'js-2', result: { version: 1 } });
    assert.equal(bridge.state, 'connected');
    // js-1 stays outstanding; an answer to it later is ignored silently.
    transport.deliverJson({ id: 'js-1', result: { version: 1 } });
    assert.deepEqual(diagnostics, []);
    bridge.close();
  });

  test('native side missing: a queued call rejects with -32004 when the wait ends, and a new one at once', async () => {
    const { bridge, transport, diagnostics } = setup();
    const queued = bridge.call('device.getInfo');
    bridge.emit('device.opened');
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    const error = await rejection(queued);
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.NotConnected);
    assert.equal(error.message, 'Not connected: no native side answered the handshake');
    assert.equal(await rejectionCode(bridge.call('device.getInfo')), ErrorCode.NotConnected);
    bridge.emit('device.closed');
    assert.deepEqual(diagnostics.map((d) => [d.kind, d.code]), [
      ['eventDropped', -32004],
      ['eventDropped', -32004],
    ]);
    assert.deepEqual(transport.sent, [HELLO_JS_1]);
    bridge.close();
  });

  test('version mismatch: the queued call rejects with -32005', async () => {
    const { bridge, transport, diagnostics } = setup();
    const queued = bridge.call('device.getInfo');
    bridge.emit('device.opened');
    transport.deliverJson({ id: 'js-1', ...MISMATCH });
    const error = await rejection(queued);
    assert.ok(error instanceof BridgeError);
    assert.equal(error.code, ErrorCode.UnsupportedProtocolVersion);
    assert.deepEqual(bridge.nativeVersions, [2]);
    assert.equal(await rejectionCode(bridge.call('device.getInfo')), ErrorCode.UnsupportedProtocolVersion);
    bridge.emit('device.closed');
    assert.deepEqual(diagnostics.map((d) => [d.kind, d.code]), [
      ['eventDropped', -32005],
      ['eventDropped', -32005],
    ]);
    assert.deepEqual(transport.sent, [HELLO_JS_1]);
    bridge.close();
  });
});

describe('the queue (§13.6)', () => {
  test('keeps interleaved calls and events in order and sends each once', async () => {
    const { bridge, transport } = setup();
    const first = bridge.call('a.one', { n: 1 });
    bridge.emit('a.two', 2);
    const third = bridge.call('a.three');
    bridge.emit('a.four');
    transport.answerHello();
    assert.deepEqual(transport.sent.slice(1), [
      '{"id":"js-2","method":"a.one","params":{"n":1}}',
      '{"event":"a.two","data":2}',
      '{"id":"js-3","method":"a.three"}',
      '{"event":"a.four"}',
    ]);
    transport.deliverJson({ id: 'js-3', result: 3 });
    transport.deliverJson({ id: 'js-2', result: 1 });
    assert.equal(await first, 1);
    assert.equal(await third, 3);
    transport.deliverJson({ event: 'slimbridge.ready' });
    assert.equal(transport.sent.length, 5);
    bridge.close();
  });

  test('sends the queue before state listeners and whenConnected callbacks run', async () => {
    const { bridge, transport } = setup();
    bridge.emit('a.queued');
    const seen: number[] = [];
    bridge.onStateChange(() => {
      seen.push(transport.sent.length);
      bridge.emit('a.fromListener');
    });
    const connected = bridge.whenConnected().then(() => seen.push(transport.sent.length));
    transport.answerHello();
    await connected;
    assert.deepEqual(transport.sent.slice(1), ['{"event":"a.queued"}', '{"event":"a.fromListener"}']);
    assert.deepEqual(seen, [2, 3]);
    bridge.close();
  });

  test('a message made while the queue is being sent goes after it', () => {
    const { bridge, transport } = setup();
    bridge.emit('a.first');
    bridge.emit('a.second');
    const send = transport.send.bind(transport);
    let reentered = false;
    transport.send = (message: string) => {
      const result = send(message);
      if (!reentered && message.includes('a.first')) {
        reentered = true;
        bridge.emit('a.during');
      }
      return result;
    };
    transport.answerHello();
    assert.deepEqual(transport.sent.slice(1), ['{"event":"a.first"}', '{"event":"a.second"}', '{"event":"a.during"}']);
    bridge.close();
  });

  test('a send failure during the flush rejects only that call, and reports a failed event', async () => {
    const { bridge, transport, diagnostics } = setup();
    const failing = bridge.call('a.fail');
    bridge.emit('a.lost');
    const passing = bridge.call('a.ok');
    const failure = new Error('send failed');
    const send = transport.send.bind(transport);
    let calls = 0;
    transport.send = (message: string) => {
      calls++;
      if (calls === 1 || calls === 2) throw failure; // The queued call and the queued event.
      return send(message);
    };
    transport.answerHello();
    assert.equal(await rejection(failing), failure);
    assert.deepEqual(kinds(diagnostics), ['deliveryError']);
    assert.equal(transport.lastSent()['id'], 'js-3');
    transport.deliverJson({ id: 'js-3', result: 'ok' });
    assert.equal(await passing, 'ok');
    bridge.close();
  });

  test('size errors still happen when the call or event is made', async () => {
    const { bridge, transport } = setup();
    const big = 'x'.repeat(1_048_576);
    assert.equal(await rejectionCode(bridge.call('a.b', { big })), ErrorCode.MessageTooLarge);
    assert.throws(() => bridge.emit('a.b', big), { code: ErrorCode.MessageTooLarge });
    assert.throws(() => bridge.emit('a.b', 1n), TypeError);
    transport.answerHello();
    assert.deepEqual(transport.sent, [HELLO_JS_1]);
    bridge.close();
  });

  test("a queued call's timeout runs from when it was made, and it is never sent", async () => {
    const { bridge, transport, diagnostics } = setup();
    const call = bridge.call('a.b', undefined, { timeout: 1_000 });
    mock.timers.tick(1_000);
    assert.equal(await rejectionCode(call), ErrorCode.Timeout);
    transport.answerHello();
    assert.deepEqual(transport.sent, [HELLO_JS_1]);
    // Its ID (js-2) was used: the next call is js-3.
    const next = bridge.call('a.b');
    assert.equal(transport.lastSent()['id'], 'js-3');
    transport.deliverJson({ id: 'js-2', result: 'late' });
    assert.deepEqual(kinds(diagnostics), ['unknownResponse']);
    transport.deliverJson({ id: 'js-3', result: 'ok' });
    assert.equal(await next, 'ok');
    bridge.close();
  });

  test('a queued call keeps its remaining timeout once sent', async () => {
    const { bridge, transport } = setup();
    const call = bridge.call('a.b', undefined, { timeout: 1_000 });
    mock.timers.tick(600);
    transport.answerHello();
    assert.equal(transport.lastSent()['id'], 'js-2');
    mock.timers.tick(400);
    assert.equal(await rejectionCode(call), ErrorCode.Timeout);
    bridge.close();
  });

  test('a call aborted while queued is never sent, and detaches its listener', async () => {
    const { bridge, transport } = setup();
    const controller = new AbortController();
    const call = bridge.call('a.b', undefined, { signal: controller.signal });
    controller.abort();
    assert.equal(await rejectionCode(call), ErrorCode.Cancelled);
    transport.answerHello();
    assert.deepEqual(transport.sent, [HELLO_JS_1]);
    bridge.close();
  });

  test('a hello result delivered while a queued call sets up its signal does not send it if setup aborts it', async () => {
    const { bridge, transport } = setup();
    bridge.emit('a.first');
    const signal = {
      aborted: false,
      // A wrapper that aborts before forwarding the registration, so the
      // listener never runs, and whose abort delivers the hello result.
      addEventListener: () => {
        signal.aborted = true;
        transport.answerHello();
      },
      removeEventListener: () => {},
    };
    const call = bridge.call('a.b', undefined, { signal });
    assert.equal(await rejectionCode(call), ErrorCode.Cancelled);
    assert.equal(bridge.state, 'connected');
    bridge.emit('a.after');
    assert.deepEqual(
      transport.sentMessages().map((m) => m['event'] ?? m['method']),
      ['slimbridge.hello', 'a.first', 'a.after'],
    );
    bridge.close();
  });

  test('a hello result delivered while a queued call sets up its signal sends it once setup ends, in order', async () => {
    const { bridge, transport } = setup();
    bridge.emit('a.first');
    // Connected listeners run only once the queue is sent: what they see as
    // sent was sent, and closing the bridge then cancels only sent calls.
    const sentWhenConnected: unknown[] = [];
    bridge.onStateChange((state) => {
      if (state !== 'connected') return;
      sentWhenConnected.push(...transport.sentMessages().map((m) => m['event'] ?? m['method']));
      bridge.close();
    });
    const signal = {
      aborted: false,
      addEventListener: () => {
        transport.answerHello();
        // Made while the call is still setting up: it stays behind the call.
        bridge.emit('a.during');
      },
      removeEventListener: () => {},
    };
    const call = bridge.call('a.b', undefined, { signal });
    assert.deepEqual(
      transport.sentMessages().map((m) => [m['id'], m['event'] ?? m['method']]),
      [
        ['js-1', 'slimbridge.hello'],
        [undefined, 'a.first'],
        ['js-2', 'a.b'],
        [undefined, 'a.during'],
      ],
    );
    assert.deepEqual(sentWhenConnected, ['slimbridge.hello', 'a.first', 'a.b', 'a.during']);
    assert.equal(bridge.closed, true);
    assert.equal(await rejectionCode(call), ErrorCode.Cancelled);
  });

  test('connected is announced once, after the last of nested calls setting up their signals is sent', async () => {
    const { bridge, transport, states } = setup();
    let inner: Promise<unknown> | undefined;
    const innerSignal = {
      aborted: false,
      addEventListener: () => {
        transport.answerHello();
      },
      removeEventListener: () => {},
    };
    const outerSignal = {
      aborted: false,
      addEventListener: () => {
        inner = bridge.call('a.inner', undefined, { signal: innerSignal });
        // The outer call is still setting up: the queue waits for it.
        assert.deepEqual(states, []);
      },
      removeEventListener: () => {},
    };
    const outer = bridge.call('a.outer', undefined, { signal: outerSignal });
    assert.deepEqual(states, ['connected']);
    assert.deepEqual(
      transport.sentMessages().map((m) => m['method']),
      ['slimbridge.hello', 'a.outer', 'a.inner'],
    );
    bridge.close();
    assert.equal(await rejectionCode(outer), ErrorCode.Cancelled);
    assert.equal(await rejectionCode(inner as Promise<unknown>), ErrorCode.Cancelled);
  });

  test('emptying the queue clears the timers and abort listeners of queued calls', async () => {
    const { bridge } = setup();
    let removed = 0;
    const signal = {
      aborted: false,
      addEventListener: () => {},
      removeEventListener: () => {
        removed++;
      },
    };
    const call = bridge.call('a.b', undefined, { signal, timeout: 20_000 });
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.equal(await rejectionCode(call), ErrorCode.NotConnected);
    assert.equal(removed, 1);
    mock.timers.tick(20_000); // The call's timer is gone: nothing settles twice.
    bridge.close();
  });

  test('close() while connecting rejects queued calls with -32002 and sends nothing later', async () => {
    const { bridge, transport, diagnostics } = setup();
    const call = bridge.call('a.b', undefined, { timeout: 0 });
    bridge.emit('a.c');
    bridge.close();
    assert.equal(await rejectionCode(call), ErrorCode.Cancelled);
    transport.answerHello();
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.deepEqual(transport.sent, [HELLO_JS_1]);
    assert.equal(bridge.state, 'connecting');
    assert.deepEqual(diagnostics, []);
  });

  test('a diagnostics hook that closes the bridge while the queue is emptied rejects the rest with -32002', async () => {
    const transport = new MockTransport();
    let bridge: Bridge | undefined;
    bridge = createBridge({
      transport,
      onDiagnostic: (d) => {
        if (d.kind === 'eventDropped') bridge?.close();
      },
    });
    bridge.emit('a.first');
    const call = bridge.call('a.b');
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.equal(await rejectionCode(call), ErrorCode.Cancelled);
    assert.equal(bridge.closed, true);
  });
});

describe('receiving before the handshake completes (§13.7)', () => {
  for (const state of ['connecting', 'unavailable', 'incompatible'] as const) {
    test(`answers requests with -32004 while ${state}, even for a registered handler`, async () => {
      const { bridge, transport } = setup();
      if (state === 'unavailable') mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
      if (state === 'incompatible') transport.answerHello(MISMATCH);
      let ran = false;
      bridge.handle('page.scroll', () => {
        ran = true;
      });
      for (const [id, method] of [
        ['native-1', 'page.scroll'],
        ['native-2', 'page.unknown'],
        ['native-3', 'slimbridge.foo'],
      ]) {
        transport.deliverJson({ id, method });
        assert.deepEqual(transport.lastSent(), {
          id,
          error: { code: -32004, message: 'Not connected: the handshake is not complete' },
        });
      }
      await flush();
      assert.equal(ran, false);
      bridge.close();
    });

    test(`drops application events while ${state}, and reports them`, () => {
      const { bridge, transport, diagnostics } = setup();
      if (state === 'unavailable') mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
      if (state === 'incompatible') transport.answerHello(MISMATCH);
      diagnostics.length = 0;
      const received: unknown[] = [];
      bridge.on('a.b', (data) => received.push(data));
      transport.deliverJson({ event: 'a.b', data: 1 });
      assert.deepEqual(received, []);
      assert.deepEqual(diagnostics.map((d) => [d.kind, d.code]), [['receivedBeforeHandshake', -32004]]);
      bridge.close();
    });
  }

  test('reports a response that is not to a hello as unknownResponse', () => {
    const { bridge, transport, diagnostics } = setup();
    transport.deliverJson({ id: 'js-9', result: 1 });
    assert.deepEqual(kinds(diagnostics), ['unknownResponse']);
    assert.equal(bridge.state, 'connecting');
    bridge.close();
  });

  test('after connected, requests and events reach handlers and listeners', async () => {
    const { bridge, transport } = setup();
    transport.answerHello();
    bridge.handle('page.scroll', () => 7);
    const received: unknown[] = [];
    bridge.on('a.b', (data) => received.push(data));
    transport.deliverJson({ id: 'native-1', method: 'page.scroll' });
    transport.deliverJson({ event: 'a.b', data: 1 });
    await flush();
    assert.deepEqual(transport.lastSent(), { id: 'native-1', result: 7 });
    assert.deepEqual(received, [1]);
    bridge.close();
  });
});

describe('slimbridge.* messages', () => {
  for (const state of ['connecting', 'connected', 'unavailable', 'incompatible'] as const) {
    test(`answers a slimbridge.hello request with -32601 while ${state}`, () => {
      const { bridge, transport } = setup();
      if (state === 'connected') transport.answerHello();
      if (state === 'unavailable') mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
      if (state === 'incompatible') transport.answerHello(MISMATCH);
      transport.deliverJson({ id: 'native-1', method: 'slimbridge.hello', params: { versions: [1] } });
      assert.deepEqual(transport.lastSent(), {
        id: 'native-1',
        error: { code: -32601, message: 'Method not found: slimbridge.hello' },
      });
      assert.equal(bridge.state, state);
      bridge.close();
    });
  }

  test('answers other slimbridge.* requests with -32601 once connected, and drops other slimbridge.* events silently', () => {
    const { bridge, transport, diagnostics } = setup();
    transport.answerHello();
    transport.deliverJson({ id: 'native-1', method: 'slimbridge.foo' });
    assert.deepEqual(transport.lastSent(), { id: 'native-1', error: { code: -32601, message: 'Method not found: slimbridge.foo' } });
    transport.deliverJson({ event: 'slimbridge.foo' });
    assert.deepEqual(diagnostics, []);
    bridge.close();
  });

  // The native side's connection check relies on these answers (spec §13.4).
  test('answers slimbridge.ping with -32601 when connected, and with -32004 in every other state', () => {
    const ping = '{"id":"native-ping-1","method":"slimbridge.ping"}';
    const answerCode = (transport: MockTransport): unknown => {
      const count = transport.sent.length;
      transport.deliver(ping);
      assert.equal(transport.sent.length, count + 1);
      const answer = JSON.parse(transport.sent[count] as string) as { id: string; error: { code: number } };
      assert.equal(answer.id, 'native-ping-1');
      return answer.error.code;
    };

    const first = setup();
    assert.equal(first.bridge.state, 'connecting');
    assert.equal(answerCode(first.transport), -32004);
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.equal(first.bridge.state, 'unavailable');
    assert.equal(answerCode(first.transport), -32004);
    first.bridge.close();

    const second = setup();
    second.transport.answerHello(MISMATCH);
    assert.equal(second.bridge.state, 'incompatible');
    assert.equal(answerCode(second.transport), -32004);
    second.bridge.close();

    const third = setup();
    third.transport.answerHello();
    assert.equal(third.bridge.state, 'connected');
    assert.equal(answerCode(third.transport), -32601);
    third.bridge.close();
  });

  test('applications cannot listen to or handle slimbridge.* names', () => {
    const { bridge } = setup();
    assert.throws(() => bridge.on('slimbridge.ready', () => {}), TypeError);
    assert.throws(() => bridge.handle('slimbridge.hello', () => {}), TypeError);
    bridge.close();
  });
});

describe('observing the state', () => {
  test('whenConnected resolves at once when connected, and on connecting', async () => {
    const { bridge, transport } = setup();
    const waiting = bridge.whenConnected();
    transport.answerHello();
    await waiting;
    await bridge.whenConnected();
    bridge.close();
  });

  test('whenConnected rejects with -32004 when the wait ends, and waits again after a ready', async () => {
    const { bridge, transport } = setup();
    const first = bridge.whenConnected();
    mock.timers.tick(DEFAULT_HANDSHAKE_TIMEOUT);
    assert.equal(await rejectionCode(first), ErrorCode.NotConnected);
    assert.equal(await rejectionCode(bridge.whenConnected()), ErrorCode.NotConnected);
    transport.deliverJson({ event: 'slimbridge.ready' });
    const second = bridge.whenConnected();
    transport.answerHello();
    await second;
    bridge.close();
  });

  test('whenConnected rejects with -32005 when incompatible', async () => {
    const { bridge, transport } = setup();
    const waiting = bridge.whenConnected();
    transport.answerHello(MISMATCH);
    assert.equal(await rejectionCode(waiting), ErrorCode.UnsupportedProtocolVersion);
    assert.equal(await rejectionCode(bridge.whenConnected()), ErrorCode.UnsupportedProtocolVersion);
    bridge.close();
  });

  test('whenConnected rejects with -32002 on close, and when closed', async () => {
    const { bridge, transport } = setup();
    const waiting = bridge.whenConnected();
    bridge.close();
    assert.equal(await rejectionCode(waiting), ErrorCode.Cancelled);
    transport.answerHello();
    assert.equal(await rejectionCode(bridge.whenConnected()), ErrorCode.Cancelled);
  });

  test('onStateChange removes only its own registration, and reports a throwing listener', () => {
    const { bridge, transport, diagnostics } = setup();
    const seen: string[] = [];
    const listener = (state: BridgeState): void => {
      seen.push(state);
    };
    const offFirst = bridge.onStateChange(listener);
    offFirst();
    const offSecond = bridge.onStateChange(listener);
    offFirst(); // Has no effect on the second registration.
    bridge.onStateChange(() => {
      throw new Error('listener failed');
    });
    assert.throws(() => bridge.onStateChange(5 as unknown as () => void), TypeError);
    transport.answerHello();
    assert.deepEqual(seen, ['connected']);
    assert.deepEqual(kinds(diagnostics), ['listenerError']);
    offSecond();
    bridge.close();
  });

  test('a state listener that closes the bridge stops the others', () => {
    const { bridge, transport } = setup();
    const seen: string[] = [];
    bridge.onStateChange(() => bridge.close());
    bridge.onStateChange((state) => seen.push(state));
    transport.answerHello();
    // `setup()` registered a listener first, which still ran.
    assert.deepEqual(seen, []);
    assert.equal(bridge.closed, true);
    assert.equal(bridge.state, 'connected');
  });

  test('close() keeps the state and removes state listeners', () => {
    const { bridge, transport, states } = setup();
    transport.answerHello();
    bridge.close();
    assert.equal(bridge.state, 'connected');
    assert.equal(bridge.protocolVersion, 1);
    assert.deepEqual(states, ['connected']);
    assert.doesNotThrow(() => bridge.onStateChange(() => {})());
  });
});

describe('spec/examples/handshake', () => {
  type Expectation =
    | { kind: 'connected' }
    | { kind: 'incompatible'; nativeVersions: readonly number[] | undefined; handshakeError: boolean }
    | { kind: 'newHello' }
    | { kind: 'methodNotFound' };

  const expected: Record<string, Expectation> = {
    'valid/hello-request.json': { kind: 'methodNotFound' },
    'valid/hello-request-several-versions.json': { kind: 'methodNotFound' },
    'valid/hello-result.json': { kind: 'connected' },
    'valid/hello-result-unknown-member.json': { kind: 'connected' },
    'valid/hello-version-mismatch.json': { kind: 'incompatible', nativeVersions: [2], handshakeError: false },
    'valid/ready.json': { kind: 'newHello' },
    'invalid/hello-request-duplicate-versions.json': { kind: 'methodNotFound' },
    'invalid/hello-request-empty-versions.json': { kind: 'methodNotFound' },
    'invalid/hello-request-fractional-version.json': { kind: 'methodNotFound' },
    'invalid/hello-request-string-version.json': { kind: 'methodNotFound' },
    'invalid/hello-request-versions-not-array.json': { kind: 'methodNotFound' },
    'invalid/hello-request-version-zero.json': { kind: 'methodNotFound' },
    'invalid/hello-request-without-params.json': { kind: 'methodNotFound' },
    'invalid/hello-request-without-versions.json': { kind: 'methodNotFound' },
    'invalid/hello-result-not-object.json': { kind: 'incompatible', nativeVersions: undefined, handshakeError: true },
    'invalid/hello-result-string-version.json': { kind: 'incompatible', nativeVersions: undefined, handshakeError: true },
    'invalid/hello-version-mismatch-empty-versions.json': {
      kind: 'incompatible',
      nativeVersions: undefined,
      handshakeError: true,
    },
    'invalid/hello-version-mismatch-without-data.json': {
      kind: 'incompatible',
      nativeVersions: undefined,
      handshakeError: true,
    },
  };

  const root = new URL('../../spec/examples/handshake/', import.meta.url);
  const files = ['valid', 'invalid'].flatMap((folder) =>
    readdirSync(new URL(`${folder}/`, root))
      .filter((name) => name.endsWith('.json'))
      .map((name) => `${folder}/${name}`),
  );

  test('every example has an expected outcome', () => {
    assert.deepEqual(files.filter((file) => !(file in expected)), []);
    assert.deepEqual(Object.keys(expected).filter((file) => !files.includes(file)), []);
  });

  for (const file of files) {
    test(file, () => {
      const outcome = expected[file];
      assert.ok(outcome, `No expected outcome for ${file}`);
      const text = readFileSync(new URL(file, root), 'utf8');
      // Every example answers or names js-1, the bridge's first hello.
      const { bridge, transport, diagnostics } = setup();
      transport.deliver(text);
      switch (outcome.kind) {
        case 'connected':
          assert.equal(bridge.state, 'connected');
          assert.equal(bridge.protocolVersion, 1);
          assert.deepEqual(diagnostics, []);
          break;
        case 'incompatible':
          assert.equal(bridge.state, 'incompatible');
          assert.deepEqual(bridge.nativeVersions, outcome.nativeVersions);
          assert.deepEqual(kinds(diagnostics), outcome.handshakeError ? ['handshakeError'] : []);
          break;
        case 'newHello':
          assert.equal(bridge.state, 'connecting');
          assert.deepEqual(transport.helloIds(), ['js-1', 'js-2']);
          break;
        case 'methodNotFound':
          assert.equal(bridge.state, 'connecting');
          assert.deepEqual(transport.lastSent(), {
            id: 'js-1',
            error: { code: -32601, message: 'Method not found: slimbridge.hello' },
          });
          break;
      }
      bridge.close();
    });
  }
});
