/**
 * Checks the `slimbridge-generate` command the way an app gets it: packs the
 * package, installs the tarball into an empty project outside the repository,
 * and runs the command through npm. Needs a build first (npm run build). The
 * package has no runtime dependencies, so the install downloads nothing.
 *
 *   node scripts/check-bin.ts   (npm run check:bin)
 */

import { spawnSync } from 'node:child_process';
import { appendFile, cp, mkdtemp, readdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const PACKAGE_DIR = fileURLToPath(new URL('../', import.meta.url));
const DEFINITIONS = fileURLToPath(new URL('../test/fixtures/method-definitions/apple/', import.meta.url));

interface RunResult {
  readonly code: number | null;
  readonly output: string;
}

/** Runs npm in a directory and returns its exit code and output. */
function npm(cwd: string, args: readonly string[]): RunResult {
  // Under `npm run`, npm_execpath is npm's own CLI script, so the same npm
  // runs without a shell (check-pack.ts does the same).
  const cli = process.env['npm_execpath'];
  if (!cli) throw new Error('Run this script with `npm run check:bin`');
  const result = spawnSync(process.execPath, [cli, ...args], { cwd, encoding: 'utf8', timeout: 60_000 });
  if (result.error) throw result.error;
  return { code: result.status, output: `${result.stdout}${result.stderr}` };
}

function expectExit(step: string, expected: number, result: RunResult): void {
  if (result.code !== expected) {
    throw new Error(`${step}: expected exit code ${expected}, got ${result.code}\n${result.output}`);
  }
}

const project = await mkdtemp(path.join(tmpdir(), 'slimbridge-bin-'));
try {
  expectExit('npm pack', 0, npm(PACKAGE_DIR, ['pack', '--pack-destination', project]));
  const tarball = (await readdir(project)).find((name) => name.endsWith('.tgz'));
  if (tarball === undefined) throw new Error('npm pack wrote no tarball');

  await writeFile(path.join(project, 'package.json'), JSON.stringify({ name: 'app', private: true, type: 'module' }));
  expectExit('npm install', 0, npm(project, ['install', '--offline', '--no-audit', '--no-fund', `./${tarball}`]));
  await cp(DEFINITIONS, path.join(project, 'slimbridge'), { recursive: true });

  // --no: fail instead of downloading a package if the command is missing.
  const command = ['exec', '--no', '--', 'slimbridge-generate', '--definitions', 'slimbridge', '--out', 'generated'];
  expectExit('generate', 0, npm(project, command));
  const wrappers = (await readdir(path.join(project, 'generated'))).sort();
  if (wrappers.join() !== 'demo.ts,secret.ts') throw new Error(`Unexpected wrappers: ${wrappers.join(', ')}`);
  expectExit('--check on fresh wrappers', 0, npm(project, [...command, '--check']));
  await appendFile(path.join(project, 'generated', 'demo.ts'), '// edited\n');
  expectExit('--check on a stale wrapper', 1, npm(project, [...command, '--check']));

  console.log('OK: the installed slimbridge-generate command generates and checks wrappers');
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
} finally {
  await rm(project, { recursive: true, force: true });
}
