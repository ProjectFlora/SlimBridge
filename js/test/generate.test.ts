/**
 * Tests for the method-definition generator (issue #56): the parser and
 * validator, the wrapper emitter, and the generate/check CLI.
 */
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtemp, mkdir, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { describe, test } from 'node:test';

import { parseDefinitionFile } from '../src/generate/definitions.ts';
import type { DefinitionFile, TypeExpression } from '../src/generate/definitions.ts';
import { emitModule } from '../src/generate/emit.ts';
import { main, runGenerate } from '../src/generate/cli.ts';

const SPEC_EXAMPLES = new URL('../../spec/examples/method-definitions/', import.meta.url);
const FIXTURES = new URL('./fixtures/', import.meta.url);

function parse(doc: unknown, fileName = 'test.json') {
  return parseDefinitionFile(fileName, JSON.stringify(doc));
}

function emitOf(doc: unknown, options?: { readonly fileName?: string; readonly importSource?: string }): string {
  return emitModule(parse(doc), {
    fileName: options?.fileName ?? 'test.json',
    importSource: options?.importSource ?? 'slimbridge',
  });
}

/** Runs a function with the console silenced, and returns its result. */
async function quiet(run: () => Promise<number>): Promise<number> {
  const log = console.log;
  const error = console.error;
  console.log = () => {};
  console.error = () => {};
  try {
    return await run();
  } finally {
    console.log = log;
    console.error = error;
  }
}

async function tempDirs(): Promise<{ readonly defs: URL; readonly out: URL; readonly cleanup: () => Promise<void> }> {
  const root = await mkdtemp(path.join(tmpdir(), 'slimbridge-generate-'));
  const defs = pathToFileURL(`${root}/definitions/`);
  const out = pathToFileURL(`${root}/out/`);
  await mkdir(defs, { recursive: true });
  return { defs, out, cleanup: () => rm(new URL('.', defs), { recursive: true, force: true }) };
}

const ALPHA = { format: 1, module: 'alpha', methods: { go: { result: { type: 'string' } } }, events: {} };
const BETA = { format: 1, module: 'beta', methods: {}, events: { ping: {} } };

describe('parseDefinitionFile', () => {
  test('reads a complete file into its parts', () => {
    const file = parse({
      format: 1,
      module: 'mod',
      methods: {
        greet: {
          description: 'Greets',
          params: { $ref: '#/$defs/Who' },
          result: { type: 'string' },
          errors: [7],
          futureMember: 'ignored',
        },
      },
      events: {
        tick: { data: { type: 'integer' }, description: 'Ticks' },
        ping: {},
      },
      $defs: {
        Who: { type: 'object', properties: { name: { type: 'string' } }, required: ['name'] },
      },
      futureTopLevel: 'ignored',
    });
    assert.equal(file.module, 'mod');
    const greet = file.methods['greet'];
    assert.ok(greet !== undefined);
    assert.equal(greet.description, 'Greets');
    assert.equal(greet.params?.kind, 'ref');
    assert.equal(greet.result.kind, 'string');
    assert.deepEqual(greet.errors, [7]);
    const tick = file.events['tick'];
    assert.ok(tick !== undefined);
    assert.equal(tick.data?.kind, 'integer');
    const ping = file.events['ping'];
    assert.ok(ping !== undefined);
    assert.equal(ping.data, undefined, 'an event without data carries no payload');
    assert.equal(file.defs['Who']?.kind, 'record');
  });

  const rejections: ReadonlyArray<readonly [string, string | Record<string, unknown>, string]> = [
    ['invalid JSON', '{ not json', 'not valid JSON'],
    ['top-level array', '[]', 'must be a JSON object'],
    ['unsupported format', { format: 2, module: 'mod', methods: {}, events: {} }, 'unsupported format 2'],
    ['missing format', { module: 'mod', methods: {}, events: {} }, 'format is required'],
    ['reserved module', { format: 1, module: 'slimbridge', methods: {}, events: {} }, 'reserved'],
    ['upper-case module', { format: 1, module: 'Demo', methods: {}, events: {} }, 'lowerCamelCase'],
    ['missing methods', { format: 1, module: 'mod', events: {} }, 'methods is required'],
    ['missing events', { format: 1, module: 'mod', methods: {} }, 'events is required'],
    ['upper-case member', { format: 1, module: 'mod', methods: { Add: { result: { type: 'null' } } }, events: {} }, 'lowerCamelCase'],
    ['over-long full name', { format: 1, module: 'mod', methods: { [`${'a'.repeat(125)}`]: { result: { type: 'null' } } }, events: {} }, '128 characters'],
    [
      'over-long event name',
      { format: 1, module: 'mod', methods: {}, events: { [`${'b'.repeat(125)}`]: {} } },
      '128 characters',
    ],
    ['unknown type', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: 'foo' } } }, 'unknown type'],
    ['missing result', { format: 1, module: 'mod', methods: { go: {} }, events: {} }, 'result is required'],
    [
      'params that are not an object',
      { format: 1, module: 'mod', methods: { go: { params: { type: 'string' }, result: { type: 'null' } } }, events: {} },
      'params must describe a JSON object',
    ],
    [
      'params ref to a scalar',
      {
        format: 1,
        module: 'mod',
        methods: { go: { params: { $ref: '#/$defs/Name' }, result: { type: 'null' } } },
        events: {},
        $defs: { Name: { type: 'string' } },
      },
      'params must describe a JSON object',
    ],
    ['error code zero', { format: 1, module: 'mod', methods: { go: { result: { type: 'null' }, errors: [0] } }, events: {} }, 'integer from 1 to'],
    ['duplicate error code', { format: 1, module: 'mod', methods: { go: { result: { type: 'null' }, errors: [1, 1] } }, events: {} }, 'duplicate error code'],
    ['error code over the wire range', { format: 1, module: 'mod', methods: { go: { result: { type: 'null' }, errors: [2147483648] } }, events: {} }, 'integer from 1 to'],
    ['empty enum', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: 'string', enum: [] } } }, 'non-empty array'],
    ['duplicate enum value', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: 'string', enum: ['a', 'a'] } } }, 'duplicate enum value'],
    [
      'unsafe integer enum value',
      { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: 'integer', enum: [9007199254740992] } } },
      'safe integer',
    ],
    ['enum on a non-numeric type', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: 'boolean', enum: [true] } } }, 'unexpected members'],
    ['unknown $ref', { format: 1, module: 'mod', methods: { go: { result: { $ref: '#/$defs/Missing' } } }, events: {} }, 'unknown reference'],
    ['malformed $ref', { format: 1, module: 'mod', methods: { go: { result: { $ref: '#/$defs' } } }, events: {} }, 'must be of the form'],
    [
      'unknown member in a type expression',
      { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: 'string', minimum: 1 } } },
      'unexpected members',
    ],
    ['bare object type', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: 'object' } } }, 'needs "properties"'],
    [
      'record and map combined',
      {
        format: 1,
        module: 'mod',
        methods: {},
        events: {},
        $defs: { L: { type: 'object', properties: { a: { type: 'string' } }, additionalProperties: { type: 'string' } } },
      },
      'a map expression allows only',
    ],
    [
      'required name not in properties',
      {
        format: 1,
        module: 'mod',
        methods: {},
        events: {},
        $defs: { L: { type: 'object', properties: { a: { type: 'string' } }, required: ['b'] } },
      },
      'not a key of properties',
    ],
    ['upper-case property name', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: 'object', properties: { A: { type: 'string' } } } } }, 'lowerCamelCase'],
    ['anyOf with one branch', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { anyOf: [{ type: 'string' }] } } }, 'exactly two branches'],
    ['anyOf with three branches', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { anyOf: [{ type: 'string' }, { type: 'null' }, { type: 'integer' }] } } }, 'exactly two branches'],
    ['anyOf with two null branches', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { anyOf: [{ type: 'null' }, { type: 'null' }] } } }, 'exactly one anyOf branch'],
    ['type array', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { type: ['string', 'null'] } } }, 'type must be a string'],
    ['lower-case $defs name', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { level: { type: 'string' } } }, 'PascalCase'],
    [
      'nullable through a $ref',
      {
        format: 1,
        module: 'mod',
        methods: {},
        events: {},
        $defs: {
          Maybe: { anyOf: [{ type: 'string' }, { type: 'null' }] },
          Outer: { anyOf: [{ $ref: '#/$defs/Maybe' }, { type: 'null' }] },
        },
      },
      'must not itself be nullable',
    ],
    ['nullable alias of null', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { L: { anyOf: [{ $ref: '#/$defs/L' }, { type: 'null' }] } } }, 'must not itself be nullable'],
    ['alias cycle', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { A: { $ref: '#/$defs/B' }, B: { $ref: '#/$defs/A' } } }, 'does not pass through a record, a map, or an array'],
    [
      'alias cycle through a nullable branch',
      {
        format: 1,
        module: 'mod',
        methods: {},
        events: {},
        $defs: {
          A: { $ref: '#/$defs/B' },
          B: { $ref: '#/$defs/A' },
          Maybe: { anyOf: [{ $ref: '#/$defs/A' }, { type: 'null' }] },
        },
      },
      'does not pass through a record, a map, or an array',
    ],
    ['self reference', { format: 1, module: 'mod', methods: {}, events: {}, $defs: { A: { $ref: '#/$defs/A' } } }, 'does not pass through a record, a map, or an array'],
    [
      'required name inherited from Object.prototype',
      {
        format: 1,
        module: 'mod',
        methods: {},
        events: {},
        $defs: { R: { type: 'object', properties: {}, required: ['toString'] } },
      },
      'is not a key of properties',
    ],
  ];

  for (const [name, input, fragment] of rejections) {
    test(`rejects ${name}`, () => {
      const text = typeof input === 'string' ? input : JSON.stringify(input);
      assert.throws(
        () => parseDefinitionFile('test.json', text),
        (error: unknown) => error instanceof Error && error.message.includes(fragment),
        `expected the error to contain ${JSON.stringify(fragment)}`,
      );
    });
  }

  test('errors name the file and the member path', () => {
    assert.throws(
      () => parseDefinitionFile('demo.json', JSON.stringify({ format: 1, module: 'demo', methods: { go: {} }, events: {} })),
      (error: unknown) => error instanceof Error && error.message === 'demo.json: methods.go.result: result is required: every method declares its result type',
    );
  });

  test('accepts a required name declared as an own property, even an Object member name', () => {
    const file = parse({
      format: 1,
      module: 'mod',
      methods: {},
      events: {},
      $defs: { R: { type: 'object', properties: { toString: { type: 'string' } }, required: ['toString'] } },
    });
    const record = file.defs['R'];
    assert.ok(record !== undefined && record.kind === 'record');
    assert.deepEqual(record.required, ['toString']);
  });
});

describe('emitModule', () => {
  test('emits the whole module for a method without params and an event without data', () => {
    const expected = [
      '// Generated by slimbridge-generate from test.json; do not edit.',
      '// The types follow the TypeScript column of spec/method-definitions.md section 8.',
      '',
      "import type { Bridge, CallOptions } from 'slimbridge';",
      '',
      '/** The typed surface of the `mod` module: typed `bridge.call` methods and typed `bridge.on` listeners. */',
      'export interface Mod {',
      '  greet(options?: CallOptions): Promise<string>;',
      '  onPing(listener: () => void): () => void;',
      '}',
      '',
      '/** Wraps `bridge` with typed access to the `mod` module. */',
      'export function createMod(bridge: Bridge): Mod {',
      '  return {',
      '    greet: (options) => bridge.call<string>("mod.greet", undefined, options),',
      '    onPing: (listener) => bridge.on("mod.ping", listener),',
      '  };',
      '}',
      '',
    ].join('\n');
    assert.equal(
      emitOf({
        format: 1,
        module: 'mod',
        methods: { greet: { result: { type: 'string' } } },
        events: { ping: {} },
      }),
      expected,
    );
  });

  test('emits the whole module for defs, error codes, and inline event data', () => {
    const expected = [
      '// Generated by slimbridge-generate from test.json; do not edit.',
      '// The types follow the TypeScript column of spec/method-definitions.md section 8.',
      '',
      "import type { Bridge, CallOptions, EventListener } from 'slimbridge';",
      '',
      'export interface AddParams {',
      '  a: number;',
      '  b: number;',
      '}',
      '',
      '/** The typed surface of the `demo` module: typed `bridge.call` methods and typed `bridge.on` listeners. */',
      'export interface Demo {',
      '  /**',
      '   * Adds two integers',
      '   *',
      '   * Application error codes: 1.',
      '   */',
      '  add(params: AddParams, options?: CallOptions): Promise<number>;',
      '  onTick(listener: (data: { count: number }) => void): () => void;',
      '}',
      '',
      '/** Wraps `bridge` with typed access to the `demo` module. */',
      'export function createDemo(bridge: Bridge): Demo {',
      '  return {',
      '    add: (params, options) => bridge.call<number>("demo.add", params, options),',
      '    onTick: (listener) => bridge.on("demo.tick", listener as EventListener),',
      '  };',
      '}',
      '',
    ].join('\n');
    assert.equal(
      emitOf({
        format: 1,
        module: 'demo',
        methods: {
          add: { description: 'Adds two integers', params: { $ref: '#/$defs/AddParams' }, result: { type: 'integer' }, errors: [1] },
        },
        events: {
          tick: {
            data: { type: 'object', properties: { count: { type: 'integer' } }, required: ['count'] },
          },
        },
        $defs: {
          AddParams: { type: 'object', properties: { a: { type: 'integer' }, b: { type: 'integer' } }, required: ['a', 'b'] },
        },
      }),
      expected,
    );
  });

  test('maps every scalar and both enum kinds', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {
        nothing: { result: { type: 'null' } },
        flag: { result: { type: 'boolean' } },
        count: { result: { type: 'integer' } },
        ratio: { result: { type: 'number' } },
        text: { result: { type: 'string' } },
        level: { result: { $ref: '#/$defs/Level' } },
        quality: { result: { $ref: '#/$defs/Quality' } },
      },
      events: {},
      $defs: {
        Level: { type: 'string', enum: ['warn', 'debug'] },
        Quality: { type: 'integer', enum: [2, 0, 1] },
      },
    });
    assert.match(text, /nothing\(options\?: CallOptions\): Promise<null>;/);
    assert.match(text, /flag\(options\?: CallOptions\): Promise<boolean>;/);
    assert.match(text, /count\(options\?: CallOptions\): Promise<number>;/);
    assert.match(text, /ratio\(options\?: CallOptions\): Promise<number>;/);
    assert.match(text, /text\(options\?: CallOptions\): Promise<string>;/);
    assert.match(text, /export type Level = "debug" \| "warn";/);
    assert.match(text, /export type Quality = 0 \| 1 \| 2;/);
    assert.match(text, /level\(options\?: CallOptions\): Promise<Level>;/);
  });

  test('keeps optional, nullable, and both apart in record members', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {},
      events: {},
      $defs: {
        Entry: {
          type: 'object',
          properties: {
            name: { type: 'string' },
            note: { type: 'string' },
            value: { anyOf: [{ type: 'integer' }, { type: 'null' }] },
            tag: { anyOf: [{ type: 'string' }, { type: 'null' }] },
          },
          required: ['name', 'value'],
        },
      },
    });
    assert.match(text, /export interface Entry \{/);
    assert.match(text, /  name: string;/);
    assert.match(text, /  note\?: string;/);
    assert.match(text, /  tag\?: string \| null;/);
    assert.match(text, /  value: number \| null;/);
  });

  test('maps a record cycle through interfaces and a recursive map through an index signature', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {},
      events: {},
      $defs: {
        Reading: {
          type: 'object',
          properties: {
            value: { type: 'number' },
            previous: { anyOf: [{ $ref: '#/$defs/Reading' }, { type: 'null' }] },
          },
          required: ['value'],
        },
        Message: {
          type: 'object',
          properties: { text: { type: 'string' }, reply: { $ref: '#/$defs/Reply' } },
          required: ['text'],
        },
        Reply: {
          type: 'object',
          properties: { body: { type: 'string' }, original: { $ref: '#/$defs/Message' } },
          required: ['body'],
        },
        Registry: { type: 'object', additionalProperties: { $ref: '#/$defs/Registry' } },
      },
    });
    assert.match(text, /export interface Reading \{\n  previous\?: Reading \| null;\n  value: number;\n\}/);
    assert.match(text, /export interface Message \{\n  reply\?: Reply;\n  text: string;\n\}/);
    assert.match(text, /export interface Reply \{\n  body: string;\n  original\?: Message;\n\}/);
    assert.match(text, /export interface Registry \{\n  \[key: string\]: Registry;\n\}/);
  });

  test('breaks a cycle of maps with index-signature interfaces and keeps acyclic maps aliases', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {},
      events: {},
      $defs: {
        Scores: { type: 'object', additionalProperties: { type: 'number' } },
        Chain: { type: 'object', additionalProperties: { $ref: '#/$defs/Scores' } },
        LoopA: { type: 'object', additionalProperties: { $ref: '#/$defs/LoopB' } },
        LoopB: { type: 'object', additionalProperties: { $ref: '#/$defs/LoopA' } },
        MaybeReg: {
          type: 'object',
          additionalProperties: { anyOf: [{ $ref: '#/$defs/Registry' }, { type: 'null' }] },
        },
        Registry: { type: 'object', additionalProperties: { $ref: '#/$defs/Registry' } },
      },
    });
    assert.match(text, /export type Scores = Record<string, number>;/);
    assert.match(text, /export type Chain = Record<string, Scores>;/);
    assert.match(text, /export type MaybeReg = Record<string, Registry \| null>;/);
    assert.match(text, /export interface LoopA \{\n  \[key: string\]: LoopB;\n\}/);
    assert.match(text, /export interface LoopB \{\n  \[key: string\]: LoopA;\n\}/);
    assert.match(text, /export interface Registry \{\n  \[key: string\]: Registry;\n\}/);
  });

  test('maps arrays, parenthesizing union elements', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {
        names: { result: { type: 'array', items: { type: 'string' } } },
        levels: { result: { type: 'array', items: { $ref: '#/$defs/Level' } } },
        maybe: { result: { type: 'array', items: { anyOf: [{ type: 'string' }, { type: 'null' }] } } },
        enums: { result: { type: 'array', items: { $ref: '#/$defs/Level' } } },
      },
      events: {},
      $defs: { Level: { type: 'string', enum: ['a', 'b'] } },
    });
    assert.match(text, /names\(options\?: CallOptions\): Promise<string\[\]>;/);
    assert.match(text, /levels\(options\?: CallOptions\): Promise<Level\[\]>;/);
    assert.match(text, /maybe\(options\?: CallOptions\): Promise<\(string \| null\)\[\]>;/);
  });

  test('tells a no-payload event, a null-payload event, and a payload event apart', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {},
      events: {
        tick: { data: { type: 'object', properties: { count: { type: 'integer' } }, required: ['count'] } },
        ping: {},
        failed: { data: { type: 'null' } },
      },
    });
    assert.match(text, /onTick\(listener: \(data: \{ count: number \}\) => void\): \(\) => void;/);
    assert.match(text, /onPing\(listener: \(\) => void\): \(\) => void;/);
    assert.match(text, /onFailed\(listener: \(data: null\) => void\): \(\) => void;/);
    assert.match(text, /onTick: \(listener\) => bridge\.on\("mod\.tick", listener as EventListener\),/);
    assert.match(text, /onPing: \(listener\) => bridge\.on\("mod\.ping", listener\),/);
    assert.match(text, /onFailed: \(listener\) => bridge\.on\("mod\.failed", listener as EventListener\),/);
  });

  test('quotes a member name that is a TypeScript keyword', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: { class: { params: { type: 'object', properties: { a: { type: 'integer' } }, required: ['a'] }, result: { type: 'null' } } },
      events: {},
    });
    assert.match(text, /  'class'\(params: \{ a: number \}, options\?: CallOptions\): Promise<null>;/);
    assert.match(text, /    'class': \(params, options\) => bridge\.call<null>\("mod\.class", params, options\),/);
  });

  test('emits an empty interface and an empty factory for a module without methods or events', () => {
    const text = emitOf({ format: 1, module: 'mod', methods: {}, events: {} });
    assert.match(text, /import type \{ Bridge \} from 'slimbridge';/);
    assert.match(text, /export interface Mod \{\n\}/);
    assert.match(text, /  return \{\};/);
  });

  test('imports only the library types the module uses', () => {
    const withEverything = emitOf({
      format: 1,
      module: 'mod',
      methods: { go: { params: { type: 'object', properties: { a: { type: 'integer' } }, required: ['a'] }, result: { type: 'null' } } },
      events: { ping: { data: { type: 'string' } } },
    });
    assert.match(withEverything, /import type \{ Bridge, CallOptions, EventListener \} from 'slimbridge';/);

    const methodsOnly = emitOf({
      format: 1,
      module: 'mod',
      methods: { go: { result: { type: 'null' } } },
      events: { ping: {} },
    });
    assert.match(methodsOnly, /import type \{ Bridge, CallOptions \} from 'slimbridge';/);

    const noMethods = emitOf({ format: 1, module: 'mod', methods: {}, events: { ping: {} } });
    assert.match(noMethods, /import type \{ Bridge \} from 'slimbridge';/);
  });

  test('uses the given import source', () => {
    const text = emitOf({ format: 1, module: 'mod', methods: {}, events: {} }, { importSource: '../types.js' });
    assert.match(text, /import type \{ Bridge \} from '\.\.\/types\.js';/);
    assert.throws(
      () => emitOf({ format: 1, module: 'mod', methods: {}, events: {} }, { importSource: "a'b" }),
      /must not contain quotes or line breaks/,
    );
  });

  test('rejects a $defs name that collides with the facade interface', () => {
    assert.throws(
      () => emitOf({ format: 1, module: 'demo', methods: {}, events: {}, $defs: { Demo: { type: 'string' } } }),
      /collides with the facade interface/,
    );
  });

  test('rejects a $defs name reserved for the imported or built-in types', () => {
    for (const name of ['Bridge', 'CallOptions', 'EventListener', 'Promise', 'Record']) {
      assert.throws(
        () =>
          emitOf({
            format: 1,
            module: 'mod',
            methods: { go: { result: { type: 'string' } } },
            events: { ping: { data: { type: 'string' } } },
            $defs: { [name]: { type: 'string' } },
          }),
        new RegExp(`\\$defs\\.${name}: the name "${name}" is reserved`),
      );
    }
  });

  test('rejects a module whose facade name is reserved for the imported or built-in types', () => {
    assert.throws(
      () => emitOf({ format: 1, module: 'bridge', methods: {}, events: {} }),
      /the facade interface of module "bridge" is named "Bridge".*rename the module/,
    );
    assert.throws(
      () => emitOf({ format: 1, module: 'record', methods: {}, events: {} }),
      /the facade interface of module "record" is named "Record"/,
    );
  });

  test('breaks a cycle through a nullable map with an inline index signature', () => {
    // Record<string, Tree> | null would fail as TS2456; the inline index
    // signature defers the same way the interface form does.
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {},
      events: {},
      $defs: {
        Tree: { anyOf: [{ type: 'object', additionalProperties: { $ref: '#/$defs/Tree' } }, { type: 'null' }] },
      },
    });
    assert.match(text, /export type Tree = \{ \[key: string\]: Tree \} \| null;/);
  });

  test('breaks a mutual map cycle through a nullable with an interface and an inline index signature', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {},
      events: {},
      $defs: {
        Node: { type: 'object', additionalProperties: { $ref: '#/$defs/Wrap' } },
        Wrap: { anyOf: [{ type: 'object', additionalProperties: { $ref: '#/$defs/Node' } }, { type: 'null' }] },
      },
    });
    assert.match(text, /export interface Node \{\n  \[key: string\]: Wrap;\n\}/);
    assert.match(text, /export type Wrap = \{ \[key: string\]: Node \} \| null;/);
  });

  test('rejects a method name that collides with a generated listener name', () => {
    // The method onTick and the event tick would both emit the facade member
    // onTick: the facade cannot hold both, so the file is rejected.
    assert.throws(
      () => emitOf({ format: 1, module: 'demo', methods: { onTick: { result: { type: 'string' } } }, events: { tick: {} } }),
      /methods\.onTick collides with the listener generated for events\.tick/,
    );
    // A method that merely starts with "on" does not collide.
    const text = emitOf({ format: 1, module: 'demo', methods: { once: { result: { type: 'string' } } }, events: { tick: {} } });
    assert.match(text, /  once\(options\?: CallOptions\): Promise<string>;/);
    assert.match(text, /  onTick\(listener: \(\) => void\): \(\) => void;/);
  });

  test('re-checks every emitted name at the emit boundary', () => {
    // Defense in depth: a DefinitionFile built without the parser must not
    // reach the generated code with a name outside the emittable shape.
    const result: TypeExpression = { kind: 'string' };
    const emit = (file: DefinitionFile) => emitModule(file, { fileName: 'test.json', importSource: 'slimbridge' });
    assert.throws(
      () =>
        emit({
          module: 'demo',
          methods: { 'go now': { params: undefined, result, errors: undefined, description: undefined } },
          events: {},
          defs: {},
        }),
      /methods\.go now: the name "go now" is not emittable into generated code/,
    );
    assert.throws(
      () => emit({ module: 'demo', methods: {}, events: { 'tick()': { data: undefined, description: undefined } }, defs: {} }),
      /events\.tick\(\): the name "tick\(\)" is not emittable/,
    );
    assert.throws(
      () => emit({ module: 'demo', methods: {}, events: {}, defs: { 'Bad Name': result } }),
      /\$defs\.Bad Name: the name "Bad Name" is not emittable/,
    );
    assert.throws(
      () =>
        emit({
          module: 'demo',
          methods: {},
          events: {},
          defs: { R: { kind: 'record', properties: { 'a b': result }, required: [] } },
        }),
      /properties\.a b: the name "a b" is not emittable/,
    );
  });

  test('renders descriptions and error codes as JSDoc', () => {
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: {
        described: { description: 'Has a description', result: { type: 'null' } },
        coded: { description: 'Two lines', errors: [3, 5], result: { type: 'null' } },
        bare: { result: { type: 'null' } },
        tricky: { description: 'closes */ comments', result: { type: 'null' } },
      },
      events: {},
    });
    assert.match(text, /  \/\*\* Has a description \*\/\n  described\(options\?: CallOptions\): Promise<null>;/);
    assert.match(text, /  \/\*\*\n   \* Two lines\n   \*\n   \* Application error codes: 3, 5\.\n   \*\/\n  coded\(/);
    // "bare" sorts first and carries no JSDoc: the interface opens straight into its signature.
    assert.match(text, /export interface Mod \{\n  bare\(options\?: CallOptions\): Promise<null>;/);
    assert.match(text, /closes \*\\\/ comments/);
  });

  test('sorts the application error codes in the JSDoc', () => {
    // The codes are a set: [5, 2] and [2, 5] declare the same contract, and
    // the JSDoc must not depend on the order they were written in.
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: { coded: { description: 'Unsorted codes', errors: [5, 2], result: { type: 'null' } } },
      events: {},
    });
    assert.match(text, /Application error codes: 2, 5\./);
  });

  test('emits the empty JSON object type for empty records', () => {
    // An empty record is the empty JSON object: {} as a TypeScript type would
    // accept any non-nullish value, so params, results, event data, and the
    // named $defs entry all carry the never index signature instead.
    const text = emitOf({
      format: 1,
      module: 'mod',
      methods: { go: { params: { type: 'object', properties: {} }, result: { $ref: '#/$defs/Empty' } } },
      events: { ping: { data: { type: 'object', properties: {} } } },
      $defs: { Empty: { type: 'object', properties: {} } },
    });
    assert.match(text, /go\(params: \{ \[key: string\]: never \}, options\?: CallOptions\): Promise<Empty>;/);
    assert.match(text, /onPing\(listener: \(data: \{ \[key: string\]: never \}\) => void\): \(\) => void;/);
    assert.match(text, /export interface Empty \{\n  \[key: string\]: never;\n\}/);
  });

  test('the empty-record type accepts the empty JSON object and rejects everything else', () => {
    // Type-level assertions, checked by npm run typecheck: each expect-error
    // directive below fails the check when the type stops rejecting.
    type EmptyRecord = { [key: string]: never };
    const accepted: EmptyRecord = {};
    // @ts-expect-error a primitive is not the empty JSON object
    const rejectedPrimitive: EmptyRecord = 42;
    // @ts-expect-error an array is not the empty JSON object
    const rejectedArray: EmptyRecord = [];
    // @ts-expect-error a populated object is not the empty record
    const rejectedPopulated: EmptyRecord = { a: 1 };
    assert.ok(accepted !== undefined && accepted !== null);
    void rejectedPrimitive;
    void rejectedArray;
    void rejectedPopulated;
  });
});

describe('determinism', () => {
  test('does not depend on the order members are written in', () => {
    const first = {
      format: 1,
      module: 'mod',
      methods: {
        alpha: { errors: [3, 1], result: { type: 'string' } },
        beta: { result: { type: 'integer' } },
      },
      events: {
        zed: {},
        alpha: { data: { type: 'string' } },
      },
      $defs: {
        Z: { type: 'string', enum: ['b', 'a'] },
        A: { type: 'object', properties: { y: { type: 'string' }, x: { type: 'integer' } }, required: ['x'] },
      },
    };
    const second = {
      format: 1,
      module: 'mod',
      $defs: {
        A: { type: 'object', properties: { x: { type: 'integer' }, y: { type: 'string' } }, required: ['x'] },
        Z: { type: 'string', enum: ['a', 'b'] },
      },
      events: {
        alpha: { data: { type: 'string' } },
        zed: {},
      },
      methods: {
        beta: { result: { type: 'integer' } },
        alpha: { errors: [1, 3], result: { type: 'string' } },
      },
    };
    assert.equal(emitOf(first), emitOf(second));
  });

  test('the checked-in generated files match their definitions', async () => {
    for (const area of ['apple', 'android']) {
      const defsDir = new URL(`./method-definitions/${area}/`, FIXTURES);
      const genDir = new URL(`./generated/${area}/`, FIXTURES);
      for (const name of (await readdir(defsDir)).filter((entry) => entry.endsWith('.json')).sort()) {
        const file = parseDefinitionFile(name, await readFile(new URL(name, defsDir), 'utf8'));
        const checkedIn = await readFile(new URL(`${file.module}.ts`, genDir), 'utf8');
        assert.equal(
          emitModule(file, { fileName: name, importSource: '../../../../src/index.ts' }),
          checkedIn,
          `${area}/${name}: run npm run generate in js/ and commit the result`,
        );
      }
    }
  });
});

describe('the spec examples', () => {
  test('every valid example parses and emits', async () => {
    const validDir = new URL('valid/', SPEC_EXAMPLES);
    const names = (await readdir(validDir)).filter((entry) => entry.endsWith('.json')).sort();
    assert.ok(names.length >= 5, 'the valid examples exist');
    for (const name of names) {
      const file = parseDefinitionFile(name, await readFile(new URL(name, validDir), 'utf8'));
      assert.doesNotThrow(() => emitModule(file, { fileName: name, importSource: 'slimbridge' }), name);
    }
  });

  test('every invalid example is rejected', async () => {
    const invalidDir = new URL('invalid/', SPEC_EXAMPLES);
    const names = (await readdir(invalidDir)).filter((entry) => entry.endsWith('.json')).sort();
    assert.ok(names.length >= 5, 'the invalid examples exist');
    for (const name of names) {
      const text = await readFile(new URL(name, invalidDir), 'utf8');
      assert.throws(
        () => parseDefinitionFile(name, text),
        (error: unknown) => error instanceof Error && error.message.length > 0,
        `${name} must not parse`,
      );
    }
  });
});

describe('runGenerate', () => {
  test('writes one wrapper per module and ignores non-JSON files', async () => {
    const { defs, out, cleanup } = await tempDirs();
    try {
      await writeFile(new URL('alpha.json', defs), JSON.stringify(ALPHA));
      await writeFile(new URL('beta.json', defs), JSON.stringify(BETA));
      await writeFile(new URL('notes.txt', defs), 'not a definition');
      assert.equal(await quiet(() => runGenerate({ definitionsDir: defs, outDir: out, check: false, importSource: 'slimbridge' })), 0);
      assert.deepEqual((await readdir(out)).sort(), ['alpha.ts', 'beta.ts']);
      assert.match(await readFile(new URL('alpha.ts', out), 'utf8'), /createAlpha/);
      assert.match(await readFile(new URL('beta.ts', out), 'utf8'), /onPing/);
    } finally {
      await cleanup();
    }
  });

  test('checks for stale, up-to-date, and orphaned files', async () => {
    const { defs, out, cleanup } = await tempDirs();
    try {
      await writeFile(new URL('alpha.json', defs), JSON.stringify(ALPHA));
      const options = { definitionsDir: defs, outDir: out, importSource: 'slimbridge' } as const;
      assert.equal(await quiet(() => runGenerate({ ...options, check: false })), 0);
      assert.equal(await quiet(() => runGenerate({ ...options, check: true })), 0, 'up to date');
      await writeFile(new URL('alpha.json', defs), JSON.stringify({ ...ALPHA, methods: { go: { result: { type: 'number' } } } }));
      assert.equal(await quiet(() => runGenerate({ ...options, check: true })), 1, 'stale after the definition changed');
      assert.equal(await quiet(() => runGenerate({ ...options, check: false })), 0);
      assert.equal(await quiet(() => runGenerate({ ...options, check: true })), 0, 'up to date again');
      await writeFile(new URL('gamma.ts', out), '// orphaned');
      assert.equal(await quiet(() => runGenerate({ ...options, check: true })), 1, 'an orphaned file is stale');
      await rm(new URL('gamma.ts', out));
      assert.equal(await quiet(() => runGenerate({ ...options, check: true })), 0);
    } finally {
      await cleanup();
    }
  });

  test('fails on a duplicate module, an invalid file, or a missing directory, writing nothing', async () => {
    const { defs, out, cleanup } = await tempDirs();
    try {
      const options = { definitionsDir: defs, outDir: out, importSource: 'slimbridge' } as const;
      await writeFile(new URL('alpha.json', defs), JSON.stringify(ALPHA));
      await writeFile(new URL('alpha-copy.json', defs), JSON.stringify(ALPHA));
      assert.equal(await quiet(() => runGenerate({ ...options, check: false })), 1);
      await assert.rejects(readdir(out), { code: 'ENOENT' }, 'nothing written');

      await rm(new URL('alpha-copy.json', defs));
      await writeFile(new URL('bad.json', defs), JSON.stringify({ format: 2, module: 'bad', methods: {}, events: {} }));
      assert.equal(await quiet(() => runGenerate({ ...options, check: false })), 1);
      await assert.rejects(readdir(out), { code: 'ENOENT' }, 'nothing written');
      await rm(new URL('bad.json', defs));

      assert.equal(
        await quiet(() => runGenerate({ definitionsDir: new URL('missing/', defs), outDir: out, check: false, importSource: 'slimbridge' })),
        1,
        'missing definitions directory',
      );
    } finally {
      await cleanup();
    }
  });

  test('rejects two modules whose output filenames fold together, reporting both', async () => {
    // fooBar and foobar write the same {module}.ts on a case-insensitive
    // filesystem: one wrapper would silently replace the other.
    const { defs, out, cleanup } = await tempDirs();
    try {
      await writeFile(new URL('a.json', defs), JSON.stringify({ format: 1, module: 'fooBar', methods: {}, events: {} }));
      await writeFile(new URL('b.json', defs), JSON.stringify({ format: 1, module: 'foobar', methods: {}, events: {} }));
      const options = { definitionsDir: defs, outDir: out, importSource: 'slimbridge' } as const;
      const lines: string[] = [];
      const log = console.log;
      const error = console.error;
      console.log = (line: unknown) => {
        lines.push(String(line));
      };
      console.error = (line: unknown) => {
        lines.push(String(line));
      };
      let code = -1;
      try {
        code = await runGenerate({ ...options, check: false });
      } finally {
        console.log = log;
        console.error = error;
      }
      assert.equal(code, 1);
      const reported = lines.join('\n');
      assert.ok(reported.includes('fooBar') && reported.includes('foobar'), reported);
      assert.equal(await quiet(() => runGenerate({ ...options, check: true })), 1, 'the check rejects it too');
    } finally {
      await cleanup();
    }
  });

  test('fails the check when the output path is a file, not a directory', async () => {
    // With zero definitions the directory scan is the only orphan detection;
    // a swallowed error there would pass the check against a file.
    const { defs, out, cleanup } = await tempDirs();
    try {
      const outFile = new URL('../out-file', out);
      await writeFile(outFile, 'the output path is a file, not a directory');
      const options = { definitionsDir: defs, outDir: outFile, importSource: 'slimbridge' } as const;
      assert.equal(await quiet(() => runGenerate({ ...options, check: true })), 1);
    } finally {
      await cleanup();
    }
  });
});

describe('main', () => {
  test('requires --definitions and --out and rejects unknown arguments', async () => {
    assert.equal(await quiet(() => main([])), 1);
    assert.equal(await quiet(() => main(['--definitions'])), 1);
    assert.equal(await quiet(() => main(['--out', 'x'])), 1);
    assert.equal(await quiet(() => main(['--bogus'])), 1);
  });

  test('generates and checks from the command line', async () => {
    const { defs, out, cleanup } = await tempDirs();
    try {
      await writeFile(new URL('alpha.json', defs), JSON.stringify(ALPHA));
      const defsPath = fileURLToPath(defs);
      const outPath = fileURLToPath(out);
      assert.equal(await quiet(() => main(['--definitions', defsPath, '--out', outPath])), 0);
      assert.equal(await quiet(() => main(['--definitions', defsPath, '--out', outPath, '--check'])), 0);
      assert.match(await readFile(new URL('alpha.ts', out), 'utf8'), /createAlpha/);
    } finally {
      await cleanup();
    }
  });
});

describe('bin', () => {
  test('runs the CLI and passes its exit code on', async () => {
    const bin = fileURLToPath(new URL('../src/generate/bin.ts', import.meta.url));
    const run = (...args: string[]) => spawnSync(process.execPath, [bin, ...args], { encoding: 'utf8' });
    const { defs, out, cleanup } = await tempDirs();
    try {
      await writeFile(new URL('alpha.json', defs), JSON.stringify(ALPHA));
      assert.equal(run('--definitions', fileURLToPath(defs), '--out', fileURLToPath(out)).status, 0);
      assert.match(await readFile(new URL('alpha.ts', out), 'utf8'), /createAlpha/);
      const invalid = run('--bogus');
      assert.equal(invalid.status, 1);
      assert.match(invalid.stderr, /Usage: slimbridge-generate/);
    } finally {
      await cleanup();
    }
  });
});
