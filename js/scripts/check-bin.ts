/**
 * Checks the `slimbridge-generate` command the way an app gets it: installs
 * the packed package into an empty project (installed-package.ts), and runs
 * the command through npm. Needs a build first (npm run build).
 *
 *   node scripts/check-bin.ts   (npm run check:bin)
 */

import { appendFile, cp, readdir } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { expectExit, npm, withInstalledPackage } from './installed-package.ts';

const DEFINITIONS = fileURLToPath(new URL('../test/fixtures/method-definitions/apple/', import.meta.url));

try {
  await withInstalledPackage(async (project) => {
    await cp(DEFINITIONS, path.join(project, 'slimbridge'), { recursive: true });

    // --no: fail instead of downloading a package if the command is missing.
    const command = ['exec', '--no', '--', 'slimbridge-generate', '--definitions', 'slimbridge', '--out', 'generated'];
    expectExit('generate', 0, npm(project, command));
    const wrappers = (await readdir(path.join(project, 'generated'))).sort();
    if (wrappers.join() !== 'demo.ts,secret.ts') throw new Error(`Unexpected wrappers: ${wrappers.join(', ')}`);
    expectExit('--check on fresh wrappers', 0, npm(project, [...command, '--check']));
    await appendFile(path.join(project, 'generated', 'demo.ts'), '// edited\n');
    expectExit('--check on a stale wrapper', 1, npm(project, [...command, '--check']));
  });
  console.log('OK: the installed slimbridge-generate command generates and checks wrappers');
} catch (error) {
  console.error(error instanceof Error ? error.message : String(error));
  process.exitCode = 1;
}
