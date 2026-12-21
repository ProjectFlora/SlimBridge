// Changed-line coverage classifier (#151): which lines of a TypeScript
// source file can carry an instruction.
//
// The js coverage job scores a pull request's changed lines against c8's
// LCOV report, but c8 records every line of a loaded file — comments and
// blanks included — so the run must not score a line that only holds
// comment or literal text (see scripts/diff_coverage.py). This classifier
// answers that with the TypeScript parser behind js/'s @babel/parser
// devDependency instead of a hand-rolled scanner: a line is executable when
// at least one real token sits on it. Comments are skipped by token type, a
// regex literal is one token (the /* inside /[/*]/ is literal text, never a
// comment), template text tokens carry data rather than instructions, and a
// file the parser rejects yields null so the caller scores every DA line of
// it instead of guessing.
//
// Usage: node scripts/code_lines.mjs   (JSON on stdin, JSON on stdout)
//   in:  {"files": [{"path": "js/src/a.ts", "text": "..."}]}
//   out: {"files": {"js/src/a.ts": [1, 2, 5]}}   (null for an unparseable file)
//
// @babel/parser resolves from js/node_modules whatever the working
// directory is.

import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
import { createRequire } from "node:module";

const require = createRequire(new URL("../js/package.json", import.meta.url));
const parser = require("@babel/parser");

// Token labels that never make a line executable: end-of-file is not code,
// comments are the lines this filter exists to exclude, and template text
// tokens ("...${" and "...`", longer than the "..." spread operator) are
// literal data between the interpolations.
const NON_CODE_LABELS = new Set(["eof", "CommentLine", "CommentBlock"]);

function isTemplateText(label) {
  return label.startsWith("...") && label.length > 3;
}

/**
 * The 1-based line numbers of TEXT that carry at least one real token, or
 * null when the parser rejects the file.
 */
export function executableLines(text) {
  let ast;
  try {
    ast = parser.parse(text, {
      sourceType: "module",
      plugins: ["typescript"],
      tokens: true,
    });
  } catch {
    // The parser rejects the file: the caller falls back to every DA line
    // rather than dropping it.
    return null;
  }
  const lines = new Set();
  for (const token of ast.tokens) {
    const label = typeof token.type === "string" ? token.type : token.type.label;
    if (NON_CODE_LABELS.has(label) || isTemplateText(label)) continue;
    for (let n = token.loc.start.line; n <= token.loc.end.line; n += 1) {
      lines.add(n);
    }
  }
  return [...lines].sort((a, b) => a - b);
}

// CLI: one node process classifies every file of the run.
function main() {
  const request = JSON.parse(readFileSync(0, "utf8"));
  const files = {};
  for (const entry of request.files) {
    files[entry.path] = executableLines(entry.text);
  }
  process.stdout.write(JSON.stringify({ files }));
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main();
}
