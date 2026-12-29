/**
 * Fuzzes the inbound path with malformed messages (docs/threat-model.md,
 * "Fuzzing"): the spec's example messages, mutated by a seeded generator, so
 * a run is deterministic and a failure names the input that caused it.
 *
 * SLIMBRIDGE_FUZZ_ITERATIONS sets the number of inputs of each test, and
 * SLIMBRIDGE_FUZZ_SEED the seed.
 */

import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { describe, test } from 'node:test';

import { createBridge, type Diagnostic } from '../src/index.ts';
import { countNestingDepth, MAX_DEPTH, parseMessageText } from '../src/json.ts';
import { isJsonObject, isValidId } from '../src/protocol.ts';
import { flush, MockTransport } from './mock-transport.ts';

const ITERATIONS = Number(process.env['SLIMBRIDGE_FUZZ_ITERATIONS'] ?? 20_000);
const SEED = Number(process.env['SLIMBRIDGE_FUZZ_SEED'] ?? 57);

/** Texts that parsers and validators commonly get wrong. */
const TOKENS = [
  '{', '}', '[', ']', ':', ',', '"', '\\', '\\u', '\\ud800', '\\udc00', '\\u0000', '\u0000', '\n', '\u2028', '\ufeff',
  '\ud800', '\udc00', '😀', 'null', 'true', 'false', '-', '-0', '01', '1.', '1e', '1e999999999', '1e-999999999',
  '9'.repeat(400), '"id":"js-1",', '"id":1,', '"method":"device.echo",', '"method":"slimbridge.hello",',
  '"method":"slimbridge.ready",', '"event":"slimbridge.ready",', '"event":"a.b",', '"params":[],', '"params":{},',
  '"result":null,', '"error":{"code":1,"message":""},', '"versions":[1]', '"__proto__":{},', '"constructor":1,',
  '['.repeat(600), '{"a":'.repeat(600),
];

function readCorpus(): string[] {
  const corpus: string[] = [];
  for (const folder of ['valid', 'invalid', 'handshake/valid', 'handshake/invalid']) {
    const dir = new URL(`../../spec/examples/${folder}/`, import.meta.url);
    for (const name of readdirSync(dir).sort()) {
      if (name.endsWith('.json')) corpus.push(readFileSync(new URL(name, dir), 'utf8').trim());
    }
  }
  assert.ok(corpus.length > 0);
  // Requests that reach a handler.
  corpus.push('{"id":"js-1","method":"device.echo","params":{"a":[1,{"b":"c"}],"d":null}}', '{"id":"js-2","method":"device.fail"}');
  return corpus;
}

/** A mulberry32 generator: small, and the same on every engine. */
function createRandom(seed: number): (limit: number) => number {
  let state = seed >>> 0;
  return (limit) => {
    state = (state + 0x6d2b79f5) >>> 0;
    let mixed = Math.imul(state ^ (state >>> 15), state | 1);
    mixed ^= mixed + Math.imul(mixed ^ (mixed >>> 7), mixed | 61);
    return ((mixed ^ (mixed >>> 14)) >>> 0) % limit;
  };
}

function createInputs(seed: number): () => string {
  const random = createRandom(seed);
  const corpus = readCorpus();
  const pick = (values: readonly string[]): string => values[random(values.length)] as string;
  return () => {
    let text = pick(corpus);
    for (let count = random(4); count >= 0; count--) {
      const start = random(text.length + 1);
      const end = Math.min(text.length, start + random(12));
      switch (random(5)) {
        case 0: // Remove a range.
          text = text.slice(0, start) + text.slice(end);
          break;
        case 1: // Insert a token.
          text = text.slice(0, start) + pick(TOKENS) + text.slice(start);
          break;
        case 2: // Replace a range with a token.
          text = text.slice(0, start) + pick(TOKENS) + text.slice(end);
          break;
        case 3: // Repeat a range.
          text = text.slice(0, end) + text.slice(start);
          break;
        default: { // Continue with the end of another message.
          const other = pick(corpus);
          text = text.slice(0, start) + other.slice(random(other.length + 1));
        }
      }
    }
    return text;
  };
}

/** The members written in the valid JSON `text`: its colons outside strings. */
function countWrittenMembers(text: string): number {
  return text.replace(/"(?:[^"\\]|\\.)*"/gs, '').split(':').length - 1;
}

/** The members in the parsed `value`, where a duplicate is lost. */
function countParsedMembers(value: unknown): number {
  let count = 0;
  const pending = [value];
  while (pending.length > 0) {
    const next = pending.pop();
    if (typeof next !== 'object' || next === null) continue;
    if (!Array.isArray(next)) count += Object.keys(next).length;
    pending.push(...Object.values(next));
  }
  return count;
}

describe('fuzzing', () => {
  test('the parser accepts what JSON.parse accepts, except duplicate members', () => {
    const nextInput = createInputs(SEED);
    const outcomes = { ok: 0, invalidJson: 0, duplicateMember: 0 };
    for (let i = 0; i < ITERATIONS; i++) {
      const text = nextInput();
      const where = `input ${i}: ${JSON.stringify(text)}`;
      const parsed = parseMessageText(text);
      outcomes[parsed.kind]++;
      let value: unknown;
      try {
        value = JSON.parse(text);
      } catch {
        assert.equal(parsed.kind, 'invalidJson', where);
        continue;
      }
      const lost = countWrittenMembers(text) - countParsedMembers(value);
      assert.equal(parsed.kind, lost === 0 ? 'ok' : 'duplicateMember', where);
      if (parsed.kind === 'ok') assert.deepEqual(parsed.value, value, where);
    }
    // The inputs reach every outcome, so the comparison above means something.
    for (const [kind, count] of Object.entries(outcomes)) assert.ok(count > 0, kind);
  });

  test('the bridge survives malformed messages, and answers only requests', async () => {
    const nextInput = createInputs(SEED + 1);
    const transport = new MockTransport();
    const diagnostics: Diagnostic[] = [];
    const bridge = createBridge({ transport, onDiagnostic: (diagnostic) => diagnostics.push(diagnostic) });
    bridge.handle('device.echo', (params) => params);
    bridge.handle('device.fail', () => {
      throw new Error('secret detail');
    });
    bridge.on('a.b', () => {});
    transport.answerHello();
    assert.equal(bridge.state, 'connected');

    for (let i = 0; i < ITERATIONS; i++) {
      transport.sent.length = 0;
      diagnostics.length = 0;
      const text = nextInput();
      const where = `input ${i}: ${JSON.stringify(text)}`;
      transport.deliver(text);
      await Promise.resolve();
      await flush();

      assert.ok(transport.sent.length <= 1, where);
      for (const answer of transport.sentMessages()) {
        assert.ok(isValidId(answer['id']), where);
        assert.notEqual('result' in answer, 'error' in answer, where);
        assert.ok(!('method' in answer) && !('event' in answer), where);
        // Only a request is answered, and with its own ID.
        const request: unknown = JSON.parse(text);
        assert.ok(isJsonObject(request) && 'method' in request && request['id'] === answer['id'], where);
        assert.ok(countNestingDepth(text) <= MAX_DEPTH, where);
      }
      assert.ok(!transport.sent.join().includes('secret detail'), where);
      // The bridge's own guards caught nothing: no input made it throw.
      assert.ok(!diagnostics.some(({ message }) => /could not be handled|Failed to answer/.test(message)), where);
      assert.equal(bridge.state, 'connected', where);
    }

    transport.sent.length = 0;
    transport.deliver('{"id":"probe","method":"device.echo","params":{"alive":true}}');
    await flush();
    assert.deepEqual(transport.sentMessages(), [{ id: 'probe', result: { alive: true } }]);
    bridge.close();
  });
});
