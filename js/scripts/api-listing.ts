/**
 * Writes the public API listing of the package, api/slimbridge.api.txt, or
 * checks that the committed one is current (docs/public-api.md). It lists:
 *
 * - the entry points and the command in package.json
 * - every declaration index.d.ts exports, and the types those declarations use
 * - the members of the `SlimBridge` page global that the shim defines
 * - the usage text of the slimbridge-generate command
 *
 * It reads the build output, so run `npm run build` first.
 *
 *   node scripts/api-listing.ts           (npm run build:api)
 *   node scripts/api-listing.ts --check   (npm run check:api)
 */

import { spawnSync } from 'node:child_process';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

import { parse } from '@babel/parser';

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

async function declarationLines(): Promise<string[]> {
  const index = new URL('dist/index.d.ts', JS_DIR);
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
    if (!found) throw new Error(`index.d.ts exports ${name}, which has no declaration`);
    listed.add(`${found.url.href}#${found.name}`);
    await list(found, 'export ');
  }
  for (let next = internal.shift(); next !== undefined; next = internal.shift()) {
    const key = `${next.url.href}#${next.name}`;
    if (listed.has(key)) continue;
    listed.add(key);
    await list(next, '// Not exported, but used above:\n');
  }
  return lines;
}

async function globalLines(): Promise<string[]> {
  const context = vm.createContext({ setTimeout, clearTimeout });
  vm.runInContext(await readFile(new URL('dist/slimbridge.js', JS_DIR), 'utf8'), context);
  const api = vm.runInContext('SlimBridge', context) as Record<string, unknown>;
  return Object.getOwnPropertyNames(api)
    .sort()
    .map((name) => `SlimBridge.${name}: ${typeof api[name]}`);
}

function usageLine(): string {
  // Without arguments, the command prints its usage and fails.
  const command = fileURLToPath(new URL('dist/generate/bin.js', JS_DIR));
  const { stderr } = spawnSync(process.execPath, [command], { encoding: 'utf8' });
  const usage = stderr.split(/\r?\n/).find((line) => line.startsWith('Usage: '));
  if (usage === undefined) throw new Error(`slimbridge-generate printed no usage: ${stderr}`);
  return usage;
}

async function buildListing(): Promise<string> {
  const { exports, bin } = JSON.parse(await readFile(new URL('package.json', JS_DIR), 'utf8')) as {
    exports: Record<string, unknown>;
    bin: Record<string, string>;
  };
  return [
    '// The public API of the slimbridge npm package. Generated by `npm run build:api`:',
    '// do not edit by hand (docs/public-api.md).',
    '',
    '// ---- Entry points ----',
    '',
    ...Object.keys(exports).map((entry) => `import: ${entry}`),
    ...Object.keys(bin).map((name) => `command: ${name}`),
    '',
    '// ---- Package exports ----',
    ...(await declarationLines()),
    '',
    '// ---- The SlimBridge page global (the injected shim) ----',
    '',
    ...(await globalLines()),
    '',
    '// ---- The slimbridge-generate command ----',
    '',
    usageLine(),
    '',
  ].join('\n');
}

const current = await buildListing();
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
