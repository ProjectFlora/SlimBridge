/**
 * Checks what `npm pack` would put in the package, without writing a tarball,
 * and fails if a required file is missing. The js CI job and the release
 * workflow run it after the build.
 *
 *   node scripts/check-pack.ts   (npm run check:pack)
 */

import { execFileSync } from 'node:child_process';

/** Files every published tarball must contain. */
const REQUIRED_FILES: readonly string[] = [
  'LICENSE',
  'package.json',
  'README.md',
  'dist/index.js',
  'dist/generate/bin.js',
  'dist/generate/cli.js',
];

interface PackResult {
  readonly files: readonly { readonly path: string }[];
}

function packFiles(): string[] {
  const args = ['pack', '--dry-run', '--json'];
  // Under `npm run`, npm_execpath is npm's own CLI script, so the same npm
  // packs. Otherwise run `npm` through the shell, which finds npm.cmd on
  // Windows.
  const npm = process.env['npm_execpath'];
  const output = npm
    ? execFileSync(process.execPath, [npm, ...args], { encoding: 'utf8' })
    : execFileSync(`npm ${args.join(' ')}`, { encoding: 'utf8', shell: true } as const);
  const results = JSON.parse(output) as PackResult[];
  return results.flatMap((result) => result.files.map((file) => file.path));
}

const files = packFiles();
const missing = REQUIRED_FILES.filter((path) => !files.includes(path));

if (missing.length > 0) {
  console.error('The npm package would be missing required files:');
  for (const path of missing) console.error(`  ${path}`);
  console.error(`Packed files: ${files.join(', ')}`);
  process.exitCode = 1;
} else {
  console.log(`OK: the npm package contains ${REQUIRED_FILES.join(', ')} (${files.length} files)`);
}
