// Tests for scripts/code_lines.mjs, the TypeScript-tokenizer classifier
// behind the changed-line coverage table (#151). Run with:
//   node --test scripts/test_code_lines.mjs
//
// The cases mirror the reproductions the review threads recorded: every one
// of them is a line classification that a hand-rolled scanner got wrong, so
// the parser's real token stream is the contract.

import test from "node:test";
import assert from "node:assert/strict";

import { executableLines } from "./code_lines.mjs";

// The lines a classification marks, as a set.
function lines(text) {
  return new Set(executableLines(text));
}

test("comments and blanks are not executable, code is", () => {
  const got = lines(
    [
      "/**", // 1: block comment opens
      " * doc", // 2
      " */", // 3: block comment closes
      "", // 4: blank
      "// line", // 5
      "export const a = 1;", // 6: code
      "/* one-line */", // 7
      "  // indented", // 8
      "export const b = 2; // trailing", // 9: code with a trailing comment
      "/* note */ export const c = 3;", // 10: code after a closing delimiter
      "/* starts here", // 11: multiline block comment opens
      " * continues */ export const d = 4;", // 12: it ends before code
      "const value = 1; /* explanation", // 13: code, then a block opens
      " * continuation", // 14: inside that block, no code
      " */ more;", // 15: the block ends before more code
    ].join("\n"),
  );
  assert.deepEqual([...got], [6, 9, 10, 12, 13, 15]);
});

test("comment text inside a string opens no block and hides nothing", () => {
  const got = lines(
    [
      'const marker = "/*";', // 1: /* inside the string is literal text
      "export const after = 2;", // 2: still code, no phantom block
      "const uncovered = 3;", // 3
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 2, 3]);
});

test("a block opened after a string line keeps its continuation unscored", () => {
  const got = lines(
    [
      'const url = "https://example.org"; /* explanation', // 1: the // stays in the string; the block really opens
      " * continuation", // 2: inside the block
      " */", // 3: the block ends
      "export const after = 1;", // 4: code after the block
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 4]);
});

test("a regex after return opens no phantom block", () => {
  const got = lines(
    [
      "export function pick(): RegExp {", // 1
      "  return /[/*]/;", // 2: the class's /* is literal text inside one regex token
      "}", // 3
      "export const after = 1;", // 4: still scorable
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 2, 3, 4]);
});

test("a regex statement after a control block keeps following lines scorable", () => {
  const got = lines(
    [
      "if (true) {} /[/*]/.test('/');", // 1: statement-position regex
      "const uncovered = 1;", // 2: no phantom block hides it
      "export const after = uncovered;", // 3
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 2, 3]);
});

test("a regex statement after a function declaration keeps following lines scorable", () => {
  const got = lines(
    [
      'function ready() {} /[/*]/.test("/");', // 1: the declaration body is a statement block
      "const uncovered = 1;", // 2
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 2]);
});

test("a regex after an interpolated template block keeps following lines scorable", () => {
  const got = lines(
    [
      'if (true) { const x = `${1}`; } /[/*]/.test("/");', // 1: the interpolation does not eat the block brace
      "const uncovered = 1;", // 2
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 2]);
});

test("template text is data, interpolations and code are executable", () => {
  const got = lines(
    [
      "const t = `line one", // 1: code opens the template
      "plain text line", // 2: template text, not executable
      "more ${value} text", // 3: the interpolation's tokens are executable
      "end`;", // 4: the closing ; is executable
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 3, 4]);
});

test("division through a comment keeps the continuation unscored", () => {
  const got = lines(
    [
      "const half = 10 /* divisor follows */", // 1: the comment ends the line; 10 carries through it
      "  / 2 /* explanation", // 2: division, then a real block opens
      " * continuation", // 3: inside the block
      " */", // 4
      "export const after = 1;", // 5: code after the block is scored
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 2, 5]);
});

test("a member named like a keyword divides and does not swallow the comment", () => {
  const got = lines(
    [
      "export const obj = { return: 10 };", // 1
      "export const half = obj.return / 2 /* note", // 2: division, then a real block opens
      " * the halving is cached", // 3: inside the block
      " */", // 4
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 2]);
});

test("division after a function expression stays division", () => {
  const got = lines(
    [
      "const half = (function () { return 10; })() / 2 /* note", // 1: the call expression ends the dividend; the block really opens
      " * continuation", // 2: inside the block
      " */", // 3
      "export const after = half;", // 4: code after the block is scored
    ].join("\n"),
  );
  assert.deepEqual([...got], [1, 4]);
});

test("an increment statement is executable", () => {
  assert.deepEqual([...lines("++ counter;")], [1]);
});

test("a file the parser rejects yields null", () => {
  assert.equal(executableLines("const = ;;; ((( "), null);
});
