import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { describe, test } from 'node:test';

import { parseMessageText } from '../src/json.ts';
import { classifyMessage, isJsonObject, isReservedName, isValidId, isValidName } from '../src/protocol.ts';

const examplesDir = new URL('../../spec/examples/', import.meta.url);

/** Classifies an example file the way the bridge does before its stateful rows. */
function classifyText(text: string): string {
  const parsed = parseMessageText(text);
  if (parsed.kind !== 'ok') return parsed.kind;
  if (!isJsonObject(parsed.value)) return 'notAnObject';
  return classifyMessage(parsed.value).kind;
}

function readExamples(folder: 'valid' | 'invalid'): [string, string][] {
  const dir = new URL(`${folder}/`, examplesDir);
  return readdirSync(dir)
    .filter((name) => name.endsWith('.json'))
    .sort()
    .map((name) => [name, readFileSync(new URL(name, dir), 'utf8')]);
}

describe('spec examples', () => {
  test('every valid example classifies as the kind its file name says', () => {
    const examples = readExamples('valid');
    assert.ok(examples.length > 0);
    for (const [name, text] of examples) {
      const kind = classifyText(text);
      if (name.startsWith('request-')) assert.equal(kind, 'request', name);
      else if (name.startsWith('event-')) assert.equal(kind, 'event', name);
      else if (name.startsWith('response-error-')) assert.equal(kind, 'error', name);
      else if (name.startsWith('response-')) assert.equal(kind, 'result', name);
      else assert.fail(`Unexpected example name: ${name}`);
    }
  });

  test('every invalid example gets the outcome of its §11 row', () => {
    const expected: Record<string, string> = {
      'event-name-without-module.json': 'invalid',
      'event-with-id.json': 'invalid',
      'not-an-object.json': 'notAnObject',
      'request-and-event.json': 'invalidMessage',
      'request-empty-id.json': 'requestWithoutId',
      'request-id-too-long.json': 'requestWithoutId',
      'request-id-trailing-newline.json': 'requestWithoutId',
      'request-id-with-space.json': 'requestWithoutId',
      'request-method-snake-case.json': 'invalidMessage',
      'request-method-trailing-newline.json': 'invalidMessage',
      'request-method-uppercase-module.json': 'invalidMessage',
      'request-method-without-module.json': 'invalidMessage',
      'request-missing-id.json': 'requestWithoutId',
      'request-numeric-id.json': 'requestWithoutId',
      'request-params-array.json': 'invalidParams',
      'request-params-array-and-event.json': 'invalidMessage',
      'request-params-null.json': 'invalidParams',
      'response-error-fractional-code.json': 'invalid',
      'response-error-missing-code.json': 'invalid',
      'response-error-missing-message.json': 'invalid',
      'response-null-id.json': 'invalid',
      'response-result-and-error.json': 'invalid',
      'response-without-result-or-error.json': 'invalid',
    };
    const examples = readExamples('invalid');
    for (const [name, text] of examples) {
      // A new invalid example must be added to the table above.
      assert.ok(Object.hasOwn(expected, name), `No expected outcome for ${name}`);
      assert.equal(classifyText(text), expected[name], name);
    }
  });
});

describe('isValidId', () => {
  test('accepts 1 to 64 visible ASCII characters', () => {
    for (const id of ['a', 'js-1', '!~', 'x'.repeat(64)]) assert.equal(isValidId(id), true, id);
  });

  test('rejects other values', () => {
    for (const id of ['', 'x'.repeat(65), 'js 1', 'js-1\n', 'js-é', 'js-\t', 1, null, undefined]) {
      assert.equal(isValidId(id), false, JSON.stringify(id));
    }
  });
});

describe('isValidName', () => {
  test('accepts lowerCamelCase segments separated by dots', () => {
    for (const name of ['a.b', 'camera.takePhoto', 'a1.b2.c3', `a.${'b'.repeat(126)}`]) {
      assert.equal(isValidName(name), true, name);
    }
  });

  test('rejects other values', () => {
    for (const name of [
      'getInfo',
      'Device.getInfo',
      'device.get_info',
      'device.GetInfo',
      'device.',
      '.device',
      'device..getInfo',
      'device.getInfo\n',
      'device.1x',
      `a.${'b'.repeat(127)}`,
      1,
      null,
    ]) {
      assert.equal(isValidName(name), false, JSON.stringify(name));
    }
  });

  test('isReservedName matches only the slimbridge module', () => {
    assert.equal(isReservedName('slimbridge.hello'), true);
    assert.equal(isReservedName('slimbridgeX.hello'), false);
    assert.equal(isReservedName('app.slimbridge'), false);
  });
});

describe('classifyMessage', () => {
  test('keeps the difference between absent data and null data', () => {
    assert.deepEqual(classifyMessage({ event: 'a.b' }), { kind: 'event', event: 'a.b', data: undefined, hasData: false });
    assert.deepEqual(classifyMessage({ event: 'a.b', data: null }), { kind: 'event', event: 'a.b', data: null, hasData: true });
  });

  test('ignores unknown top-level members', () => {
    assert.equal(classifyMessage({ id: 'n-1', method: 'a.b', extra: 1 }).kind, 'request');
    assert.equal(classifyMessage({ id: 'n-1', result: 1, extra: 1 }).kind, 'result');
    assert.equal(classifyMessage({ event: 'a.b', extra: 1 }).kind, 'event');
  });

  test('applies the -32600 row before the -32602 row', () => {
    assert.equal(classifyMessage({ id: 'n-1', method: 'getInfo', params: [] }).kind, 'invalidMessage');
  });

  test('drops a request with an invalid id even when its method is invalid', () => {
    assert.equal(classifyMessage({ id: 1, method: 'getInfo' }).kind, 'requestWithoutId');
  });

  test('treats a non-string method as an invalid name', () => {
    assert.equal(classifyMessage({ id: 'n-1', method: 5 }).kind, 'invalidMessage');
  });

  test('rejects error codes outside the 32-bit signed range', () => {
    assert.equal(classifyMessage({ id: 'n-1', error: { code: 2147483648, message: 'x' } }).kind, 'invalid');
    assert.equal(classifyMessage({ id: 'n-1', error: { code: -2147483648, message: 'x' } }).kind, 'error');
  });

  test('rejects an error that is not an object', () => {
    assert.equal(classifyMessage({ id: 'n-1', error: 'failed' }).kind, 'invalid');
    assert.equal(classifyMessage({ id: 'n-1', error: null }).kind, 'invalid');
  });
});
