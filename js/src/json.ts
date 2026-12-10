/**
 * JSON helpers for the wire format (spec/protocol.md §2 and §10).
 */

/**
 * The length in bytes of `text` encoded as UTF-8, without allocating.
 *
 * A lone surrogate counts as 3 bytes, the size of the U+FFFD replacement
 * character that UTF-8 encoders write for it.
 */
export function utf8ByteLength(text: string): number {
  let bytes = 0;
  for (let i = 0; i < text.length; i++) {
    const unit = text.charCodeAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xd800 && unit <= 0xdbff && i + 1 < text.length) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i++;
      } else {
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

/** Whether `text` is longer than `limit` bytes in UTF-8. Stops counting early for long texts. */
export function exceedsUtf8Limit(text: string, limit: number): boolean {
  // Every UTF-16 code unit takes at least 1 and at most 3 UTF-8 bytes.
  if (text.length > limit) return true;
  if (text.length * 3 <= limit) return false;
  return utf8ByteLength(text) > limit;
}

const QUOTE = 0x22; // "
const BACKSLASH = 0x5c; // \
const COLON = 0x3a; // :
const COMMA = 0x2c; // ,
const OPEN_OBJECT = 0x7b; // {
const CLOSE_OBJECT = 0x7d; // }
const OPEN_ARRAY = 0x5b; // [
const CLOSE_ARRAY = 0x5d; // ]

/**
 * The deepest nesting of arrays and objects this implementation accepts
 * (spec §10): deeper input is dropped like an oversized message, and is never
 * reported as a parse error. The spec requires every implementation to accept
 * at least 512 levels, and forbids a limit below 512, so this is fixed at 512
 * and not configurable, like the Apple adapter's `JSONParser.maxDepth`.
 */
export const MAX_DEPTH = 512;

/**
 * The deepest nesting of arrays and objects in `text`, in levels (spec §10).
 *
 * Braces and brackets inside a string never count, so the scan skips string
 * contents. The count never builds a value tree, so deeply nested input
 * cannot overflow the stack, and it never throws: an unterminated or malformed
 * container simply has whatever depth its open containers reach.
 */
export function countNestingDepth(text: string): number {
  let depth = 0;
  let max = 0;
  let inString = false;
  for (let i = 0; i < text.length; i++) {
    const char = text.charCodeAt(i);
    if (inString) {
      if (char === BACKSLASH) i++;
      else if (char === QUOTE) inString = false;
    } else if (char === QUOTE) {
      inString = true;
    } else if (char === OPEN_OBJECT || char === OPEN_ARRAY) {
      depth++;
      if (depth > max) max = depth;
    } else if (char === CLOSE_OBJECT || char === CLOSE_ARRAY) {
      depth--;
    }
  }
  return max;
}

interface ObjectFrame {
  keys: Set<string>;
  expectingKey: boolean;
}

/**
 * Finds the first duplicate member name in any object of `text`, at any depth.
 *
 * `text` must already be valid JSON (for example, accepted by `JSON.parse`).
 * Keys are compared after their escapes are decoded, so `"a"` and `"a"`
 * are duplicates. The scan is iterative, so deeply nested input cannot
 * overflow the stack.
 *
 * @returns the duplicated name, or `undefined` if there is none
 */
export function findDuplicateMemberName(text: string): string | undefined {
  // One entry per open container: an ObjectFrame for objects, null for arrays.
  const stack: (ObjectFrame | null)[] = [];
  let i = 0;
  while (i < text.length) {
    const char = text.charCodeAt(i);
    if (char === QUOTE) {
      const start = i;
      let hasEscape = false;
      i++;
      while (i < text.length) {
        const c = text.charCodeAt(i);
        if (c === BACKSLASH) {
          hasEscape = true;
          i += 2;
        } else if (c === QUOTE) {
          break;
        } else {
          i++;
        }
      }
      const top = stack[stack.length - 1];
      if (top && top.expectingKey) {
        const key = hasEscape ? (JSON.parse(text.slice(start, i + 1)) as string) : text.slice(start + 1, i);
        if (top.keys.has(key)) return key;
        top.keys.add(key);
        top.expectingKey = false;
      }
      i++;
      continue;
    }
    if (char === OPEN_OBJECT) {
      stack.push({ keys: new Set(), expectingKey: true });
    } else if (char === OPEN_ARRAY) {
      stack.push(null);
    } else if (char === CLOSE_OBJECT || char === CLOSE_ARRAY) {
      stack.pop();
    } else if (char === COMMA) {
      const top = stack[stack.length - 1];
      if (top) top.expectingKey = true;
    } else if (char === COLON) {
      const top = stack[stack.length - 1];
      if (top) top.expectingKey = false;
    }
    i++;
  }
  return undefined;
}

/** The outcome of {@link parseMessageText}. */
export type ParseResult =
  | { kind: 'ok'; value: unknown }
  | { kind: 'invalidJson' }
  | { kind: 'duplicateMember'; name: string };

/**
 * Parses one message's JSON text, rejecting duplicate member names (§2).
 *
 * Never throws.
 */
export function parseMessageText(text: string): ParseResult {
  let value: unknown;
  try {
    value = JSON.parse(text);
  } catch {
    return { kind: 'invalidJson' };
  }
  const duplicate = findDuplicateMemberName(text);
  if (duplicate !== undefined) return { kind: 'duplicateMember', name: duplicate };
  return { kind: 'ok', value };
}
