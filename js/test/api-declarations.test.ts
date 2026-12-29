/** Tests for the declarations in the public API listing (scripts/api-declarations.ts). */
import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { test } from 'node:test';

import { bridgeMembers, declarationLines } from '../scripts/api-declarations.ts';

const TYPES = `
/** Not part of the listing. */
export type JsonObject = Record<string, unknown>;
interface Hidden {
    // Not part of the listing either.
    value: JsonObject;
}
export interface Bridge {
    call(params: Hidden): void;
    call(): void;
    readonly closed: boolean;
}
export declare const LIMIT = 1;
`;

/** Runs `read` on a package whose index.d.ts is `index`, next to a types.d.ts. */
async function withPackage<T>(index: string, read: (index: URL) => Promise<T>): Promise<T> {
  const directory = await mkdtemp(path.join(tmpdir(), 'slimbridge-api-declarations-'));
  try {
    await writeFile(path.join(directory, 'types.d.ts'), TYPES);
    await writeFile(path.join(directory, 'index.d.ts'), index);
    return await read(pathToFileURL(path.join(directory, 'index.d.ts')));
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}

const listingOf = async (index: string): Promise<string> => (await withPackage(index, declarationLines)).join('\n');

const JSON_OBJECT = 'export type JsonObject = Record<string, unknown>;';

test('a renamed type-only export changes the listing', async () => {
  assert.equal(await listingOf("export type { JsonObject } from './types.ts';"), `\n${JSON_OBJECT}`);
  assert.equal(
    await listingOf("export type { JsonObject as JsonObjects } from './types.ts';"),
    `\n// Exported as JsonObjects:\n${JSON_OBJECT}`,
  );
});

test('a type exported under two names is listed under both', async () => {
  assert.equal(
    await listingOf("export type { JsonObject, JsonObject as JsonObjects } from './types.ts';"),
    `\n${JSON_OBJECT}\n\n// Exported as JsonObjects:\n${JSON_OBJECT}`,
  );
});

test('the types an export uses are listed too, without comments', async () => {
  const listing = await listingOf("import { Bridge } from './types.js';\nexport declare function create(): Bridge;");
  assert.match(listing, /^\n\/\/ Uses: Bridge \(not exported\)\nexport declare function create\(\): Bridge;/);
  assert.match(listing, /\/\/ Not exported, but used above:\n\/\/ Uses: Hidden \(not exported\)\ninterface Bridge \{/);
  assert.match(listing, /\/\/ Not exported, but used above:\n\/\/ Uses: JsonObject \(not exported\)\ninterface Hidden \{\n    value: JsonObject;\n\}/);
  assert.doesNotMatch(listing, /Not part of the listing/);
});

test('an import that changes its target changes the listing', async () => {
  const listingFor = (target: string): Promise<string> =>
    listingOf(`import type { ${target} as Argument } from './types.ts';
export type { Bridge, JsonObject } from './types.ts';
export declare function accepts(value: Argument): void;`);
  const accepts = 'export declare function accepts(value: Argument): void;';
  assert.ok((await listingFor('JsonObject')).includes(`\n// Uses: JsonObject as Argument\n${accepts}`));
  assert.ok((await listingFor('Bridge')).includes(`\n// Uses: Bridge as Argument\n${accepts}`));
  assert.ok((await listingFor('Hidden')).includes(`\n// Uses: Hidden as Argument (not exported)\n${accepts}`));
});

test('a used type is named as the package exports it', async () => {
  const listing = await listingOf(`import type { JsonObject } from './types.ts';
export type { JsonObject as JsonObjects } from './types.ts';
export declare function accepts(value: JsonObject): void;`);
  assert.match(listing, /\/\/ Uses: JsonObjects as JsonObject\nexport declare function accepts/);
});

test('a name that no longer refers to an exported type changes the listing', async () => {
  const accepts = 'export declare function accepts(value: JsonObject): void;';
  const reexport = "export type { JsonObject } from './types.ts';\n";
  const imported = await listingOf(`import type { JsonObject } from './types.ts';\n${reexport}${accepts}`);
  assert.ok(imported.includes(`\n// Uses: JsonObject\n${accepts}`));
  // Without the import, the name is a global: a re-export does not bind it in the module.
  const unbound = await listingOf(`${reexport}${accepts}`);
  assert.ok(unbound.includes(`\n\n${accepts}`));
  assert.doesNotMatch(unbound, /Uses:/);
});

test('two types with one name that are not exported fail', async () => {
  await assert.rejects(
    listingOf(`import type { Hidden as Other } from './types.ts';
interface Hidden { }
export declare function accepts(a: Hidden, b: Other): void;`),
    /are not exported and share a name/,
  );
});

test('an export the script cannot read fails', async () => {
  await assert.rejects(listingOf("export * from './types.ts';"), /unsupported statement ExportAllDeclaration/);
  await assert.rejects(listingOf('declare const a = 1;\nexport { a as b };'), /unsupported renamed export b/);
  await assert.rejects(listingOf("import * as types from './types.ts';"), /unsupported ImportNamespaceSpecifier/);
  await assert.rejects(listingOf("export { Missing } from './types.ts';"), /exports Missing, which has no declaration/);
});

test('the members of the Bridge type are found through a re-export', async () => {
  assert.deepEqual(await withPackage("export type { Bridge } from './types.ts';", bridgeMembers), ['call', 'closed']);
  await assert.rejects(withPackage('export declare const a = 1;', bridgeMembers), /exports no Bridge type/);
});
