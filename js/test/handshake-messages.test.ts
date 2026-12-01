import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { HELLO_METHOD, helloRequestText, isVersionList, parseHelloResult, READY_EVENT } from '../src/handshake.ts';

describe('handshake messages', () => {
  test('names the hello request and the ready event', () => {
    assert.equal(HELLO_METHOD, 'slimbridge.hello');
    assert.equal(READY_EVENT, 'slimbridge.ready');
  });

  test('isVersionList accepts non-empty lists of unique versions in any order', () => {
    for (const value of [[1], [1, 2], [2, 1], [2147483647]]) assert.equal(isVersionList(value), true, JSON.stringify(value));
  });

  test('isVersionList rejects anything else', () => {
    for (const value of [
      undefined,
      null,
      1,
      '1',
      {},
      [],
      [1, 1],
      [0],
      [-1],
      [1.5],
      ['1'],
      [null],
      [2147483648],
      [Number.NaN],
      [Number.POSITIVE_INFINITY],
    ]) {
      assert.equal(isVersionList(value), false, String(JSON.stringify(value)));
    }
  });

  test('helloRequestText builds the hello request', () => {
    assert.equal(helloRequestText('js-1', [1]), '{"id":"js-1","method":"slimbridge.hello","params":{"versions":[1]}}');
    assert.deepEqual(JSON.parse(helloRequestText('js-2', Object.freeze([1, 2]))), {
      id: 'js-2',
      method: 'slimbridge.hello',
      params: { versions: [1, 2] },
    });
  });

  test('parseHelloResult reads an offered version and ignores unknown members', () => {
    assert.deepEqual(parseHelloResult({ version: 1 }, [1]), { version: 1 });
    assert.deepEqual(parseHelloResult({ version: 2, vendor: 'example' }, [1, 2]), { version: 2 });
  });

  test('parseHelloResult rejects a result that is not an object with an offered version', () => {
    for (const result of [1, null, 'x', [], [{ version: 1 }], {}, { version: '1' }, { version: 1.5 }, { version: 0 }, { version: 2 }]) {
      assert.equal(parseHelloResult(result, [1]), undefined, JSON.stringify(result));
    }
  });
});
