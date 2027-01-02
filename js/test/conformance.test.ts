/**
 * Tests of the conformance suite itself (conformance/): the runner page runs
 * every case against the Node reference native side and passes, a broken
 * native side fails the matching cases, and the runner follows
 * conformance/README.md for timeouts, strict wire, captures, capabilities,
 * fresh pages, and outstanding native work.
 */

import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { describe, test } from 'node:test';
import vm from 'node:vm';

import { buildCasesJs, CASES_JS, readCases } from '../../conformance/reference/build-cases.ts';
import { runSuite, type CaseResult, type Report } from '../../conformance/reference/harness.ts';
import { exceedsNestingDepth, FAULTS, ReferenceNative, type Fault } from '../../conformance/reference/native.ts';

import { createBridge } from '../src/index.ts';

type Case = Record<string, unknown>;

function byId(report: Report): Map<string, CaseResult> {
  return new Map(report.results.map((result) => [result.id, result]));
}

function failedIds(report: Report): string[] {
  return report.results.filter((result) => result.status === 'fail').map((result) => result.id).sort();
}

/** How many single-case suites `failedAlone` runs at once. */
const ALONE_CONCURRENCY = 4;

/** Runs each case in a suite of its own, with `faults`, and returns the IDs of the cases that fail. */
async function failedAlone(cases: readonly Case[], faults: readonly Fault[]): Promise<string[]> {
  const failed: string[] = [];
  let next = 0;
  const worker = async (): Promise<void> => {
    while (next < cases.length) {
      const testCase = cases[next++] as Case;
      failed.push(...failedIds(await runSuite({ cases: [testCase], faults })));
    }
  };
  await Promise.all(Array.from({ length: ALONE_CONCURRENCY }, worker));
  return failed.sort();
}

/** A shared case that calls conformance.echo and checks its wire messages: passes on a clean page. */
function echoCase(id: string): Case {
  return {
    id,
    title: 'An echo that passes on a clean page',
    spec: ['§4'],
    steps: [
      { op: 'call', method: 'conformance.echo', params: { n: 1 }, expect: { result: { n: 1 } } },
      { op: 'expectWire', direction: 'toNative', message: { id: { $capture: 'req' }, method: 'conformance.echo', params: { n: 1 } } },
      { op: 'expectWire', direction: 'toJs', message: { id: { $ref: 'req' }, result: { n: 1 } } },
    ],
  };
}

/** A shared case whose call times out before conformance.slowReply answers after `delayMs`. */
function slowReplyCase(id: string, delayMs: number): Case {
  return {
    id,
    title: 'Leaves a slow reply outstanding',
    spec: ['§9.3'],
    steps: [
      {
        op: 'call',
        method: 'conformance.slowReply',
        params: { delayMs },
        timeoutMs: 100,
        expect: { error: { code: -32001, message: { $type: 'string' } } },
      },
      { op: 'expectWire', direction: 'toNative', message: { id: { $type: 'string' }, method: 'conformance.slowReply', params: { delayMs } } },
    ],
  };
}

describe('conformance suite', () => {
  test('cases.js is generated from the current case files', async () => {
    assert.equal(await readFile(CASES_JS, 'utf8'), await buildCasesJs(), 'run node conformance/reference/build-cases.ts');
  });

  test('every case passes against the reference native side', async () => {
    const report = await runSuite();
    const cases = await readCases();
    assert.deepEqual(report.results.map((result) => result.id).sort(), cases.map((testCase) => testCase['id']).sort());
    for (const result of report.results) assert.equal(result.status, 'pass', JSON.stringify(result));
    assert.equal(report.format, 1);
    assert.equal(report.platform, 'node-reference');
    assert.deepEqual(report.protocolVersions, [1]);
    assert.deepEqual(report.capabilities, ['nativeEvents', 'nativeVersions']);
    assert.match(report.startedAt, /^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/);
  });

  describe('a broken reference native side fails the matching cases', () => {
    // Every case that observes the fault directly. Each case runs in its own
    // page, so that a stray message a fault leaves behind (a duplicate
    // response, a late event) cannot fail a later case on a shared page.
    const expected: Record<Fault, string[]> = {
      echoWithoutEmptyParams: ['ids/id-copied-unchanged', 'request/js-to-native-echo'],
      duplicateEchoResponse: [
        'handshake/native-late',
        'request/js-to-native-echo',
        'request/out-of-order-responses',
        'request/unknown-members-ignored',
        'size/native-accepts-limit',
        'size/nesting-at-limit',
        'size/round-trip-near-limit',
      ],
      errorDropsData: ['response/error-response'],
      emitAfterResponse: ['event/native-to-js', 'event/no-listener-dropped'],
      eventsNotRecorded: ['event/js-to-native', 'event/js-to-native-null-payload', 'handshake/event-before-handshake'],
      callJsDropsParams: ['request/native-to-js-call', 'response/js-callee-errors'],
      reusesTimedOutId: ['timeout/native-id-not-reused-after-timeout'],
      skipsConnectionCheck: ['handshake/connection-check'],
    };
    for (const fault of FAULTS) {
      test(fault, async () => {
        assert.deepEqual(await failedAlone(await readCases(), [fault]), expected[fault]);
      });
    }
  });

  test('a case that needs a missing capability is skipped', async () => {
    const report = await runSuite({ capabilities: ['nativeVersions'] });
    const result = byId(report).get('event/js-to-native');
    assert.deepEqual(result, {
      id: 'event/js-to-native',
      status: 'skipped',
      durationMs: 0,
      reason: 'The runner lacks the nativeEvents capability',
    });
    assert.deepEqual(failedIds(report), []);
  });
});

describe('the runner page', () => {
  test('a mismatch reports the step, the JSON Pointer, and both values', async () => {
    const report = await runSuite({
      cases: [
        {
          id: 'runner/mismatch',
          title: 'Expects another result',
          spec: ['§5'],
          steps: [
            { op: 'call', method: 'conformance.echo', params: { text: 'b' }, expect: { result: { text: 'b' } } },
            { op: 'call', method: 'conformance.echo', params: { text: 'b' }, expect: { result: { text: 'a' } } },
          ],
        },
      ],
    });
    const failure = report.results[0]?.failure;
    assert.equal(failure?.step, 1);
    assert.equal(failure?.path, '/result/text');
    assert.equal(failure?.expected, 'a');
    assert.equal(failure?.actual, 'b');
  });

  test('strict wire fails a case that leaves messages unconsumed, unless strict is off', async () => {
    const steps = [{ op: 'call', method: 'conformance.echo', expect: { result: {} } }];
    const report = await runSuite({
      cases: [
        { id: 'runner/strict', title: 'Leaves its wire messages', spec: ['§4'], steps },
        { id: 'runner/lenient', title: 'Leaves its wire messages', spec: ['§4'], setup: { wire: { strict: false } }, steps },
      ],
    });
    const results = byId(report);
    assert.equal(results.get('runner/strict')?.status, 'fail');
    assert.equal(results.get('runner/strict')?.failure?.step, null);
    assert.match(results.get('runner/strict')?.failure?.message ?? '', /2 wire message\(s\) were left unconsumed/);
    assert.equal(results.get('runner/lenient')?.status, 'pass');
  });

  test('a case that runs past its timeoutMs fails with step null', async () => {
    const report = await runSuite({
      cases: [{ id: 'runner/timeout', title: 'Waits too long', spec: ['§4'], timeoutMs: 100, steps: [{ op: 'wait', ms: 1000 }] }],
    });
    assert.equal(report.results[0]?.status, 'fail');
    assert.deepEqual(report.results[0]?.failure, { step: null, message: 'The case did not finish within 100 ms' });
  });

  test('a page that does not load in time fails every case with step null', async () => {
    const report = await runSuite({
      cases: [
        { id: 'runner/load-a', title: 'Never runs', spec: ['§4'], steps: [] },
        { id: 'runner/load-b', title: 'Never runs either', spec: ['§4'], steps: [] },
      ],
      loadTimeoutMs: 200,
      // A startup script that never returns: the page never finishes loading.
      pageStartupScript: 'for (;;) {}',
    });
    const failure = { step: null, message: 'The runner page did not load within 200 ms' };
    assert.deepEqual(report.results.map((result) => [result.id, result.status, result.failure]), [
      ['runner/load-a', 'fail', failure],
      ['runner/load-b', 'fail', failure],
    ]);
  });

  test('await checks the settling order only with inOrder', async () => {
    const start = [
      { op: 'call', method: 'conformance.slowReply', params: { delayMs: 200, result: 'slow' }, as: 'slow', expect: { result: 'slow' } },
      { op: 'call', method: 'conformance.slowReply', params: { delayMs: 10, result: 'fast' }, as: 'fast', expect: { result: 'fast' } },
    ];
    const wire = { wire: { strict: false } };
    const report = await runSuite({
      cases: [
        { id: 'runner/any-order', title: 'Any order', spec: ['§4'], setup: wire, steps: [...start, { op: 'await', calls: ['slow', 'fast'] }] },
        { id: 'runner/in-order', title: 'In order', spec: ['§4'], setup: wire, steps: [...start, { op: 'await', calls: ['fast', 'slow'], inOrder: true }] },
        { id: 'runner/wrong-order', title: 'Wrong order', spec: ['§4'], setup: wire, steps: [...start, { op: 'await', calls: ['slow', 'fast'], inOrder: true }] },
      ],
    });
    const results = byId(report);
    assert.equal(results.get('runner/any-order')?.status, 'pass');
    assert.equal(results.get('runner/in-order')?.status, 'pass');
    assert.equal(results.get('runner/wrong-order')?.status, 'fail');
    assert.equal(results.get('runner/wrong-order')?.failure?.step, 2);
  });

  test('JS handlers answer with a result, an error, or -32603 for a thrown error', async () => {
    const callJs = (method: string, expect: unknown): Case => ({
      op: 'call',
      method: 'conformance.callJs',
      params: { method },
      expect: { result: expect },
    });
    const report = await runSuite({
      cases: [
        {
          id: 'runner/handlers',
          title: 'Handlers',
          spec: ['§9'],
          setup: { wire: { strict: false } },
          steps: [
            { op: 'handle', method: 'page.ok', reply: { result: [1, '2'] }, delayMs: 5 },
            { op: 'handle', method: 'page.fails', reply: { error: { code: 7, message: 'no', data: { $why: null } } } },
            { op: 'handle', method: 'page.throws', reply: { throw: true } },
            callJs('page.ok', { result: [1, '2'] }),
            callJs('page.fails', { error: { code: 7, message: 'no', data: { $literal: { $why: null } } } }),
            callJs('page.throws', { error: { code: -32603, message: { $type: 'string' }, data: { $absent: true } } }),
            callJs('page.missing', { error: { code: -32601, message: { $type: ['string', 'null'] } } }),
          ],
        },
      ],
    });
    assert.equal(report.results[0]?.status, 'pass', JSON.stringify(report.results[0]));
  });

  test('a shared case that leaves a request outstanding fails, and the drained page runs the next case', async () => {
    const report = await runSuite({ cases: [slowReplyCase('runner/a-outstanding', 300), echoCase('runner/b-next')] });
    const [first, second] = report.results;
    assert.equal(first?.id, 'runner/a-outstanding');
    assert.equal(first?.status, 'fail');
    assert.equal(first?.failure?.step, null);
    assert.match(first?.failure?.message ?? '', /^The case left requests outstanding on the native side: c1-\d+$/);
    assert.deepEqual(second && { id: second.id, status: second.status }, { id: 'runner/b-next', status: 'pass' });
  });

  test('a late error to a malformed request is drained, and the next case does not see it', async () => {
    const report = await runSuite({
      malformedReplyDelayMs: 300,
      cases: [
        {
          id: 'runner/a-malformed',
          title: 'Times out before the error arrives',
          spec: ['§11'],
          steps: [
            { op: 'send', message: { id: 'm-1', method: 'conformance.echo', params: [] }, invalid: true },
            { op: 'expectWire', direction: 'toNative', message: { id: 'm-1', method: 'conformance.echo', params: [] } },
            { op: 'expectWire', direction: 'toJs', withinMs: 50, message: { id: 'm-1', error: { code: -32602, message: { $type: 'string' } } } },
          ],
        },
        echoCase('runner/b-next'),
      ],
    });
    const results = byId(report);
    assert.equal(results.get('runner/a-malformed')?.status, 'fail');
    assert.equal(results.get('runner/a-malformed')?.failure?.step, 2);
    assert.equal(results.get('runner/b-next')?.status, 'pass', JSON.stringify(results.get('runner/b-next')));
  });

  test('a late answer to the shim hello does not reach the first case', async () => {
    // The shim's own bridge answers the page's hello, and its answer can be
    // delayed past the runner's quiet window (#133). It answers a request the
    // case never sent, so no case may see it in its wire log: the cases pass
    // although the answer arrives while the first case is running.
    const report = await runSuite({
      helloResponseDelayMs: 500,
      cases: [echoCase('runner/late-hello-a'), echoCase('runner/late-hello-b')],
    });
    for (const result of report.results) assert.equal(result.status, 'pass', JSON.stringify(result));
  });

  test('a page that answers a hello result at once confirms the reference native side', () => {
    const sent: { id?: string; method?: string; event?: string }[] = [];
    const native: ReferenceNative = new ReferenceNative({
      send(text) {
        const message = JSON.parse(text) as (typeof sent)[number] & { result?: unknown };
        sent.push(message);
        // Handled inside `send`, before the ping goes out. No ping is answered.
        if (message.id === 'js-1') {
          native.receive('{"id":"js-2","method":"conformance.emit","params":{"event":"test.first"}}');
        }
      },
    });
    native.receive('{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}');
    assert.deepEqual(
      sent.map((message) => message.method ?? message.event ?? message.id),
      ['js-1', 'test.first', 'js-2', 'slimbridge.ping'],
    );
    // Still confirmed after the ping: an answer to it counts no more.
    native.receive('{"id":"native-ping-1","error":{"code":-32004,"message":"Not connected"}}');
    assert.equal(sent.some((message) => message.event === 'slimbridge.ready'), false);
    assert.deepEqual(native.diagnostics, []);
    native.close();
  });

  test('every hello result gets a ping, also when the next hello arrives at once', () => {
    const sent: string[] = [];
    const native: ReferenceNative = new ReferenceNative({
      send(text) {
        const message = JSON.parse(text) as { id?: string; method?: string; event?: string };
        sent.push(message.event ?? message.id!);
        // Handled inside `send`, before the first ping goes out.
        if (message.id === 'js-1') {
          native.receive('{"id":"js-2","method":"slimbridge.hello","params":{"versions":[1]}}');
        }
      },
    });
    native.receive('{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}');
    assert.deepEqual(sent.splice(0), ['js-1', 'js-2', 'native-ping-1', 'native-ping-2']);
    // Only the answer to the latest ping starts a retry, and only once.
    const notConnected = (ping: number): void =>
      native.receive(`{"id":"native-ping-${ping}","error":{"code":-32004,"message":"Not connected"}}`);
    notConnected(1);
    assert.deepEqual(sent, []);
    notConnected(2);
    notConnected(2);
    assert.deepEqual(sent, ['slimbridge.ready', 'native-ping-3']);
    assert.deepEqual(native.diagnostics, []);
    native.close();
  });

  test('the ping of a retry follows a hello sent in answer to its ready signal', () => {
    const pings: string[] = [];
    let hellos = 1;
    const native: ReferenceNative = new ReferenceNative({
      send(text) {
        const message = JSON.parse(text) as { id?: string; method?: string; event?: string };
        if (message.method === 'slimbridge.ping') pings.push(message.id!);
        if (message.event === 'slimbridge.ready') {
          native.receive(`{"id":"js-${++hellos}","method":"slimbridge.hello","params":{"versions":[1]}}`);
        }
      },
    });
    native.receive('{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}');
    native.receive('{"id":"native-ping-1","error":{"code":-32004,"message":"Not connected"}}');
    // One for the hello, and the one of the retry, which is the latest.
    assert.deepEqual(pings, ['native-ping-1', 'native-ping-2', 'native-ping-3']);
    native.receive('{"id":"native-ping-2","error":{"code":-32004,"message":"Not connected"}}');
    assert.equal(hellos, 2);
    native.close();
  });

  test('only the first answer to a ping counts for the retry that follows', async () => {
    // A scripted native side: the first hello result is lost, so the bridge
    // answers the ping with -32004. The case then answers the same ping again,
    // and only after that does the retry send its ready signal.
    let listener: ((text: string) => void) | undefined;
    let hellos = 0;
    const deliver = (message: unknown): void => void setTimeout(() => listener?.(JSON.stringify(message)), 0);
    const platform = {
      send(text: string): void {
        const message = JSON.parse(text) as { id: string; method?: string; result?: unknown };
        if (message.method === 'slimbridge.hello') {
          if (++hellos === 1) deliver({ id: 'native-ping-1', method: 'slimbridge.ping' });
          else deliver({ id: message.id, result: { version: 1 } });
        } else if (message.id === 'native-ping-1' && 'result' in message) {
          deliver({ event: 'slimbridge.ready' });
        }
      },
      onMessage(next: (text: string) => void): () => void {
        listener = next;
        return () => (listener = undefined);
      },
    };
    const hello = { method: 'slimbridge.hello', params: { versions: [1] } };
    const testCase = {
      id: 'runner/second-answer',
      title: 'Answers a ping twice',
      spec: ['§13.4'],
      setup: { page: 'fresh', native: { attach: 'afterLoad' }, wire: { includeHandshake: true } },
      steps: [
        { op: 'wait', ms: 50 },
        { op: 'send', message: { id: 'native-ping-1', result: null } },
        { op: 'expectState', state: 'connected', withinMs: 2000 },
        { op: 'expectWire', direction: 'toNative', message: { id: { $type: 'string' }, ...hello } },
        { op: 'expectWire', direction: 'toNative', message: { id: { $capture: 'hello' }, ...hello } },
        // The ready signal of the retry is check traffic, so it is not here.
        { op: 'expectWire', direction: 'toJs', message: { id: { $ref: 'hello' }, result: { version: 1 } } },
      ],
    };
    const page = vm.createContext({
      SlimBridge: { createBridge, detectTransport: () => platform },
      __slimbridgeConformanceCases: [testCase],
      location: { search: `?case=${encodeURIComponent(testCase.id)}` },
      setTimeout,
      clearTimeout,
    });
    vm.runInContext(await readFile(new URL('../../conformance/runner/runner.js', import.meta.url), 'utf8'), page);
    const state = page['__slimbridgeConformance'] as { done: boolean; error?: string; report: Report };
    for (const limit = Date.now() + 5000; !state.done && Date.now() < limit; ) await new Promise((done) => setTimeout(done, 10));
    assert.equal(state.error, undefined);
    assert.equal(state.report.results[0]?.status, 'pass', JSON.stringify(state.report));
  });

  test('when the drain does not finish, the remaining shared cases run in fresh pages, in order', async () => {
    const report = await runSuite({
      cases: [slowReplyCase('runner/a-stuck', 3000), echoCase('runner/b-moved'), echoCase('runner/c-moved')],
    });
    assert.deepEqual(
      report.results.map((result) => [result.id, result.status]),
      [
        ['runner/a-stuck', 'fail'],
        ['runner/b-moved', 'pass'],
        ['runner/c-moved', 'pass'],
      ],
    );
  });

  test('fresh pages: late attachment, no native side, and a version mismatch', async () => {
    const report = await runSuite({
      cases: [
        {
          id: 'fresh/after-load',
          title: 'The native side attaches after the page loads',
          spec: ['§13.4'],
          setup: { page: 'fresh', native: { attach: 'afterLoad', attachDelayMs: 50 } },
          steps: [
            { op: 'expectState', state: 'connected', withinMs: 2000 },
            ...echoCase('x/y')['steps'] as Case[],
          ],
        },
        {
          id: 'fresh/after-load-handshake',
          title: 'The first hello is lost, and ready brings a second one',
          spec: ['§13.4'],
          setup: { page: 'fresh', native: { attach: 'afterLoad' }, wire: { includeHandshake: true } },
          steps: [
            { op: 'expectState', state: 'connected', withinMs: 2000 },
            { op: 'expectWire', direction: 'toNative', message: { id: { $capture: 'lost' }, method: 'slimbridge.hello', params: { versions: [1] } } },
            { op: 'expectWire', direction: 'toJs', message: { event: 'slimbridge.ready' } },
            { op: 'expectWire', direction: 'toNative', message: { id: { $capture: 'hello' }, method: 'slimbridge.hello', params: { versions: [1] } } },
            { op: 'expectWire', direction: 'toJs', message: { id: { $ref: 'hello' }, result: { version: 1 } } },
          ],
        },
        {
          id: 'fresh/never',
          title: 'No native side',
          spec: ['§13.4'],
          setup: { page: 'fresh', native: { attach: 'never' }, bridge: { handshakeTimeoutMs: 200 } },
          steps: [
            { op: 'expectState', state: 'unavailable', withinMs: 1000 },
            { op: 'call', method: 'conformance.echo', expect: { error: { code: -32004, message: { $type: 'string' } } } },
          ],
        },
        {
          id: 'fresh/mismatch',
          title: 'No version in common',
          spec: ['§13.3'],
          requires: ['nativeVersions'],
          setup: { page: 'fresh', native: { versions: [2] }, wire: { includeHandshake: true } },
          steps: [
            { op: 'expectState', state: 'incompatible' },
            { op: 'expectWire', direction: 'toNative', message: { id: { $capture: 'hello' }, method: 'slimbridge.hello', params: { versions: [1] } } },
            { op: 'expectWire', direction: 'toJs', message: { id: { $ref: 'hello' }, error: { code: -32005, message: { $type: 'string' }, data: { versions: [2] } } } },
          ],
        },
      ],
    });
    for (const result of report.results) assert.equal(result.status, 'pass', JSON.stringify(result));
    assert.equal(report.results.length, 4);
  });
});

describe('the reference native side', () => {
  test('measures nesting outside strings', () => {
    assert.equal(exceedsNestingDepth('[[["[[[["]]]', 3), false);
    assert.equal(exceedsNestingDepth('[[[[]]]]', 3), true);
    assert.equal(exceedsNestingDepth('{"a\\"[[[[":1}', 1), false);
  });

  test('asks a page that is not connected three times, and a later request confirms it', () => {
    const sent: { id?: string; method?: string; event?: string }[] = [];
    const native = new ReferenceNative({ send: (text) => sent.push(JSON.parse(text) as (typeof sent)[number]) });
    native.receive('{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}');
    for (let n = 1; n <= 4; n++) {
      native.receive(`{"id":"native-ping-${n}","error":{"code":-32004,"message":"Not connected"}}`);
    }
    assert.deepEqual(
      sent.slice(1).map((message) => message.id ?? message.event),
      ['native-ping-1', 'slimbridge.ready', 'native-ping-2', 'slimbridge.ready', 'native-ping-3', 'slimbridge.ready', 'native-ping-4'],
    );
    sent.length = 0;
    native.receive('{"id":"js-2","method":"conformance.emit","params":{"event":"page.changed"}}');
    assert.deepEqual(sent, [{ event: 'page.changed' }, { id: 'js-2', result: null }]);
    native.close();
  });
});
