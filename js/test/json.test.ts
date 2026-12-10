import assert from 'node:assert/strict';
import { describe, test } from 'node:test';

import { countNestingDepth, exceedsUtf8Limit, findDuplicateMemberName, parseMessageText, utf8ByteLength } from '../src/json.ts';

describe('utf8ByteLength', () => {
  test('matches TextEncoder for ASCII, multi-byte, and astral characters', () => {
    for (const text of ['', 'abc', 'é', 'ß€', '日本語', '😀', 'a😀b€c', '߿ࠀ￿']) {
      assert.equal(utf8ByteLength(text), new TextEncoder().encode(text).length, JSON.stringify(text));
    }
  });

  test('counts a lone surrogate as the 3 bytes of U+FFFD', () => {
    for (const text of ['\ud800', '\udc00', 'a\ud800b', '\ud800\ud800', '\udc00\ud800']) {
      assert.equal(utf8ByteLength(text), new TextEncoder().encode(text).length, JSON.stringify(text));
    }
  });
});

describe('exceedsUtf8Limit', () => {
  test('compares the UTF-8 length with the limit', () => {
    assert.equal(exceedsUtf8Limit('abcd', 4), false);
    assert.equal(exceedsUtf8Limit('abcde', 4), true);
    assert.equal(exceedsUtf8Limit('€', 3), false); // 3 bytes
    assert.equal(exceedsUtf8Limit('€€', 5), true); // 6 bytes, 2 code units
    assert.equal(exceedsUtf8Limit('😀', 4), false); // 4 bytes, 2 code units
    assert.equal(exceedsUtf8Limit('😀', 3), true);
  });
});

describe('countNestingDepth', () => {
  test('counts the deepest nesting of arrays and objects', () => {
    assert.equal(countNestingDepth('[]'), 1);
    assert.equal(countNestingDepth('{}'), 1);
    assert.equal(countNestingDepth('[[]]'), 2);
    assert.equal(countNestingDepth('{"a":{"b":[]}}'), 3);
    assert.equal(countNestingDepth('[[[[]]]]'), 4);
    assert.equal(countNestingDepth('"a"'), 0);
    assert.equal(countNestingDepth('1'), 0);
  });

  test('does not count braces and brackets inside a string', () => {
    assert.equal(countNestingDepth('"{"'), 0);
    assert.equal(countNestingDepth('{"a":"[["}'), 1);
    assert.equal(countNestingDepth('{"a":"\\""}'), 1);
  });

  test('does not count an escaped quote as the end of a string', () => {
    assert.equal(countNestingDepth('{"a":"[\\"]"}'), 1);
    assert.equal(countNestingDepth('{"a":"\\\\"}'), 1);
  });

  test('does not overflow the stack on deeply nested input', () => {
    const depth = 200_000;
    const text = `${'[{"a":'.repeat(depth)}1${'}]'.repeat(depth)}`;
    assert.equal(countNestingDepth(text), 2 * depth);
  });
});

describe('findDuplicateMemberName', () => {
  test('returns undefined when every object has distinct names', () => {
    for (const text of [
      '{}',
      '[]',
      '"a"',
      '{"a":1,"b":{"a":2},"c":[{"a":3},{"a":4}]}',
      '{"a":"a","b":"a"}',
      '{"a":{"b":1},"b":{"b":1}}',
      '[{"a":1},{"a":1}]',
      '{"a\\"b":1,"a":2,"b":3}',
      ' { "x" : [ 1 , { "y" : null } ] , "y" : true } ',
    ]) {
      assert.equal(findDuplicateMemberName(text), undefined, text);
    }
  });

  test('finds duplicates at the top level, nested, and inside arrays', () => {
    assert.equal(findDuplicateMemberName('{"id":"js-1","id":"js-2"}'), 'id');
    assert.equal(findDuplicateMemberName('{"params":{"q":1,"q":2}}'), 'q');
    assert.equal(findDuplicateMemberName('{"a":[1,{"b":1,"c":2,"b":3}]}'), 'b');
    assert.equal(findDuplicateMemberName('[[{"z":1,"z":1}]]'), 'z');
  });

  test('compares names after decoding escapes', () => {
    assert.equal(findDuplicateMemberName('{"a":1,"\\u0061":2}'), 'a');
    assert.equal(findDuplicateMemberName('{"\\"":1,"\\u0022":2}'), '"');
  });

  test('handles __proto__ like any other name', () => {
    assert.equal(findDuplicateMemberName('{"__proto__":1}'), undefined);
    assert.equal(findDuplicateMemberName('{"__proto__":1,"__proto__":2}'), '__proto__');
  });

  test('does not overflow the stack on deeply nested input', () => {
    const depth = 200_000;
    const text = `${'[{"a":'.repeat(depth)}1${'}]'.repeat(depth)}`;
    assert.equal(findDuplicateMemberName(text), undefined);
  });
});

describe('parseMessageText', () => {
  test('parses valid JSON', () => {
    assert.deepEqual(parseMessageText('{"event":"a.b"}'), { kind: 'ok', value: { event: 'a.b' } });
    assert.deepEqual(parseMessageText('[1]'), { kind: 'ok', value: [1] });
  });

  test('reports invalid JSON without throwing', () => {
    for (const text of ['', '{', '{"a":1,}', "{'a':1}", 'undefined', '{"a":1} {"b":2}']) {
      assert.deepEqual(parseMessageText(text), { kind: 'invalidJson' }, text);
    }
  });

  test('reports duplicate member names', () => {
    assert.deepEqual(parseMessageText('{"a":1,"a":1}'), { kind: 'duplicateMember', name: 'a' });
  });
});
