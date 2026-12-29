import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import {
  BridgeError,
  createBridge,
  ErrorCode,
  type Bridge,
  type BridgeOptions,
  type Diagnostic,
} from '../src/index.ts';
import { createBridgeForTesting, testQueuedBytes } from '../src/bridge.ts';
import { flush, MockTransport } from './mock-transport.ts';

interface Setup {
  bridge: Bridge;
  transport: MockTransport;
  diagnostics: Diagnostic[];
}

/**
 * Creates a bridge that is `connecting`, with the pre-handshake queue bound set
 * to `limitBytes` through the test-only factory when given (the package's own
 * `createBridge` always uses the spec §13.6 bound).
 */
function setup(limitBytes?: number, options: Partial<BridgeOptions> = {}): Setup {
  const transport = new MockTransport();
  const diagnostics: Diagnostic[] = [];
  const bridgeOptions: BridgeOptions = { transport, onDiagnostic: (d) => diagnostics.push(d), ...options };
  const bridge = limitBytes === undefined ? createBridge(bridgeOptions) : createBridgeForTesting(bridgeOptions, limitBytes);
  return { bridge, transport, diagnostics };
}

/** The bridge's current pre-handshake queue byte total, through the test seam. */
function queuedBytes(bridge: Bridge): number {
  const read = testQueuedBytes.get(bridge);
  assert.ok(read !== undefined, 'the test seam should know this bridge');
  return read();
}

/**
 * The data string that makes `bridge.emit(name, padTo(name, bytes))` produce an
 * event whose JSON text is exactly `bytes` long: the text is
 * `{"event":"<name>","data":"<n a's>"}`, which is 22 + name.length + n bytes.
 */
function padTo(name: string, bytes: number): string {
  const n = bytes - 22 - name.length;
  assert.ok(n >= 0, `${bytes} bytes is too small for the event "${name}"`);
  return 'a'.repeat(n);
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

function eventNames(transport: MockTransport): string[] {
  return transport
    .sentMessages()
    .filter((message) => typeof message['event'] === 'string')
    .map((message) => message['event'] as string);
}

describe('pre-handshake queue bound (spec §13.6)', () => {
  test('an event that fills the queue to the bound is queued, and one over the bound is dropped', async () => {
    const { bridge, transport, diagnostics } = setup(100);
    bridge.emit('qb.first', padTo('qb.first', 60));
    bridge.emit('qb.second', padTo('qb.second', 40)); // 60 + 40 = 100, exactly the bound: it fits
    assert.equal(queuedBytes(bridge), 100);
    bridge.emit('qb.over', 'a'); // 22 + 7 + 1 = 30 bytes: 100 + 30 > 100, dropped
    assert.equal(queuedBytes(bridge), 100, 'the dropped event does not change the total');
    assert.deepEqual(
      diagnostics.filter((d) => d.kind === 'eventDropped').map((d) => d.message),
      ['Dropped the event qb.over: the pre-handshake queue is full'],
    );
    transport.answerHello();
    await flush();
    assert.deepEqual(eventNames(transport), ['qb.first', 'qb.second'], 'only the two that fit were sent, in order');
    bridge.close();
  });

  test('the queue-overflow report does not reenter when the diagnostics hook forwards events', () => {
    const transport = new MockTransport();
    const diagnostics: Diagnostic[] = [];
    let reports = 0;
    let bridge!: Bridge;
    bridge = createBridgeForTesting(
      {
        transport,
        onDiagnostic: (d) => {
          diagnostics.push(d);
          // Forward the diagnostic to the page as an event, as a diagnostics panel
          // does: the forwarded event meets the same full queue. Without the guard
          // its drop is reported too and the hook reenters without end. The counter
          // bounds the reentry so a regression fails the test, not the stack.
          reports += 1;
          if (reports <= 10) bridge.emit('diagnostics.reported', 'a');
        },
      },
      100,
    );
    bridge.emit('qb.first', padTo('qb.first', 100)); // the queue now holds exactly the bound
    assert.equal(queuedBytes(bridge), 100);
    bridge.emit('qb.over', 'a'); // 130 bytes: does not fit, dropped and reported once
    assert.equal(reports, 1, 'the hook ran once; the forwarded event was not reported again');
    assert.deepEqual(
      diagnostics.filter((d) => d.kind === 'eventDropped').map((d) => d.message),
      ['Dropped the event qb.over: the pre-handshake queue is full'],
    );
    assert.equal(queuedBytes(bridge), 100, 'the dropped event and the hook event never joined the queue');
    // The guard ends with the report: a later overflow is reported again.
    bridge.emit('qb.over2', 'a');
    assert.equal(reports, 2);
    assert.equal(diagnostics.filter((d) => d.kind === 'eventDropped').length, 2);
    assert.equal(queuedBytes(bridge), 100);
    bridge.close();
  });

  test('a call that does not fit in the full queue rejects with -32004 and is never sent', async () => {
    const { bridge, transport } = setup(100);
    bridge.emit('qb.filler', padTo('qb.filler', 100)); // the queue now holds exactly the bound
    assert.equal(queuedBytes(bridge), 100);
    assert.equal(await rejectionCode(bridge.call('a.b')), ErrorCode.NotConnected);
    assert.equal(queuedBytes(bridge), 100, 'the rejected call was never queued');
    transport.answerHello();
    await flush();
    assert.ok(!transport.sent.join('\n').includes('"a.b"'), 'the rejected call was never sent');
    assert.deepEqual(eventNames(transport), ['qb.filler']);
    bridge.close();
  });

  test('the public createBridge does not read the ambient test hook: a message over a small ambient bound is still queued', async () => {
    // The internal hook once lowered the bound of every bridge made while it
    // was set. The shipped entry point must not read it again: only the
    // test-only createBridgeForTesting lowers the bound (setup() above and the
    // conformance runner use it). With the hook set, the fixed spec bound
    // still applies, and an otherwise valid queued message is retained.
    const hooks = globalThis as unknown as { __slimbridgeTestHooks?: { queueLimitBytes: number } };
    hooks.__slimbridgeTestHooks = { queueLimitBytes: 100 };
    try {
      const { bridge, transport, diagnostics } = setup(); // no limit: the public createBridge
      bridge.emit('qb.ambient', padTo('qb.ambient', 150)); // over the ambient 100, within the fixed bound
      assert.equal(queuedBytes(bridge), 150, 'the event was queued: the ambient hook was not read');
      assert.deepEqual(diagnostics, [], 'nothing was dropped or reported');
      transport.answerHello();
      await flush();
      assert.deepEqual(eventNames(transport), ['qb.ambient'], 'the queued event was sent after the handshake');
      bridge.close();
    } finally {
      delete hooks.__slimbridgeTestHooks;
    }
  });

  test('the bound is the larger of 16 MiB and maxMessageSize, so a message over 16 MiB fits when maxMessageSize allows', async () => {
    const maxMessageSize = 17 * 1024 * 1024;
    const { bridge, transport, diagnostics } = setup(undefined, { maxMessageSize });
    const bytes = 16 * 1024 * 1024 + 1024; // over 16 MiB, within maxMessageSize
    bridge.emit('qb.big', padTo('qb.big', bytes));
    assert.equal(queuedBytes(bridge), bytes, 'the message over 16 MiB was queued, not dropped');
    assert.deepEqual(diagnostics, [], 'nothing was dropped or reported');
    transport.answerHello();
    await flush();
    assert.deepEqual(eventNames(transport), ['qb.big'], 'the big event was sent after the handshake');
    bridge.close();
  });

  test('the total goes down when a queued call times out', async () => {
    const { bridge } = setup(200);
    const promise = bridge.call('a.b', undefined, { timeout: 5 });
    assert.ok(queuedBytes(bridge) > 0, 'the call is queued while it waits');
    assert.equal(await rejectionCode(promise), ErrorCode.Timeout);
    assert.equal(queuedBytes(bridge), 0, 'the timed-out call left the queue and the total');
    bridge.close();
  });

  test('the total goes down when a queued call is cancelled', async () => {
    const { bridge } = setup(200);
    const controller = new AbortController();
    const promise = bridge.call('a.b', undefined, { signal: controller.signal });
    assert.ok(queuedBytes(bridge) > 0, 'the call is queued while it waits');
    controller.abort();
    assert.equal(await rejectionCode(promise), ErrorCode.Cancelled);
    assert.equal(queuedBytes(bridge), 0, 'the cancelled call left the queue and the total');
    bridge.close();
  });

  test('the total goes to zero when the queue is flushed on connect', async () => {
    const { bridge, transport } = setup(200);
    bridge.emit('qb.a', padTo('qb.a', 100));
    bridge.emit('qb.b', padTo('qb.b', 100));
    assert.equal(queuedBytes(bridge), 200);
    transport.answerHello();
    await flush();
    assert.equal(queuedBytes(bridge), 0, 'the flush emptied the queue and the total');
    assert.deepEqual(eventNames(transport), ['qb.a', 'qb.b']);
    bridge.close();
  });

  test('the total goes to zero when the bridge becomes unavailable', () => {
    const { bridge, transport } = setup(200);
    bridge.emit('qb.a', padTo('qb.a', 100));
    assert.ok(queuedBytes(bridge) > 0);
    // A hello error other than -32005 makes the bridge unavailable and empties the queue (§13.5).
    transport.answerHello({ error: { code: -32603, message: 'refused' } });
    assert.equal(bridge.state, 'unavailable');
    assert.equal(queuedBytes(bridge), 0, 'the dropped queue freed its total');
    bridge.close();
  });

  test('the total goes to zero when the bridge is closed', () => {
    const { bridge } = setup(200);
    bridge.emit('qb.a', padTo('qb.a', 100));
    assert.ok(queuedBytes(bridge) > 0);
    bridge.close();
    assert.equal(queuedBytes(bridge), 0, 'close() emptied the queue and the total');
  });
});