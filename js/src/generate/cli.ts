/**
 * Generates typed TypeScript wrappers from method definition files
 * (spec/method-definitions.md): reads every {module}.json in a definitions
 * directory and writes one {module}.ts wrapper per module into the output
 * directory. With --check, writes nothing and fails if any checked-in file is
 * stale or any file in the output directory is orphaned.
 *
 *   slimbridge-generate --definitions <dir> --out <dir> [--import-source <spec>]
 *   slimbridge-generate --definitions <dir> --out <dir> --check
 *
 * bin.ts runs it as the published command; npm run generate and npm run
 * check:generate run it on this repository's fixtures. --import-source defaults
 * to "slimbridge", the published package name. These two files are the only ones
 * in src/ that use Node APIs, so they build separately (tsconfig.cli.json).
 */

import { mkdir, readdir, readFile, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

import { parseDefinitionFile } from './definitions.ts';
import { emitModule } from './emit.ts';

export interface GenerateOptions {
  /** The directory with the {module}.json definition files. */
  readonly definitionsDir: URL;
  /** The directory the {module}.ts wrappers are written to (or checked against). */
  readonly outDir: URL;
  /** Check the checked-in files instead of writing: fail when one is stale or orphaned. */
  readonly check: boolean;
  /** The module specifier the generated files import the library types from. */
  readonly importSource: string;
}

const USAGE = `Usage: slimbridge-generate --definitions <dir> --out <dir> [--check] [--import-source <spec>]`;

function message(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/** A directory as a URL that ends with a slash: `new URL(name, dir)` must not replace the directory's own name. */
function dirUrl(dir: URL): URL {
  return new URL(dir.href.endsWith('/') ? dir.href : `${dir.href}/`);
}

/** Generates (or checks) the wrappers for one definitions directory. Returns the process exit code. */
export async function runGenerate(options: GenerateOptions): Promise<number> {
  const definitionsDir = dirUrl(options.definitionsDir);
  const outDir = dirUrl(options.outDir);
  let entries;
  try {
    entries = await readdir(definitionsDir, { withFileTypes: true });
  } catch (error) {
    console.error(`Cannot read the definitions directory ${fileURLToPath(definitionsDir)}: ${message(error)}`);
    return 1;
  }
  const names = entries
    .filter((entry) => entry.isFile() && entry.name.endsWith('.json'))
    .map((entry) => entry.name)
    .sort();

  const generated = new Map<string, string>();
  const modules = new Map<string, string>();
  for (const name of names) {
    let text: string;
    try {
      text = await readFile(new URL(name, definitionsDir), 'utf8');
    } catch (error) {
      console.error(`Cannot read ${name}: ${message(error)}`);
      return 1;
    }
    let file;
    try {
      file = parseDefinitionFile(name, text);
    } catch (error) {
      console.error(message(error));
      return 1;
    }
    const other = modules.get(file.module);
    if (other !== undefined) {
      console.error(`Two files define the module "${file.module}": ${other} and ${name} (one file per module, spec §10)`);
      return 1;
    }
    modules.set(file.module, name);
    try {
      generated.set(`${file.module}.ts`, emitModule(file, { importSource: options.importSource, fileName: name }));
    } catch (error) {
      console.error(message(error));
      return 1;
    }
  }

  // The output name is {module}.ts: two modules whose names fold to the same
  // letters would write one file twice on a case-insensitive filesystem, and
  // the next --check would fail on the survivor. Report the collision instead.
  const foldedNames = new Map<string, string>();
  for (const name of modules.keys()) {
    const folded = name.toLowerCase();
    const other = foldedNames.get(folded);
    if (other !== undefined) {
      console.error(
        `Two modules produce the same output file on case-insensitive filesystems: "${other}" (${other}.ts) and "${name}" (${name}.ts); rename one module`,
      );
      return 1;
    }
    foldedNames.set(folded, name);
  }

  const expected = [...generated.keys()].sort();
  if (options.check) {
    const stale: string[] = [];
    for (const name of expected) {
      const text = generated.get(name) as string;
      const current = await readFile(new URL(name, outDir), 'utf8').catch(() => undefined);
      if (current !== text) stale.push(name);
    }
    // A file in the output directory that no definition file produces is stale too.
    // The scan stats the bare output path first: dirUrl's trailing separator
    // makes Windows Node report ENOENT for a path that is an existing file,
    // which would pass the check as "no directory yet". A file at the path,
    // or any failure but ENOENT, hides orphaned wrappers and fails the check.
    let existing: string[] = [];
    const bareOut = new URL(outDir.href.replace(/\/+$/, ''));
    try {
      const outputStats = await stat(bareOut);
      if (!outputStats.isDirectory()) {
        console.error(`The output path ${fileURLToPath(bareOut)} is a file, not a directory`);
        return 1;
      }
      existing = (await readdir(outDir)).filter((name) => name.endsWith('.ts')).sort();
    } catch (error) {
      // ENOENT: no output directory yet, nothing can be orphaned.
      if ((error as { code?: unknown }).code !== 'ENOENT') {
        console.error(`Cannot read the output directory ${fileURLToPath(bareOut)}: ${message(error)}`);
        return 1;
      }
    }
    for (const name of existing) {
      if (!generated.has(name)) stale.push(name);
    }
    if (stale.length > 0) {
      console.error('Stale generated types (run the same command without --check and commit the result):');
      for (const name of [...new Set(stale)].sort()) {
        console.error(`  ${path.join(fileURLToPath(outDir), name)}`);
      }
      return 1;
    }
    console.log(`OK: ${expected.length} generated type files are up to date`);
    return 0;
  }

  try {
    await mkdir(outDir, { recursive: true });
  } catch (error) {
    console.error(`Cannot create the output directory ${fileURLToPath(outDir)}: ${message(error)}`);
    return 1;
  }
  for (const name of expected) {
    const text = generated.get(name) as string;
    try {
      await writeFile(new URL(name, outDir), text, 'utf8');
    } catch (error) {
      console.error(`Cannot write ${name}: ${message(error)}`);
      return 1;
    }
    console.log(`Wrote ${path.join(fileURLToPath(outDir), name)}`);
  }
  return 0;
}

export async function main(argv: readonly string[]): Promise<number> {
  let definitions: string | undefined;
  let out: string | undefined;
  let check = false;
  let importSource = 'slimbridge';
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i] as string;
    if (arg === '--check') {
      check = true;
      continue;
    }
    if (arg === '--definitions' || arg === '--out' || arg === '--import-source') {
      const value = argv[i + 1];
      if (value === undefined) {
        console.error(`${arg} needs a value`);
        console.error(USAGE);
        return 1;
      }
      i += 1;
      if (arg === '--definitions') definitions = value;
      else if (arg === '--out') out = value;
      else importSource = value;
      continue;
    }
    console.error(`Unknown argument ${JSON.stringify(arg)}`);
    console.error(USAGE);
    return 1;
  }
  if (definitions === undefined || out === undefined) {
    console.error('--definitions and --out are required');
    console.error(USAGE);
    return 1;
  }
  return runGenerate({
    definitionsDir: pathToFileURL(path.resolve(definitions)),
    outDir: pathToFileURL(path.resolve(out)),
    check,
    importSource,
  });
}
