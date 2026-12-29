/**
 * Writes the public API listing of the package, api/slimbridge.api.txt, or
 * checks that the committed one is current (docs/public-api.md). It lists:
 *
 * - the entry points and the command in package.json
 * - every declaration the package exports, and the types those declarations use
 * - the names the package exports at run time
 * - the `SlimBridge` page global that the shim defines, its members, and those
 *   of its `bridge`, in a page with and without a native channel
 * - the usage text of the slimbridge-generate command
 *
 * It reads the package as an app gets it, following package.json in an
 * installed copy (installed-package.ts), and the shim from the build output.
 * Run `npm run build` first.
 *
 *   npm run build:api   (writes the listing)
 *   npm run check:api   (checks it)
 */

import { spawnSync } from 'node:child_process';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import vm from 'node:vm';

import { bridgeMembers, declarationLines } from './api-declarations.ts';
import { withInstalledPackage } from './installed-package.ts';

const JS_DIR = new URL('../', import.meta.url);
const LISTING = new URL('api/slimbridge.api.txt', JS_DIR);

/** What `import * as api from 'slimbridge'` gives an app that installed the package. */
function runtimeLines(project: string, name: string): string[] {
  const script = `import * as api from ${JSON.stringify(name)};
    console.log(JSON.stringify(Object.keys(api).sort().map((key) => key + ': ' + typeof api[key])));`;
  const { status, stdout, stderr } = spawnSync(process.execPath, ['--input-type=module', '--eval', script], {
    cwd: project,
    encoding: 'utf8',
  });
  if (status !== 0) throw new Error(`The installed package cannot be imported: ${stderr}`);
  return JSON.parse(stdout) as string[];
}

/** A property, with what a page may do to it. */
function propertyLine(name: string, property: PropertyDescriptor): string {
  const flag = (label: string, on: boolean | undefined): string[] => (on ? [label] : []);
  const kind = property.get || property.set ? 'accessor' : typeof property.value;
  const flags = [
    ...flag('get', property.get !== undefined),
    ...flag('set', property.set !== undefined),
    ...flag('writable', property.writable),
    ...flag('enumerable', property.enumerable),
    ...flag('configurable', property.configurable),
  ];
  return `${name}: ${kind} [${flags.join(', ')}]`;
}

/** The own members of an object. */
function memberLines(prefix: string, object: object): string[] {
  return Object.entries(Object.getOwnPropertyDescriptors(object))
    .sort(([a], [b]) => (a < b ? -1 : 1))
    .map(([name, member]) => propertyLine(`${prefix}.${name}`, member));
}

/** The page global, in a page without a native channel and in one with it: the shim makes a different bridge in each. */
async function globalLines(index: URL): Promise<string[]> {
  const shim = await readFile(new URL('dist/slimbridge.js', JS_DIR), 'utf8');
  // The timers never fire, so the handshake wait does not keep this script running.
  const timers = { setTimeout: () => 0, clearTimeout: () => {} };
  const channel = { webkit: { messageHandlers: { slimbridge: { postMessage: () => {} } } } };
  const declared = await bridgeMembers(index);
  const lines: string[] = [];
  for (const [title, globals] of [
    ['Without a native channel', timers],
    ['With a native channel', { ...timers, ...channel }],
  ] as const) {
    const context = vm.createContext({ ...globals });
    vm.runInContext(shim, context);
    // Read inside the page: whether the page can replace or delete the global is part of the API.
    const property = vm.runInContext("Object.getOwnPropertyDescriptor(globalThis, 'SlimBridge')", context) as
      | PropertyDescriptor
      | undefined;
    if (!property) throw new Error(`${title}, the shim defined no SlimBridge`);
    const api = property.value as { bridge?: object };
    if (!api.bridge) throw new Error(`${title}, the shim made no bridge`);
    const actual = Object.getOwnPropertyNames(api.bridge).sort();
    if (actual.join() !== declared.join()) {
      throw new Error(`${title}, SlimBridge.bridge has ${actual.join(', ')}, but Bridge declares ${declared.join(', ')}`);
    }
    lines.push(
      '',
      `// ${title}:`,
      propertyLine('globalThis.SlimBridge', property),
      ...memberLines('SlimBridge', api),
      ...memberLines('SlimBridge.bridge', api.bridge),
    );
  }
  return lines;
}

function usageLine(command: string): string {
  // Without arguments, the command prints its usage and fails.
  const { stderr } = spawnSync(process.execPath, [command], { encoding: 'utf8' });
  const usage = stderr.split(/\r?\n/).find((line) => line.startsWith('Usage: '));
  if (usage === undefined) throw new Error(`${command} printed no usage: ${stderr}`);
  return usage;
}

interface Manifest {
  readonly name: string;
  readonly main?: string;
  readonly types?: string;
  readonly typesVersions?: unknown;
  readonly exports: Record<string, Record<string, string>>;
  readonly bin: Record<string, string>;
}

/**
 * The declaration file consumers get for the package root. Newer resolution
 * modes read `exports`, older ones `main` and `types`, so both must agree.
 */
function rootDeclarations(manifest: Manifest): string {
  const entries = Object.keys(manifest.exports);
  const root = manifest.exports['.'];
  // The listing describes one entry point: another one needs a section of its own.
  if (entries.join() !== '.' || root === undefined) throw new Error(`Unsupported entry points: ${entries.join(', ')}`);
  const conditions = Object.keys(root);
  if (conditions.join() !== 'types,default') throw new Error(`Unsupported export conditions: ${conditions.join(', ')}`);
  if (manifest.typesVersions !== undefined) throw new Error('Unsupported: typesVersions in package.json');
  if (manifest.types !== root['types'] || manifest.main !== root['default']) {
    throw new Error('package.json: main and types differ from the targets in exports');
  }
  return root['types'] as string;
}

/** Reads the package from `project`, where it is installed as an app gets it. */
async function buildListing(project: string): Promise<string> {
  const directory = pathToFileURL(path.join(project, 'node_modules', 'slimbridge') + path.sep);
  const manifest = JSON.parse(await readFile(new URL('package.json', directory), 'utf8')) as Manifest;
  const index = new URL(rootDeclarations(manifest), directory);
  const commands = Object.entries(manifest.bin);
  return [
    '// The public API of the slimbridge npm package. Generated by `npm run build:api`:',
    '// do not edit by hand (docs/public-api.md).',
    '',
    '// ---- Entry points ----',
    '',
    ...Object.keys(manifest.exports).map((entry) => `import: ${entry}`),
    ...commands.map(([name]) => `command: ${name}`),
    '',
    '// ---- Package exports ----',
    ...(await declarationLines(index)),
    '',
    '// ---- Package exports at run time ----',
    '',
    ...runtimeLines(project, manifest.name),
    '',
    '// ---- The SlimBridge page global (the injected shim) ----',
    ...(await globalLines(index)),
    '',
    '// ---- The slimbridge-generate command ----',
    '',
    ...commands.map(([, target]) => usageLine(fileURLToPath(new URL(target, directory)))),
    '',
  ].join('\n');
}

const current = await withInstalledPackage(buildListing);
if (process.argv.includes('--check')) {
  const committed = (await readFile(LISTING, 'utf8').catch(() => '')).replaceAll('\r\n', '\n');
  if (committed === current) {
    console.log('OK: the public API matches api/slimbridge.api.txt');
  } else {
    const before = committed.split('\n');
    const after = current.split('\n');
    console.error('The public API differs from api/slimbridge.api.txt:');
    for (const line of before) if (!after.includes(line)) console.error(`- ${line}`);
    for (const line of after) if (!before.includes(line)) console.error(`+ ${line}`);
    console.error('If the change is intended, run `npm run build:api` and commit the file (docs/public-api.md).');
    process.exitCode = 1;
  }
} else {
  await mkdir(new URL('./', LISTING), { recursive: true });
  await writeFile(LISTING, current);
  console.log('Wrote api/slimbridge.api.txt');
}
