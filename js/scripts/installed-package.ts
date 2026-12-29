/**
 * Installs the package the way an app gets it: packs it, and installs the
 * tarball into an empty project outside the repository. Needs a build first
 * (npm run build). The package has no runtime dependencies, so the install
 * downloads nothing.
 */

import { spawnSync } from 'node:child_process';
import { mkdtemp, readdir, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const PACKAGE_DIR = fileURLToPath(new URL('../', import.meta.url));

export interface RunResult {
  readonly code: number | null;
  readonly output: string;
}

/** Runs npm in a directory and returns its exit code and output. */
export function npm(cwd: string, args: readonly string[]): RunResult {
  // Under `npm run`, npm_execpath is npm's own CLI script, so the same npm
  // runs without a shell (check-pack.ts does the same).
  const cli = process.env['npm_execpath'];
  if (!cli) throw new Error('Run this script with `npm run`');
  const result = spawnSync(process.execPath, [cli, ...args], { cwd, encoding: 'utf8', timeout: 60_000 });
  if (result.error) throw result.error;
  return { code: result.status, output: `${result.stdout}${result.stderr}` };
}

export function expectExit(step: string, expected: number, result: RunResult): void {
  if (result.code !== expected) {
    throw new Error(`${step}: expected exit code ${expected}, got ${result.code}\n${result.output}`);
  }
}

/** Runs `use` with the directory of a project that has the package installed, then removes the project. */
export async function withInstalledPackage<T>(use: (project: string) => Promise<T>): Promise<T> {
  const project = await mkdtemp(path.join(tmpdir(), 'slimbridge-installed-'));
  try {
    expectExit('npm pack', 0, npm(PACKAGE_DIR, ['pack', '--pack-destination', project]));
    const tarball = (await readdir(project)).find((name) => name.endsWith('.tgz'));
    if (tarball === undefined) throw new Error('npm pack wrote no tarball');
    await writeFile(path.join(project, 'package.json'), JSON.stringify({ name: 'app', private: true, type: 'module' }));
    expectExit('npm install', 0, npm(project, ['install', '--offline', '--no-audit', '--no-fund', `./${tarball}`]));
    return await use(project);
  } finally {
    await rm(project, { recursive: true, force: true });
  }
}
