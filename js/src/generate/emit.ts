/**
 * Emits the typed wrapper module for one validated definition file
 * (spec/method-definitions.md): the named types from $defs, a facade
 * interface with one typed method per native method and one typed listener
 * per event, and a factory that wraps a bridge with them — the spec §1 typed
 * wrappers for bridge.call and bridge.on. The TypeScript column of the
 * mapping in spec §8 is the rule. The output is deterministic: every list is
 * sorted, so the text depends on the file's content, not on the order its
 * members happen to be written in.
 */

import { aliasReach, type DefinitionFile, type EventDefinition, type MethodDefinition, type TypeExpression } from './definitions.ts';

export interface EmitOptions {
  /** The module specifier the generated file imports the library types from, for example "slimbridge". */
  readonly importSource: string;
  /** The input file's name, named in the header comment. */
  readonly fileName: string;
}

/**
 * The TypeScript keywords a member name can be (protocol §8 allows any
 * lowerCamelCase segment), quoted in the generated code where they would
 * otherwise be a syntax error.
 */
const RESERVED_NAMES: ReadonlySet<string> = new Set([
  'as',
  'async',
  'await',
  'break',
  'case',
  'catch',
  'class',
  'const',
  'continue',
  'debugger',
  'default',
  'delete',
  'do',
  'else',
  'enum',
  'export',
  'extends',
  'false',
  'finally',
  'for',
  'function',
  'if',
  'implements',
  'import',
  'in',
  'instanceof',
  'interface',
  'let',
  'new',
  'null',
  'package',
  'private',
  'protected',
  'public',
  'return',
  'static',
  'super',
  'switch',
  'this',
  'throw',
  'true',
  'try',
  'typeof',
  'var',
  'void',
  'while',
  'with',
  'yield',
]);

function pascalCase(name: string): string {
  return name.charAt(0).toUpperCase() + name.slice(1);
}

function memberKey(member: string): string {
  return RESERVED_NAMES.has(member) ? `'${member}'` : member;
}

/** The JSDoc lines for one member: its description, then its declared application error codes (spec §9). */
function jsdoc(description: string | undefined, errors: readonly number[] | undefined): string[] {
  const parts: string[] = [];
  if (description !== undefined) {
    for (const line of description.replaceAll('\r\n', '\n').split('\n')) {
      // A comment-close sequence inside the text would end the JSDoc early.
      parts.push(line.replaceAll('*/', '*\\/'));
    }
  }
  if (errors !== undefined && errors.length > 0) {
    if (parts.length > 0) parts.push('');
    parts.push(`Application error codes: ${errors.join(', ')}.`);
  }
  if (parts.length === 0) return [];
  if (parts.length === 1) return [`  /** ${parts[0]} */`];
  return ['  /**', ...parts.map((line) => (line === '' ? '   *' : `   * ${line}`)), '   */'];
}

/**
 * The map definitions that take part in an alias cycle: one whose values
 * reference it or another map that references back, transitively. A cycle of
 * this kind fails as type aliases (TS2456), so every map in a cycle is
 * emitted as an index-signature interface, which breaks it; a map that only
 * references acyclic maps stays a `Record` alias.
 */
function mapsInAliasCycles(defs: Readonly<Record<string, TypeExpression>>): Set<string> {
  const deps = new Map<string, Set<string>>();
  for (const [name, expr] of Object.entries(defs)) {
    if (expr.kind !== 'map') continue;
    const direct = new Set<string>();
    for (const reached of aliasReach(expr.values, defs)) {
      if (defs[reached]?.kind === 'map') direct.add(reached);
    }
    deps.set(name, direct);
  }
  const cyclic = new Set<string>();
  for (const start of deps.keys()) {
    const seen = new Set<string>();
    const stack = [...(deps.get(start) ?? [])];
    while (stack.length > 0) {
      const current = stack.pop() as string;
      if (current === start) {
        cyclic.add(start);
        break;
      }
      if (seen.has(current)) continue;
      seen.add(current);
      stack.push(...(deps.get(current) ?? []));
    }
  }
  return cyclic;
}

/** One $defs entry as its declaration lines. */
function emitDef(
  name: string,
  expr: TypeExpression,
  defs: Readonly<Record<string, TypeExpression>>,
  cyclicMaps: ReadonlySet<string>,
): string[] {
  switch (expr.kind) {
    case 'record': {
      const lines = [`export interface ${name} {`];
      for (const prop of Object.keys(expr.properties).sort()) {
        const value = expr.properties[prop];
        if (value === undefined) continue;
        const text = emitType(value, defs);
        lines.push(expr.required.includes(prop) ? `  ${prop}: ${text};` : `  ${prop}?: ${text};`);
      }
      lines.push('}');
      return lines;
    }
    case 'map': {
      const values = emitType(expr.values, defs);
      if (cyclicMaps.has(name)) {
        return [`export interface ${name} {`, `  [key: string]: ${values};`, '}'];
      }
      return [`export type ${name} = Record<string, ${values}>;`];
    }
    default:
      return [`export type ${name} = ${emitType(expr, defs)};`];
  }
}

/** One inline type expression as TypeScript text (spec §8, the TypeScript column). */
function emitType(expr: TypeExpression, defs: Readonly<Record<string, TypeExpression>>): string {
  switch (expr.kind) {
    case 'null':
      return 'null';
    case 'boolean':
      return 'boolean';
    case 'integer':
    case 'number':
      return 'number';
    case 'string':
      return 'string';
    case 'stringEnum':
      // Sorted, so the output depends on the declared values, not on their order.
      return [...expr.values].sort().map((value) => JSON.stringify(value)).join(' | ');
    case 'integerEnum':
      return [...expr.values].sort((a, b) => a - b).map((value) => String(value)).join(' | ');
    case 'array': {
      const items = emitType(expr.items, defs);
      // A union element needs parentheses inside the array brackets.
      return expr.items.kind === 'stringEnum' || expr.items.kind === 'integerEnum' || expr.items.kind === 'nullable'
        ? `(${items})[]`
        : `${items}[]`;
    }
    case 'record': {
      const parts: string[] = [];
      for (const prop of Object.keys(expr.properties).sort()) {
        const value = expr.properties[prop];
        if (value === undefined) continue;
        const text = emitType(value, defs);
        parts.push(expr.required.includes(prop) ? `${prop}: ${text}` : `${prop}?: ${text}`);
      }
      return parts.length === 0 ? '{}' : `{ ${parts.join('; ')} }`;
    }
    case 'map':
      return `Record<string, ${emitType(expr.values, defs)}>`;
    case 'ref':
      return expr.name;
    case 'nullable':
      return `${emitType(expr.inner, defs)} | null`;
  }
}

function methodSignature(member: string, def: MethodDefinition, defs: Readonly<Record<string, TypeExpression>>): string {
  const key = memberKey(member);
  const result = emitType(def.result, defs);
  const params =
    def.params !== undefined ? `params: ${emitType(def.params, defs)}, options?: CallOptions` : 'options?: CallOptions';
  return `  ${key}(${params}): Promise<${result}>;`;
}

function listenerSignature(member: string, def: EventDefinition, defs: Readonly<Record<string, TypeExpression>>): string {
  const name = `on${pascalCase(member)}`;
  // An event without data carries no payload: its listener takes no argument.
  // An event whose data is the null type carries the payload null (spec §5).
  if (def.data === undefined) return `  ${name}(listener: () => void): () => void;`;
  return `  ${name}(listener: (data: ${emitType(def.data, defs)}) => void): () => void;`;
}

/** The full text of the wrapper module for one validated definition file. */
export function emitModule(file: DefinitionFile, options: EmitOptions): string {
  const { module: moduleName, methods, events, defs } = file;
  if (/['"\\\n\r]/.test(options.importSource)) {
    throw new Error(`${options.fileName}: the import source must not contain quotes or line breaks: ${options.importSource}`);
  }
  const facade = pascalCase(moduleName);
  if (facade in defs) {
    throw new Error(
      `${options.fileName}: the $defs name "${facade}" collides with the facade interface of module "${moduleName}"; rename the $defs entry`,
    );
  }

  const methodNames = Object.keys(methods).sort();
  const eventNames = Object.keys(events).sort();
  const defNames = Object.keys(defs).sort();
  const cyclicMaps = mapsInAliasCycles(defs);

  const lines: string[] = [];
  lines.push(`// Generated by js/scripts/generate.ts from ${options.fileName}; do not edit.`);
  lines.push('// The types follow the TypeScript column of spec/method-definitions.md section 8.');
  lines.push('');
  const imports = ['Bridge'];
  if (methodNames.length > 0) imports.push('CallOptions');
  if (eventNames.some((name) => events[name]?.data !== undefined)) imports.push('EventListener');
  lines.push(`import type { ${imports.join(', ')} } from '${options.importSource}';`);
  lines.push('');

  for (const name of defNames) {
    const expr = defs[name];
    if (expr === undefined) continue;
    lines.push(...emitDef(name, expr, defs, cyclicMaps));
    lines.push('');
  }

  lines.push(
    `/** The typed surface of the \`${moduleName}\` module: typed \`bridge.call\` methods and typed \`bridge.on\` listeners. */`,
  );
  lines.push(`export interface ${facade} {`);
  for (const member of methodNames) {
    const def = methods[member];
    if (def === undefined) continue;
    lines.push(...jsdoc(def.description, def.errors));
    lines.push(methodSignature(member, def, defs));
  }
  for (const member of eventNames) {
    const def = events[member];
    if (def === undefined) continue;
    lines.push(...jsdoc(def.description, undefined));
    lines.push(listenerSignature(member, def, defs));
  }
  lines.push('}');
  lines.push('');

  lines.push(`/** Wraps \`bridge\` with typed access to the \`${moduleName}\` module. */`);
  lines.push(`export function create${facade}(bridge: Bridge): ${facade} {`);
  if (methodNames.length === 0 && eventNames.length === 0) {
    lines.push('  return {};');
    lines.push('}');
    return `${lines.join('\n')}\n`;
  }
  lines.push('  return {');
  for (const member of methodNames) {
    const def = methods[member];
    if (def === undefined) continue;
    const name = `${moduleName}.${member}`;
    const result = emitType(def.result, defs);
    const key = memberKey(member);
    const call =
      def.params !== undefined
        ? `bridge.call<${result}>(${JSON.stringify(name)}, params, options)`
        : `bridge.call<${result}>(${JSON.stringify(name)}, undefined, options)`;
    const arrow = def.params !== undefined ? '(params, options)' : '(options)';
    lines.push(`    ${key}: ${arrow} => ${call},`);
  }
  for (const member of eventNames) {
    const def = events[member];
    if (def === undefined) continue;
    const name = `${moduleName}.${member}`;
    const listener = `on${pascalCase(member)}`;
    // A listener that takes data is unsound to pass as EventListener directly
    // under strictFunctionTypes, so the generated code casts it.
    const call =
      def.data !== undefined
        ? `bridge.on(${JSON.stringify(name)}, listener as EventListener)`
        : `bridge.on(${JSON.stringify(name)}, listener)`;
    lines.push(`    ${listener}: (listener) => ${call},`);
  }
  lines.push('  };');
  lines.push('}');
  return `${lines.join('\n')}\n`;
}