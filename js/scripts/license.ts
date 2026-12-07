/**
 * Copies the repository's LICENSE into js/, so that the npm package ships the
 * Apache-2.0 text (Section 4(a)). Runs as the `prepack` script, before npm
 * lists the package files; npm always packs a LICENSE in the package root.
 * js/LICENSE is gitignored: the root LICENSE stays the only source.
 *
 *   node scripts/license.ts   (npm's prepack, before npm pack and npm publish)
 *
 * Writes nothing to stdout, which `npm pack --json` uses (see check-pack.ts).
 */

import { copyFile } from 'node:fs/promises';

await copyFile(new URL('../../LICENSE', import.meta.url), new URL('../LICENSE', import.meta.url));
