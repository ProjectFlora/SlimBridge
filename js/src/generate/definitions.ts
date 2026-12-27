/**
 * Reads and validates SlimBridge method definition files
 * (spec/method-definitions.md, format 1): the envelope, the method and event
 * definitions, and the closed subset of type expressions. The generator is a
 * consumer of the format: a file it cannot fully validate is an error, never a
 * partial result, and a file with an unsupported format is reported, not
 * processed (spec §11).
 */

/** One JSON value type, as a parsed type expression (spec §6). */
export type TypeExpression =
  | { readonly kind: 'null' }
  | { readonly kind: 'boolean' }
  | { readonly kind: 'integer' }
  | { readonly kind: 'number' }
  | { readonly kind: 'string' }
  | { readonly kind: 'stringEnum'; readonly values: readonly string[] }
  | { readonly kind: 'integerEnum'; readonly values: readonly number[] }
  | { readonly kind: 'array'; readonly items: TypeExpression }
  | {
      readonly kind: 'record';
      readonly properties: Readonly<Record<string, TypeExpression>>;
      readonly required: readonly string[];
    }
  | { readonly kind: 'map'; readonly values: TypeExpression }
  | { readonly kind: 'ref'; readonly name: string }
  | { readonly kind: 'nullable'; readonly inner: TypeExpression };

/** One method the native side registers (spec §4). */
export interface MethodDefinition {
  /** The params type; `undefined` when the method takes no parameters. */
  readonly params: TypeExpression | undefined;
  readonly result: TypeExpression;
  /** The declared application error codes (spec §9); `undefined` when the method declares none. */
  readonly errors: readonly number[] | undefined;
  readonly description: string | undefined;
}

/** One event the native side emits (spec §5). */
export interface EventDefinition {
  /** The payload type; `undefined` when the event carries no payload, which is not the same as a `null` payload. */
  readonly data: TypeExpression | undefined;
  readonly description: string | undefined;
}

/** One validated definition file: a whole native module (spec §3). */
export interface DefinitionFile {
  readonly module: string;
  readonly methods: Readonly<Record<string, MethodDefinition>>;
  readonly events: Readonly<Record<string, EventDefinition>>;
  readonly defs: Readonly<Record<string, TypeExpression>>;
}

/** A name segment: lowerCamelCase, one segment (protocol §8). */
const SEGMENT_PATTERN = /^[a-z][a-zA-Z0-9]*$/;
/** A `$defs` name: PascalCase (spec §6). */
const DEF_NAME_PATTERN = /^[A-Z][A-Za-z0-9]*$/;
const RESERVED_MODULE = 'slimbridge';
const MAX_FULL_NAME_LENGTH = 128;
const MAX_ERROR_CODE = 2147483647;
const SCALAR_TYPES: readonly string[] = ['null', 'boolean', 'integer', 'number', 'string'];
const REF_PATTERN = /^#\/\$defs\/([A-Z][A-Za-z0-9]*)$/;

function fail(fileName: string, path: string, message: string): never {
  throw new Error(path === '' ? `${fileName}: ${message}` : `${fileName}: ${path}: ${message}`);
}

function isObject(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/** Whether the JSON value is exactly the null type expression `{"type": "null"}`. */
function isNullSchema(value: unknown): boolean {
  return isObject(value) && Object.keys(value).length === 1 && value['type'] === 'null';
}

/**
 * The `$defs` names an expression reaches through references and nullable
 * wrappers only, without passing through a record, a map, or an array: the
 * walk a cycle of pure aliases would take (spec §6).
 */
export function aliasReach(expr: TypeExpression, defs: Readonly<Record<string, TypeExpression>>): Set<string> {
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
      default:
        // Scalars, enums, and the structural types end the walk: a cycle
        // through one of them is valid (spec §6).
        break;
    }
  }
  return reached;
}

/** Whether the expression resolves, through `$ref` chains, to neither a nullable nor a null expression. */
function resolvesThroughNullableOrRef(json: unknown, defs: Readonly<Record<string, unknown>>): boolean {
  let current: unknown = json;
  // A pure alias cycle never resolves; stop at a revisited name and let the
  // cycle validation (aliasReach) report it with the precise error.
  const seen = new Set<string>();
  while (isObject(current) && typeof current['$ref'] === 'string') {
    const match = REF_PATTERN.exec(current['$ref']);
    if (match === null) return false;
    const name = match[1] as string;
    if (seen.has(name)) return false;
    seen.add(name);
    current = defs[name];
    if (current === undefined) return false;
  }
  if (!isObject(current)) return false;
  return 'anyOf' in current || isNullSchema(current);
}

function parseEnum(
  values: unknown,
  kind: 'string' | 'integer',
  fileName: string,
  path: string,
): { readonly values: readonly (string | number)[] } {
  if (!Array.isArray(values) || values.length === 0) fail(fileName, path, 'enum must be a non-empty array');
  const seen = new Set<string | number>();
  for (const value of values) {
    if (kind === 'string') {
      if (typeof value !== 'string') fail(fileName, path, `every enum value must be a string, got ${JSON.stringify(value)}`);
    } else if (!Number.isSafeInteger(value)) {
      fail(fileName, path, `every enum value must be a safe integer, got ${JSON.stringify(value)}`);
    }
    if (seen.has(value as string | number)) fail(fileName, path, `duplicate enum value ${JSON.stringify(value)}`);
    seen.add(value as string | number);
  }
  return { values: values as (string | number)[] };
}

function parseTypeExpression(
  value: unknown,
  defs: Readonly<Record<string, unknown>>,
  fileName: string,
  path: string,
): TypeExpression {
  if (!isObject(value)) fail(fileName, path, 'a type expression must be an object');
  const keys = Object.keys(value);

  if (keys.includes('$ref')) {
    if (keys.length !== 1) fail(fileName, path, `a reference expression allows only the $ref member, found: ${keys.join(', ')}`);
    const ref = value['$ref'];
    if (typeof ref !== 'string') fail(fileName, path, '$ref must be a string');
    const match = REF_PATTERN.exec(ref);
    if (match === null) fail(fileName, path, `$ref must be of the form "#/$defs/Name", got ${JSON.stringify(ref)}`);
    const name = match[1] as string;
    if (!Object.hasOwn(defs, name)) fail(fileName, path, `unknown reference ${ref}: the file has no $defs entry "${name}"`);
    return { kind: 'ref', name };
  }

  if (keys.includes('anyOf')) {
    if (keys.length !== 1) fail(fileName, path, `a nullable expression allows only the anyOf member, found: ${keys.join(', ')}`);
    const branches = value['anyOf'];
    if (!Array.isArray(branches) || branches.length !== 2) fail(fileName, path, 'anyOf must hold exactly two branches');
    const [first, second] = branches as unknown[];
    const firstIsNull = isNullSchema(first);
    const secondIsNull = isNullSchema(second);
    if (firstIsNull === secondIsNull) fail(fileName, path, 'exactly one anyOf branch must be {"type": "null"}');
    const other = firstIsNull ? second : first;
    if (resolvesThroughNullableOrRef(other, defs)) {
      fail(fileName, path, 'the other anyOf branch must not itself be nullable, directly or through a $ref');
    }
    return { kind: 'nullable', inner: parseTypeExpression(other, defs, fileName, `${path}.anyOf`) };
  }

  if (!keys.includes('type')) fail(fileName, path, 'not a valid type expression: expected "type", "$ref", or "anyOf"');
  const type = value['type'];
  if (typeof type !== 'string') fail(fileName, path, 'type must be a string');

  if (type === 'null' || type === 'boolean' || type === 'integer' || type === 'number' || type === 'string') {
    const extra = keys.filter((key) => key !== 'type');
    if (extra.length === 0) return { kind: type } as TypeExpression;
    if (extra.length === 1 && extra[0] === 'enum' && (type === 'string' || type === 'integer')) {
      const parsed = parseEnum(value['enum'], type, fileName, `${path}.enum`);
      return type === 'string'
        ? { kind: 'stringEnum', values: parsed.values as readonly string[] }
        : { kind: 'integerEnum', values: parsed.values as readonly number[] };
    }
    fail(fileName, path, `unexpected members of a ${type} expression: ${extra.join(', ')} (enum is allowed only on "string" and "integer")`);
  }

  if (type === 'array') {
    const extra = keys.filter((key) => key !== 'type' && key !== 'items');
    if (extra.length > 0) fail(fileName, path, `an array expression allows only the type and items members, found: ${extra.join(', ')}`);
    if (!('items' in value)) fail(fileName, path, 'an array expression needs "items"');
    return { kind: 'array', items: parseTypeExpression(value['items'], defs, fileName, `${path}.items`) };
  }

  if (type === 'object') {
    if ('additionalProperties' in value) {
      const extra = keys.filter((key) => key !== 'type' && key !== 'additionalProperties');
      if (extra.length > 0) {
        fail(fileName, path, `a map expression allows only the type and additionalProperties members, found: ${extra.join(', ')}`);
      }
      return { kind: 'map', values: parseTypeExpression(value['additionalProperties'], defs, fileName, `${path}.additionalProperties`) };
    }
    const extra = keys.filter((key) => key !== 'type' && key !== 'properties' && key !== 'required');
    if (extra.length > 0) fail(fileName, path, `a record expression allows only the type, properties, and required members, found: ${extra.join(', ')}`);
    if (!('properties' in value)) fail(fileName, path, 'a record expression needs "properties"; a bare {"type": "object"} is not valid');
    if (!isObject(value['properties'])) fail(fileName, path, 'properties must be an object');
    const properties: Record<string, TypeExpression> = {};
    const rawProperties = value['properties'] as Record<string, unknown>;
    for (const name of Object.keys(rawProperties)) {
      if (!SEGMENT_PATTERN.test(name)) fail(fileName, path, `property name "${name}" must be lowerCamelCase`);
      properties[name] = parseTypeExpression(rawProperties[name], defs, fileName, `${path}.properties.${name}`);
    }
    let required: readonly string[] = [];
    if ('required' in value) {
      const rawRequired = value['required'];
      if (!Array.isArray(rawRequired)) fail(fileName, path, 'required must be an array of names');
      const seen = new Set<string>();
      for (const name of rawRequired) {
        if (typeof name !== 'string') fail(fileName, path, `required name ${JSON.stringify(name)} must be a string`);
        if (seen.has(name)) fail(fileName, path, `duplicate required name "${name}"`);
        seen.add(name);
        if (!Object.hasOwn(properties, name)) fail(fileName, path, `required name "${name}" is not a key of properties`);
      }
      required = rawRequired as string[];
    }
    return { kind: 'record', properties, required };
  }

  fail(fileName, path, `unknown type ${JSON.stringify(type)}`);
}

function parseErrors(value: unknown, fileName: string, path: string): readonly number[] | undefined {
  if (!Array.isArray(value)) fail(fileName, path, 'errors must be an array of integers');
  const seen = new Set<number>();
  for (const code of value) {
    if (typeof code !== 'number' || !Number.isInteger(code) || code < 1 || code > MAX_ERROR_CODE) {
      fail(fileName, path, `every error code must be an integer from 1 to ${MAX_ERROR_CODE}, got ${JSON.stringify(code)}`);
    }
    if (seen.has(code)) fail(fileName, path, `duplicate error code ${code}`);
    seen.add(code);
  }
  return value as number[];
}

function parseDescription(value: unknown, fileName: string, path: string): string | undefined {
  if (typeof value !== 'string') fail(fileName, path, 'description must be a string');
  return value;
}

/**
 * Parses and validates one definition file's text. Every error names the file
 * and the member path it came from. Unknown members of the document, of a
 * method definition, and of an event definition are ignored (spec §3); the
 * type expressions are a closed subset and reject anything else (spec §6).
 */
export function parseDefinitionFile(fileName: string, text: string): DefinitionFile {
  let doc: unknown;
  try {
    doc = JSON.parse(text);
  } catch (error) {
    throw new Error(`${fileName}: not valid JSON: ${error instanceof Error ? error.message : String(error)}`);
  }
  if (!isObject(doc)) fail(fileName, '', 'a definition file must be a JSON object');

  if (!('format' in doc)) fail(fileName, 'format', 'format is required');
  if (doc['format'] !== 1) {
    fail(fileName, 'format', `unsupported format ${JSON.stringify(doc['format']) ?? String(doc['format'])}: this generator reads format 1`);
  }
  if (!('module' in doc)) fail(fileName, 'module', 'module is required');
  const moduleName = doc['module'];
  if (typeof moduleName !== 'string' || !SEGMENT_PATTERN.test(moduleName)) {
    fail(fileName, 'module', 'module must be one lowerCamelCase segment');
  }
  if (moduleName === RESERVED_MODULE) fail(fileName, 'module', `the module "${RESERVED_MODULE}" is reserved for the protocol`);
  for (const field of ['methods', 'events'] as const) {
    if (!(field in doc)) fail(fileName, field, `${field} is required`);
    if (!isObject(doc[field])) fail(fileName, field, `${field} must be an object`);
  }

  let rawDefs: Record<string, unknown> = {};
  if ('$defs' in doc) {
    if (!isObject(doc['$defs'])) fail(fileName, '$defs', '$defs must be an object');
    rawDefs = doc['$defs'] as Record<string, unknown>;
    for (const name of Object.keys(rawDefs)) {
      if (!DEF_NAME_PATTERN.test(name)) fail(fileName, `$defs.${name}`, 'a $defs name must be PascalCase');
    }
  }
  const defs: Record<string, TypeExpression> = {};
  for (const name of Object.keys(rawDefs)) {
    defs[name] = parseTypeExpression(rawDefs[name], rawDefs, fileName, `$defs.${name}`);
  }

  // A cycle of references must pass through a record, a map, or an array:
  // a cycle of pure aliases and nullable wrappers has no valid mapping (spec §6).
  for (const name of Object.keys(defs)) {
    const expr = defs[name];
    if (expr !== undefined && aliasReach(expr, defs).has(name)) {
      fail(fileName, `$defs.${name}`, 'a reference cycle does not pass through a record, a map, or an array');
    }
  }

  const methods: Record<string, MethodDefinition> = {};
  for (const member of Object.keys(doc['methods'] as Record<string, unknown>)) {
    if (!SEGMENT_PATTERN.test(member)) fail(fileName, `methods.${member}`, 'a member name must be lowerCamelCase');
    if (`${moduleName}.${member}`.length > MAX_FULL_NAME_LENGTH) {
      fail(fileName, `methods.${member}`, 'a full method name is at most 128 characters');
    }
    const value = (doc['methods'] as Record<string, unknown>)[member];
    const path = `methods.${member}`;
    if (!isObject(value)) fail(fileName, path, 'a method definition must be an object');
    // Unknown members are ignored (spec §3).
    if (!('result' in value)) fail(fileName, `${path}.result`, 'result is required: every method declares its result type');
    const result = parseTypeExpression(value['result'], rawDefs, fileName, `${path}.result`);
    const params = 'params' in value ? parseTypeExpression(value['params'], rawDefs, fileName, `${path}.params`) : undefined;
    if (params !== undefined) {
      // The params must describe a JSON object: a record or a map after resolving $refs.
      let current: TypeExpression = params;
      while (current.kind === 'ref') {
        const target = defs[current.name];
        if (target === undefined) break;
        current = target;
      }
      if (current.kind !== 'record' && current.kind !== 'map') {
        fail(fileName, `${path}.params`, 'params must describe a JSON object: a record or a map, after resolving $refs');
      }
    }
    methods[member] = {
      params,
      result,
      errors: 'errors' in value ? parseErrors(value['errors'], fileName, `${path}.errors`) : undefined,
      description: 'description' in value ? parseDescription(value['description'], fileName, `${path}.description`) : undefined,
    };
  }

  const events: Record<string, EventDefinition> = {};
  for (const member of Object.keys(doc['events'] as Record<string, unknown>)) {
    if (!SEGMENT_PATTERN.test(member)) fail(fileName, `events.${member}`, 'a member name must be lowerCamelCase');
    if (`${moduleName}.${member}`.length > MAX_FULL_NAME_LENGTH) {
      fail(fileName, `events.${member}`, 'a full event name is at most 128 characters');
    }
    const value = (doc['events'] as Record<string, unknown>)[member];
    const path = `events.${member}`;
    if (!isObject(value)) fail(fileName, path, 'an event definition must be an object');
    events[member] = {
      // Unknown members are ignored (spec §3).
      data: 'data' in value ? parseTypeExpression(value['data'], rawDefs, fileName, `${path}.data`) : undefined,
      description: 'description' in value ? parseDescription(value['description'], fileName, `${path}.description`) : undefined,
    };
  }

  return { module: moduleName, methods, events, defs };
}