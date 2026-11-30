import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { describe, test } from 'node:test';
import { pathToFileURL } from 'node:url';
import vm from 'node:vm';

import { buildShim, findStaleCopies, SHIM_SIZE_BUDGET } from '../scripts/shim-build.ts';
import { flush } from './mock-transport.ts';

const shim = await buildShim();

/** The shim's API, as the page sees it (objects come from the context's realm). */
interface ShimApi {
  createBridge(options: { transport: StubTransport }): {
    call(method: string, params?: object, options?: { timeout?: number }): Promise<unknown>;
    on(event: string, listener: (data: unknown) => void): () => void;
  };
  BridgeError: new (...args: never[]) => Error & { code: number };
  ErrorCode: Record<string, number>;
  DEFAULT_MAX_MESSAGE_SIZE: number;
  DEFAULT_TIMEOUT: number;
  protocolVersions: readonly number[];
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
function inject(
  context: vm.Context = vm.createContext({ setTimeout, clearTimeout }),
): { context: vm.Context; api: ShimApi } {
  vm.runInContext(shim, context);
  return { context, api: vm.runInContext('SlimBridge', context) as ShimApi };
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
    assert.deepEqual([...api.protocolVersions], [1]);
    assert.ok(Object.isFrozen(api.protocolVersions));
    assert.ok(Object.isFrozen(api));
  });

  test('cannot be replaced by the page', () => {
    const { context, api } = inject();
    vm.runInContext('globalThis.SlimBridge = 1;', context);
    assert.equal(vm.runInContext('SlimBridge', context), api);
  });

  test('keeps the first shim when injected again', () => {
    const { context, api } = inject();
    assert.doesNotThrow(() => vm.runInContext(shim, context));
    assert.equal(vm.runInContext('SlimBridge', context), api);
  });

  test('leaves an existing SlimBridge global alone', () => {
    const context = vm.createContext({});
    vm.runInContext('globalThis.SlimBridge = "page";', context);
    vm.runInContext(shim, context);
    assert.equal(vm.runInContext('SlimBridge', context), 'page');
  });

  test('round-trips a call, an error, and an event over a transport', async () => {
    const { api } = inject();
    const { transport, sent, deliver } = stubTransport();
    const bridge = api.createBridge({ transport });

    const call = bridge.call('demo.echo', { text: 'hi' });
    const request = JSON.parse(sent[0] ?? '') as { id: string; method: string; params: unknown };
    assert.equal(request.method, 'demo.echo');
    assert.deepEqual(request.params, { text: 'hi' });
    deliver({ id: request.id, result: { text: 'hi' } });
    assert.equal(((await call) as { text: string }).text, 'hi');

    const failing = bridge.call('demo.fail');
    const failingRequest = JSON.parse(sent[1] ?? '') as { id: string };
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
    const error = await bridge.call('demo.slow', undefined, { timeout: 10 }).then(
      () => assert.fail('Expected the call to reject'),
      (reason: unknown) => reason,
    );
    assert.ok(error instanceof api.BridgeError);
    assert.equal((error as { code: number }).code, -32001);

    // A response to the timed-out call is dropped, and cannot settle a new call.
    const lateId = (JSON.parse(sent[0] ?? '') as { id: string }).id;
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
