/** Tests for the declarations in the public API listing (scripts/api-listing.ts). */
import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
import { test } from 'node:test';

import { declarationLines } from '../scripts/api-listing.ts';

/** The listing of a package whose index.d.ts is `index`, next to a types.d.ts. */
async function listingOf(index: string): Promise<string> {
  const directory = await mkdtemp(path.join(tmpdir(), 'slimbridge-api-listing-'));
  try {
    await writeFile(path.join(directory, 'types.d.ts'), 'export type JsonObject = Record<string, unknown>;\n');
    await writeFile(path.join(directory, 'index.d.ts'), index);
    return (await declarationLines(pathToFileURL(path.join(directory, 'index.d.ts')))).join('\n');
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}

test('a renamed type-only export changes the listing', async () => {
  const declaration = 'export type JsonObject = Record<string, unknown>;';
  assert.equal(await listingOf("export type { JsonObject } from './types.ts';"), `\n${declaration}`);
  assert.equal(
    await listingOf("export type { JsonObject as JsonObjects } from './types.ts';"),
    `\n// Exported as JsonObjects:\n${declaration}`,
  );
});

test('a type exported under two names is listed under both', async () => {
  const listing = await listingOf("export type { JsonObject, JsonObject as JsonObjects } from './types.ts';");
  assert.match(listing, /^\nexport type JsonObject = .*\n\n\/\/ Exported as JsonObjects:\nexport type JsonObject = /);
});
