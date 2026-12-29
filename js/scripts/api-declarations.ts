/**
 * Reads the declaration files of the package for its public API listing
 * (api-listing.ts): every declaration a module exports, under the name it
 * exports, the types those declarations use, and which type each name means.
 */

import { readFile } from 'node:fs/promises';

import { parse } from '@babel/parser';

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
  /** The local name of an import, to its module and its name there. */
  readonly imports: Map<string, { url: URL; name: string }>;
  /** The exported name of a re-export, to its module and its name there. It is not a name inside this module. */
  readonly reexports: Map<string, { url: URL; name: string }>;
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
  const module: Module = {
    declarations: new Map(),
    references: new Map(),
    exports: new Set(),
    imports: new Map(),
    reexports: new Map(),
  };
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
        module.imports.set(nameOf(specifier['local'] as Node), link);
      }
    } else if (node.type === 'ExportNamedDeclaration') {
      if (isNode(node['declaration'])) declare(node['declaration'], true);
      for (const specifier of (node['specifiers'] as Node[] | undefined) ?? []) {
        const local = nameOf(specifier['local'] as Node);
        const exported = nameOf(specifier['exported'] as Node);
        if (isNode(node['source'])) module.reexports.set(exported, { url: resolve(node['source']), name: local });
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

/** The module and the name that finally declare what `name` means inside the module `url`. */
async function findDeclaration(url: URL, name: string): Promise<{ url: URL; name: string } | undefined> {
  const module = await loadModule(url);
  if (module.declarations.has(name)) return { url, name };
  const link = module.imports.get(name);
  return link && findExport(link.url, link.name);
}

/** The module and the name that finally declare what the module `url` exports as `name`. */
async function findExport(url: URL, name: string): Promise<{ url: URL; name: string } | undefined> {
  const link = (await loadModule(url)).reexports.get(name);
  return link ? findExport(link.url, link.name) : findDeclaration(url, name);
}

/**
 * The declarations of everything the module `index` exports, and of the types
 * those declarations use. A `// Uses:` line above a declaration says which
 * types its names refer to: the text alone does not, because an import can
 * give a type another name.
 */
export async function declarationLines(index: URL): Promise<string[]> {
  const keyOf = (found: { url: URL; name: string }): string => `${found.url.href}#${found.name}`;
  const exported: { name: string; found: { url: URL; name: string } }[] = [];
  /** The name an app imports each exported declaration by: the first one, if there are more. */
  const publicNames = new Map<string, string>();
  for (const name of [...(await loadModule(index)).exports].sort()) {
    const found = await findExport(index, name);
    if (!found) throw new Error(`${index.href} exports ${name}, which has no declaration`);
    exported.push({ name, found });
    if (!publicNames.has(keyOf(found))) publicNames.set(keyOf(found), name);
  }

  const lines: string[] = [];
  /** The types that are used but not exported, by name. */
  const internal = new Map<string, { url: URL; name: string }>();
  const list = async (found: { url: URL; name: string }, prefix: string, modifier: string): Promise<void> => {
    const module = await loadModule(found.url);
    const uses: string[] = [];
    for (const reference of [...(module.references.get(found.name) as Set<string>)].sort()) {
      const used = await findDeclaration(found.url, reference);
      if (!used || keyOf(used) === keyOf(found)) continue;
      const publicName = publicNames.get(keyOf(used));
      if (publicName === undefined) {
        const other = internal.get(used.name);
        // The listing names a type without its module, so the name must be enough.
        if (other && keyOf(other) !== keyOf(used)) {
          throw new Error(`Unsupported: ${keyOf(other)} and ${keyOf(used)} are not exported and share a name`);
        }
        internal.set(used.name, used);
      }
      const target = publicName ?? used.name;
      const binding = target === reference ? target : `${target} as ${reference}`;
      uses.push(publicName === undefined ? `${binding} (not exported)` : binding);
    }
    const usesLine = uses.length > 0 ? `// Uses: ${uses.join(', ')}\n` : '';
    lines.push('', prefix + usesLine + modifier + (module.declarations.get(found.name) as string[]).join('\n'));
  };
  for (const { name, found } of exported) {
    // An alias is the name an app imports, and the declaration does not show it.
    await list(found, found.name === name ? '' : `// Exported as ${name}:\n`, 'export ');
  }
  // Listing a type can add more to the map, and the loop reaches those too.
  for (const found of internal.values()) await list(found, '// Not exported, but used above:\n', '');
  return lines;
}

/** The members the exported `Bridge` interface declares. */
export async function bridgeMembers(index: URL): Promise<string[]> {
  const found = await findExport(index, 'Bridge');
  const text = found && (await loadModule(found.url)).declarations.get(found.name)?.join('\n');
  if (text === undefined) throw new Error('The package exports no Bridge type');
  const { program } = parse(text, { sourceType: 'module', plugins: ['typescript'] }) as unknown as {
    program: { body: Node[] };
  };
  const members = ((program.body[0] as Node)['body'] as Node)['body'] as Node[];
  return [...new Set(members.map((member) => (member['key'] as Node)['name'] as string))].sort();
}
