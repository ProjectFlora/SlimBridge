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

import { type DefinitionFile, type EventDefinition, type MethodDefinition, type TypeExpression } from './definitions.ts';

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

/**
 * The names a generated wrapper cannot declare: the library types it imports
 * (Bridge always, CallOptions with methods, EventListener with payload
 * events) and the built-ins its output references (Promise in method
 * signatures, Record in map types). A $defs entry or a facade with one of
 * these names would collide with the import (TS2440) or shadow the built-in
 * reference (TS2315), so the generator reserves them and rejects the file.
 */
const PROTECTED_NAMES: ReadonlySet<string> = new Set(['Bridge', 'CallOptions', 'EventListener', 'Promise', 'Record']);

function memberKey(member: string): string {
  return RESERVED_NAMES.has(member) ? `'${member}'` : member;
}

/**
 * The shape every name has when it reaches a code position in the generated
 * file: parse-time validation gives member names the lowerCamelCase segments
 * of protocol §8 and $defs names the PascalCase of spec §6. This pattern
 * re-checks that shape at the emit boundary, so the generated code never
 * depends on a name that has not passed it — defense in depth for a
 * DefinitionFile built without the parser.
 */
const EMITTED_NAME_PATTERN = /^[A-Za-z][A-Za-z0-9]*$/;

function assertEmittable(fileName: string, path: string, name: string): void {
  if (!EMITTED_NAME_PATTERN.test(name)) {
    throw new Error(`${fileName}: ${path}: the name ${JSON.stringify(name)} is not emittable into generated code`);
  }
}

/** Re-checks every name an expression emits into a code position: record properties and $ref names. */
function checkEmittableExpr(fileName: string, path: string, expr: TypeExpression): void {
  switch (expr.kind) {
    case 'record':
      for (const prop of Object.keys(expr.properties)) {
        const value = expr.properties[prop];
        assertEmittable(fileName, `${path}.properties.${prop}`, prop);
        if (value !== undefined) checkEmittableExpr(fileName, `${path}.properties.${prop}`, value);
      }
      return;
    case 'map':
      checkEmittableExpr(fileName, `${path}.additionalProperties`, expr.values);
      return;
    case 'array':
      checkEmittableExpr(fileName, `${path}.items`, expr.items);
      return;
    case 'nullable':
      checkEmittableExpr(fileName, `${path}.anyOf`, expr.inner);
      return;
    case 'ref':
      assertEmittable(fileName, path, expr.name);
      return;
    default:
      return;
  }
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
    // Sorted, so the JSDoc depends on the declared codes, not on their order.
    parts.push(`Application error codes: ${[...errors].sort((a, b) => a - b).join(', ')}.`);
  }
  if (parts.length === 0) return [];
  if (parts.length === 1) return [`  /** ${parts[0]} */`];
  return ['  /**', ...parts.map((line) => (line === '' ? '   *' : `   * ${line}`)), '   */'];
}

/**
 * The $defs names an expression reaches through the positions a type alias
 * resolves eagerly: references, nullable wrappers, and map values. A record
 * member or an array element defers resolution, so the walk stops there.
 */
function eagerReach(expr: TypeExpression, defs: Readonly<Record<string, TypeExpression>>): Set<string> {
  const reached = new Set<string>();
  const queue: TypeExpression[] = [expr];
  while (queue.length > 0) {
    const current = queue.shift() as TypeExpression;
    switch (current.kind) {
      case 'ref': {
        if (!reached.has(current.name)) {
          reached.add(current.name);
          const target = defs[current.name];
          if (target !== undefined) queue.push(target);
        }
        break;
      }
      case 'nullable':
        queue.push(current.inner);
        break;
      case 'map':
        queue.push(current.values);
        break;
      default:
        // Records and arrays defer: a cycle through one is not an alias cycle.
        break;
    }
  }
  return reached;
}

/**
 * The $defs whose emitted type alias would reference itself through a map:
 * `type Tree = Record<string, Tree> | null` fails as TS2456, so every cycle
 * must be broken. A cyclic top-level map is emitted as an index-signature
 * interface (spec §8); a map nested in any other expression of a cyclic
 * definition is emitted as an inline index signature, `{ [key: string]: T }`
 * — the anonymous equivalent, which defers the same way.
 */
function aliasCyclicDefs(defs: Readonly<Record<string, TypeExpression>>): Set<string> {
  const cyclic = new Set<string>();
  for (const [name, expr] of Object.entries(defs)) {
    if (eagerReach(expr, defs).has(name)) cyclic.add(name);
  }
  return cyclic;
}

/** One $defs entry as its declaration lines. */
function emitDef(
  name: string,
  expr: TypeExpression,
  defs: Readonly<Record<string, TypeExpression>>,
  cyclicDefs: ReadonlySet<string>,
): string[] {
  // A cyclic definition breaks its alias cycle: a top-level map becomes an
  // index-signature interface, and every map in its expression an inline one.
  const inlineMaps = cyclicDefs.has(name);
  switch (expr.kind) {
    case 'record': {
      const propNames = Object.keys(expr.properties).sort();
      if (propNames.length === 0) {
        // An empty record is the empty JSON object: as an empty interface it
        // would accept any non-nullish value, so it carries the never index
        // signature instead, which rejects primitives and arrays at compile time.
        return [`export interface ${name} {`, '  [key: string]: never;', '}'];
      }
      const lines = [`export interface ${name} {`];
      for (const prop of propNames) {
        const value = expr.properties[prop];
        if (value === undefined) continue;
        const text = emitType(value, defs, inlineMaps);
        lines.push(expr.required.includes(prop) ? `  ${prop}: ${text};` : `  ${prop}?: ${text};`);
      }
      lines.push('}');
      return lines;
    }
    case 'map': {
      const values = emitType(expr.values, defs, inlineMaps);
      if (inlineMaps) {
        return [`export interface ${name} {`, `  [key: string]: ${values};`, '}'];
      }
      return [`export type ${name} = Record<string, ${values}>;`];
    }
    default:
      return [`export type ${name} = ${emitType(expr, defs, inlineMaps)};`];
  }
}

/**
 * One inline type expression as TypeScript text (spec §8, the TypeScript
 * column). `inlineMaps` emits the maps of a cyclic definition as inline
 * index signatures instead of `Record`, which defers the alias cycle.
 */
function emitType(expr: TypeExpression, defs: Readonly<Record<string, TypeExpression>>, inlineMaps: boolean): string {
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
      const items = emitType(expr.items, defs, inlineMaps);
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
        const text = emitType(value, defs, inlineMaps);
        parts.push(expr.required.includes(prop) ? `${prop}: ${text}` : `${prop}?: ${text}`);
      }
      // An empty record is the empty JSON object: {} as a TypeScript type
      // would accept any non-nullish value, the never index signature does not.
      return parts.length === 0 ? '{ [key: string]: never }' : `{ ${parts.join('; ')} }`;
    }
    case 'map':
      return inlineMaps
        ? `{ [key: string]: ${emitType(expr.values, defs, inlineMaps)} }`
        : `Record<string, ${emitType(expr.values, defs, inlineMaps)}>`;
    case 'ref':
      return expr.name;
    case 'nullable':
      return `${emitType(expr.inner, defs, inlineMaps)} | null`;
  }
}

function methodSignature(member: string, def: MethodDefinition, defs: Readonly<Record<string, TypeExpression>>): string {
  const key = memberKey(member);
  const result = emitType(def.result, defs, false);
  const params =
    def.params !== undefined
      ? `params: ${emitType(def.params, defs, false)}, options?: CallOptions`
      : 'options?: CallOptions';
  return `  ${key}(${params}): Promise<${result}>;`;
}

function listenerSignature(member: string, def: EventDefinition, defs: Readonly<Record<string, TypeExpression>>): string {
  const name = `on${pascalCase(member)}`;
  // An event without data carries no payload: its listener takes no argument.
  // An event whose data is the null type carries the payload null (spec §5).
  if (def.data === undefined) return `  ${name}(listener: () => void): () => void;`;
  return `  ${name}(listener: (data: ${emitType(def.data, defs, false)}) => void): () => void;`;
}

/** The full text of the wrapper module for one validated definition file. */
export function emitModule(file: DefinitionFile, options: EmitOptions): string {
  const { module: moduleName, methods, events, defs } = file;
  if (/['"\\\n\r]/.test(options.importSource)) {
    throw new Error(`${options.fileName}: the import source must not contain quotes or line breaks: ${options.importSource}`);
  }
  // Defense in depth at the emit boundary: every name that reaches a code
  // position is re-checked here, whatever produced the DefinitionFile.
  assertEmittable(options.fileName, 'module', moduleName);
  for (const name of Object.keys(defs).sort()) {
    const expr = defs[name];
    assertEmittable(options.fileName, `$defs.${name}`, name);
    if (PROTECTED_NAMES.has(name)) {
      throw new Error(
        `${options.fileName}: $defs.${name}: the name "${name}" is reserved for the library types the generated file imports and the built-in types it uses; rename the $defs entry`,
      );
    }
    if (expr !== undefined) checkEmittableExpr(options.fileName, `$defs.${name}`, expr);
  }
  for (const member of Object.keys(methods).sort()) {
    const def = methods[member];
    if (def === undefined) continue;
    assertEmittable(options.fileName, `methods.${member}`, member);
    if (def.params !== undefined) checkEmittableExpr(options.fileName, `methods.${member}.params`, def.params);
    checkEmittableExpr(options.fileName, `methods.${member}.result`, def.result);
  }
  for (const member of Object.keys(events).sort()) {
    const def = events[member];
    if (def === undefined) continue;
    assertEmittable(options.fileName, `events.${member}`, member);
    if (def.data !== undefined) checkEmittableExpr(options.fileName, `events.${member}.data`, def.data);
  }
  const facade = pascalCase(moduleName);
  if (PROTECTED_NAMES.has(facade)) {
    throw new Error(
      `${options.fileName}: the facade interface of module "${moduleName}" is named "${facade}", which is reserved for the library types the generated file imports and the built-in types it uses; rename the module`,
    );
  }
  if (Object.hasOwn(defs, facade)) {
    throw new Error(
      `${options.fileName}: the $defs name "${facade}" collides with the facade interface of module "${moduleName}"; rename the $defs entry`,
    );
  }

  const methodNames = Object.keys(methods).sort();
  const eventNames = Object.keys(events).sort();
  const defNames = Object.keys(defs).sort();
  const cyclicDefs = aliasCyclicDefs(defs);

  // A method whose name is the listener an event generates (on{Pascal} of the
  // event name) would share one facade name with it: the facade cannot hold
  // both, and the object literal would silently drop the method. Reject the
  // file with an error naming both members instead.
  const listenerOf = new Map<string, string>();
  for (const event of eventNames) listenerOf.set(`on${pascalCase(event)}`, event);
  for (const member of methodNames) {
    const event = listenerOf.get(member);
    if (event !== undefined) {
      throw new Error(
        `${options.fileName}: methods.${member} collides with the listener generated for events.${event}: the facade would hold both under one name "${member}"; rename the method or the event`,
      );
    }
  }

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
    lines.push(...emitDef(name, expr, defs, cyclicDefs));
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
    const result = emitType(def.result, defs, false);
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