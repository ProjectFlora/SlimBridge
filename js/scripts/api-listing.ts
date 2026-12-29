/**
 * Writes the public API listing of the package, api/slimbridge.api.txt, or
 * checks that the committed one is current (docs/public-api.md). It lists:
 *
 * - the entry points and the command in package.json
 * - every declaration the package exports, and the types those declarations use
 * - the names the package exports at run time
 * - the members of the `SlimBridge` page global that the shim defines, and of
 *   its `bridge`, in a page with and without a native channel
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

import { parse } from '@babel/parser';

import { withInstalledPackage } from './installed-package.ts';

const JS_DIR = new URL('../', import.meta.url);
const LISTING = new URL('api/slimbridge.api.txt', JS_DIR);

/** An AST node, as far as this script reads it. */
interface Node {
  readonly type: string;
  readonly start: number;
  readonly end: number;
  readonly [key: string]: unknown;
}

/** One module's declarations by name, and where its imports and re-exports come from. */
interface Module {
  readonly declarations: Map<string, string[]>;
  readonly references: Map<string, Set<string>>;
  readonly exports: Set<string>;
  /** The local name of an import or re-export, to its module and its name there. */
  readonly links: Map<string, { url: URL; name: string }>;
}

function isNode(value: unknown): value is Node {
  return typeof value === 'object' && value !== null && typeof (value as Node).type === 'string';
}

/** The names of every identifier below `node`: a superset of the types it uses. */
function identifiersIn(node: Node, found = new Set<string>()): Set<string> {
  if (node.type === 'Identifier') found.add(node['name'] as string);
  for (const [key, value] of Object.entries(node)) {
    if (key.endsWith('Comments')) continue;
    for (const child of Array.isArray(value) ? value : [value]) {
      if (isNode(child)) identifiersIn(child, found);
    }
  }
  return found;
}

const modules = new Map<string, Module>();

async function loadModule(url: URL): Promise<Module> {
  const known = modules.get(url.href);
  if (known) return known;
  const source = await readFile(url, 'utf8');
  const file = parse(source, { sourceType: 'module', plugins: [['typescript', { dts: true }]] }) as unknown as {
    program: { body: Node[] };
    comments: Node[];
  };
  const module: Module = { declarations: new Map(), references: new Map(), exports: new Set(), links: new Map() };
  modules.set(url.href, module);

  /** The source text of `node` without its comments and blank lines. */
  const textOf = (node: Node): string => {
    let text = '';
    let position = node.start;
    for (const comment of file.comments) {
      if (comment.start < position || comment.end > node.end) continue;
      text += source.slice(position, comment.start);
      position = comment.end;
    }
    text += source.slice(position, node.end);
    return text
      .split('\n')
      .map((line) => line.trimEnd())
      .filter((line) => line !== '')
      .join('\n');
  };
  const nameOf = (node: Node): string => (node['name'] ?? node['value']) as string;
  // The declaration files import '.ts' or '.js' paths; the types are in '.d.ts'.
  const resolve = (specifier: Node): URL =>
    new URL((specifier['value'] as string).replace(/\.(?:ts|js)$/, '.d.ts'), url);
  const declare = (node: Node, exported: boolean): void => {
    const names =
      node.type === 'VariableDeclaration'
        ? (node['declarations'] as Node[]).map((declarator) => nameOf(declarator['id'] as Node))
        : [nameOf(node['id'] as Node)];
    for (const name of names) {
      module.declarations.set(name, [...(module.declarations.get(name) ?? []), textOf(node)]);
      module.references.set(name, identifiersIn(node, module.references.get(name)));
      if (exported) module.exports.add(name);
    }
  };

  for (const node of file.program.body) {
    if (node.type === 'ImportDeclaration') {
      for (const specifier of node['specifiers'] as Node[]) {
        if (specifier.type !== 'ImportSpecifier') throw new Error(`${url.href}: unsupported ${specifier.type}`);
        const link = { url: resolve(node['source'] as Node), name: nameOf(specifier['imported'] as Node) };
        module.links.set(nameOf(specifier['local'] as Node), link);
      }
    } else if (node.type === 'ExportNamedDeclaration') {
      if (isNode(node['declaration'])) declare(node['declaration'], true);
      for (const specifier of (node['specifiers'] as Node[] | undefined) ?? []) {
        const local = nameOf(specifier['local'] as Node);
        const exported = nameOf(specifier['exported'] as Node);
        if (isNode(node['source'])) module.links.set(exported, { url: resolve(node['source']), name: local });
        else if (local !== exported) throw new Error(`${url.href}: unsupported renamed export ${exported}`);
        module.exports.add(exported);
      }
    } else if (/Declaration$|^TSDeclareFunction$/.test(node.type) && isNode(node['id'])) {
      declare(node, false);
    } else if (node.type === 'VariableDeclaration') {
      declare(node, false);
    } else {
      // Nothing is skipped silently: an export this script cannot read must fail the check.
      throw new Error(`${url.href}: unsupported statement ${node.type}`);
    }
  }
  return module;
}

/** The module and the name that finally declare `name`, following imports and re-exports. */
async function findDeclaration(url: URL, name: string): Promise<{ url: URL; name: string } | undefined> {
  const module = await loadModule(url);
  if (module.declarations.has(name)) return { url, name };
  const link = module.links.get(name);
  return link && findDeclaration(link.url, link.name);
}

/** The declarations of everything the module `index` exports, and of the types those declarations use. */
export async function declarationLines(index: URL): Promise<string[]> {
  const exported = [...(await loadModule(index)).exports].sort();
  const lines: string[] = [];
  const listed = new Set<string>();
  const internal: { url: URL; name: string }[] = [];
  const list = async (found: { url: URL; name: string }, prefix: string): Promise<void> => {
    const module = await loadModule(found.url);
    lines.push('', prefix + (module.declarations.get(found.name) as string[]).join('\n'));
    for (const reference of [...(module.references.get(found.name) as Set<string>)].sort()) {
      const used = await findDeclaration(found.url, reference);
      if (used) internal.push(used);
    }
  };
  for (const name of exported) {
    const found = await findDeclaration(index, name);
    if (!found) throw new Error(`${index.href} exports ${name}, which has no declaration`);
    listed.add(`${found.url.href}#${found.name}`);
    // An alias is the name an app imports, and the declaration does not show it.
    await list(found, found.name === name ? 'export ' : `// Exported as ${name}:\nexport `);
  }
  for (let next = internal.shift(); next !== undefined; next = internal.shift()) {
    const key = `${next.url.href}#${next.name}`;
    if (listed.has(key)) continue;
    listed.add(key);
    await list(next, '// Not exported, but used above:\n');
  }
  return lines;
}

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

/** The own members of an object, with what a page may do to each. */
function memberLines(prefix: string, object: object): string[] {
  const flag = (name: string, on: boolean | undefined): string[] => (on ? [name] : []);
  return Object.entries(Object.getOwnPropertyDescriptors(object))
    .sort(([a], [b]) => (a < b ? -1 : 1))
    .map(([name, member]) => {
      const kind = member.get || member.set ? 'accessor' : typeof member.value;
      const flags = [
        ...flag('get', member.get !== undefined),
        ...flag('set', member.set !== undefined),
        ...flag('writable', member.writable),
        ...flag('enumerable', member.enumerable),
        ...flag('configurable', member.configurable),
      ];
      return `${prefix}.${name}: ${kind} [${flags.join(', ')}]`;
    });
}

/** The members the exported `Bridge` interface declares. */
async function bridgeMembers(index: URL): Promise<string[]> {
  const found = await findDeclaration(index, 'Bridge');
  const text = found && (await loadModule(found.url)).declarations.get(found.name)?.join('\n');
  if (text === undefined) throw new Error('The package exports no Bridge type');
  const { program } = parse(text, { sourceType: 'module', plugins: ['typescript'] }) as unknown as {
    program: { body: Node[] };
  };
  const members = ((program.body[0] as Node)['body'] as Node)['body'] as Node[];
  return [...new Set(members.map((member) => (member['key'] as Node)['name'] as string))].sort();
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
    const api = vm.runInContext('SlimBridge', context) as { bridge?: object };
    if (!api.bridge) throw new Error(`${title}, the shim made no bridge`);
    const actual = Object.getOwnPropertyNames(api.bridge).sort();
    if (actual.join() !== declared.join()) {
      throw new Error(`${title}, SlimBridge.bridge has ${actual.join(', ')}, but Bridge declares ${declared.join(', ')}`);
    }
    lines.push('', `// ${title}:`, ...memberLines('SlimBridge', api), ...memberLines('SlimBridge.bridge', api.bridge));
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

async function main(): Promise<void> {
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
}

// Not when a test imports this module.
if (process.argv[1] === fileURLToPath(import.meta.url)) await main();
