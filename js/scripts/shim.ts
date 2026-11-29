/**
 * Builds the injectable shim into js/dist/slimbridge.js and copies it into each
 * native package. With --check, writes nothing and fails if any copy is stale.
 *
 *   node scripts/shim.ts           (npm run build:shim, also part of npm run build)
 *   node scripts/shim.ts --check   (npm run check:shim)
 */

import { mkdir, writeFile } from 'node:fs/promises';

import { buildShim, findStaleCopies, REPO_ROOT, SHIM_COPIES, SHIM_OUTPUT } from './shim-build.ts';

async function main(): Promise<number> {
  const check = process.argv.slice(2).includes('--check');
  const shim = await buildShim();
  const size = Buffer.byteLength(shim, 'utf8');

  if (check) {
    const stale = await findStaleCopies(shim);
    if (stale.length > 0) {
      console.error(`Stale shim copies (run \`npm run build:shim\` in js/ and commit the result):`);
      for (const path of stale) console.error(`  ${path}`);
      return 1;
    }
    console.log(`OK: ${SHIM_COPIES.length} shim copies are up to date (${size} bytes)`);
    return 0;
  }

  for (const path of [SHIM_OUTPUT, ...SHIM_COPIES]) {
    const url = new URL(path, REPO_ROOT);
    await mkdir(new URL('./', url), { recursive: true });
    await writeFile(url, shim, 'utf8');
    console.log(`Wrote ${path}`);
  }
  console.log(`Shim: ${size} bytes`);
  return 0;
}

try {
  process.exitCode = await main();
} catch (error) {
  console.error(error instanceof Error ? error.message : error);
  process.exitCode = 1;
}
