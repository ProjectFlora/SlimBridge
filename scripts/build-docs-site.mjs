// Assembles the API reference site (#240): one directory with the landing
// page and the five package references, ready for GitHub Pages.
//
// The docs workflow builds each package's reference with its own generator
// (DocC, Dokka, TypeDoc, DocFX, gi-docgen — docs/api-references.md) and
// stages the outputs under docs-output/<platform>/. This script checks that
// every reference is present and has an entry point (index.html), copies the
// five into the output directory, and generates the landing page that links
// them. A missing or empty reference fails the run: an incomplete site is
// never published.
//
// Usage: node scripts/build-docs-site.mjs [--input DIR] [--output DIR]
//   --input:  the directory holding the five references (default
//             <repo root>/docs-output)
//   --output: the site directory to write (default <repo root>/docs-site)
//
// The version on the landing page is the shared repository version, read
// from js/package.json: from 0.3.0 on, every package is released together
// with one version number (CONTRIBUTING.md, "Versioning and releases").

import { cp, mkdir, readFile, realpath, writeFile, rm, stat } from "node:fs/promises";
import { basename, dirname, isAbsolute, relative, resolve, sep } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

// The five references, in site order. The id is the output subdirectory; the
// description and package names mirror the package READMEs.
export const PLATFORMS = [
  {
    id: "apple",
    title: "Apple (Swift)",
    description: "The Apple adapter: WKWebView on iOS, iPadOS, and macOS",
    packages: "SlimBridge",
  },
  {
    id: "android",
    title: "Android (Kotlin)",
    description: "The Android adapter: WebView on Android 10 and newer",
    packages: "slimbridge",
  },
  {
    id: "js",
    title: "Web (TypeScript)",
    description: "The web-content package: calls, events, and transports",
    packages: "slimbridge",
  },
  {
    id: "windows",
    title: "Windows (C#)",
    description: "The Windows adapter: WebView2",
    packages: "SlimBridge.Core, SlimBridge.WebView2, SlimBridge.WinUI",
  },
  {
    id: "linux",
    title: "Linux (C)",
    description: "The Linux adapter: WebKitGTK",
    packages: "slimbridge",
  },
];

const REPOSITORY_URL = "https://github.com/ProjectFlora/SlimBridge";

/**
 * True when a path returned by relative() climbs to or past its base
 * directory. Only a complete `..` component counts: a name that merely
 * starts with two dots, like `..references`, is an ordinary child
 * directory, not an ancestor traversal.
 */
function climbsAboveBase(rel) {
  return rel === ".." || rel.startsWith(`..${sep}`);
}

/** True when one of the two paths is the other or contains it. */
function overlaps(a, b) {
  if (a === b) {
    return true;
  }
  const aToB = relative(a, b);
  if (!climbsAboveBase(aToB) && !isAbsolute(aToB)) {
    return true; // b is inside a
  }
  const bToA = relative(b, a);
  return !climbsAboveBase(bToA) && !isAbsolute(bToA); // a is inside b
}

/**
 * Resolves an absolute path to its real location, following directory
 * symlinks and Windows junctions: resolve() is lexical only, so an alias
 * can make two paths that look disjoint point at the same directory. For a
 * path that does not exist yet, resolves the deepest existing ancestor and
 * re-appends the missing components, so an output under a symlinked parent
 * is checked at its real location too. When nothing along the path exists
 * (an unavailable drive root, say), there is nothing to alias or delete:
 * the lexical path is returned.
 */
async function realPath(path) {
  const missing = [];
  let current = path;
  for (;;) {
    try {
      await stat(current);
      break;
    } catch (error) {
      if (error.code !== "ENOENT" && error.code !== "ENOTDIR") {
        throw error;
      }
      const parent = dirname(current);
      if (parent === current) {
        return resolve(path);
      }
      missing.unshift(basename(current));
      current = parent;
    }
  }
  const real = await realpath(current);
  return missing.length === 0 ? real : resolve(real, ...missing);
}

/**
 * Builds the site: validates the references under inputDir, copies them into
 * outputDir, and writes the landing page. Throws when a reference is missing
 * or has no usable index.html. The output directory is removed only after
 * every reference passed validation, so a failed run keeps the previous site;
 * an output path that overlaps the input directory is rejected up front,
 * because removing it would delete the staged references. The overlap is
 * compared at the real locations of both paths, so a symlink or junction
 * alias cannot hide an overlap that resolve() alone would miss. Removal and
 * writing use the original output path: fs.rm does not follow the final
 * path component, so an output path that is itself a link loses the link,
 * never the directory it points at.
 */
export async function buildSite(inputDir, outputDir, version) {
  const sourceRoot = await realPath(resolve(inputDir));
  // The overlap check runs at the real locations; the removal and the copy
  // below stay at the original output path, so a symlinked output cannot
  // turn the deletion into a recursive removal of the link target.
  const outputRoot = resolve(outputDir);
  const targetRoot = await realPath(outputRoot);
  if (overlaps(sourceRoot, targetRoot)) {
    throw new Error(
      `invalid output: ${targetRoot} overlaps the input directory ${sourceRoot}`,
    );
  }

  for (const platform of PLATFORMS) {
    const source = resolve(sourceRoot, platform.id);
    let sourceStat;
    try {
      sourceStat = await stat(source);
    } catch {
      throw new Error(`missing reference: ${source} does not exist`);
    }
    if (!sourceStat.isDirectory()) {
      throw new Error(`missing reference: ${source} is not a directory`);
    }
    // The entry point must be a usable landing page: a regular file with
    // content, not an empty file or a directory of that name.
    const index = resolve(source, "index.html");
    let indexStat;
    try {
      indexStat = await stat(index);
    } catch {
      throw new Error(`missing reference: ${source} has no index.html`);
    }
    if (!indexStat.isFile()) {
      throw new Error(`missing reference: ${source} index.html is not a file`);
    }
    if (indexStat.size === 0) {
      throw new Error(`missing reference: ${source} index.html is empty`);
    }
  }

  await rm(outputRoot, { recursive: true, force: true });
  await mkdir(outputRoot, { recursive: true });

  for (const platform of PLATFORMS) {
    await cp(
      resolve(sourceRoot, platform.id),
      resolve(outputRoot, platform.id),
      { recursive: true },
    );
  }

  await writeFile(resolve(outputRoot, "index.html"), landingPage(version));
}

/** The landing page: the five references with the shared version. */
export function landingPage(version) {
  const items = PLATFORMS.map(
    (platform) => `    <li>
      <a href="${platform.id}/">${platform.title}</a>
      <p>${platform.description}</p>
      <p class="packages">${platform.packages}</p>
    </li>`,
  ).join("\n");

  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>SlimBridge API references</title>
  <style>
    body { font-family: system-ui, sans-serif; line-height: 1.5; margin: 0 auto; max-width: 46rem; padding: 2rem 1rem; }
    h1 { font-size: 1.6rem; margin-bottom: 0.25rem; }
    .version { color: #57606a; margin-top: 0; }
    ul { list-style: none; padding: 0; }
    li { border-top: 1px solid #d0d7de; padding: 0.75rem 0; }
    li a { font-size: 1.1rem; font-weight: 600; }
    li p { margin: 0.25rem 0 0; }
    .packages { color: #57606a; font-family: ui-monospace, monospace; font-size: 0.85rem; }
    footer { border-top: 1px solid #d0d7de; color: #57606a; font-size: 0.9rem; margin-top: 2rem; padding-top: 0.75rem; }
  </style>
</head>
<body>
  <h1>SlimBridge API references</h1>
  <p class="version">Version ${version}: every package of SlimBridge is released together with one version number.</p>
  <ul>
${items}
  </ul>
  <footer>
    Generated from the source documentation comments of every package.
    <a href="${REPOSITORY_URL}">ProjectFlora/SlimBridge</a>
  </footer>
</body>
</html>
`;
}

/** The shared repository version, from js/package.json. */
export async function readVersion(rootDir) {
  const text = await readFile(resolve(rootDir, "js/package.json"), "utf8");
  const version = JSON.parse(text).version;
  if (typeof version !== "string" || version.length === 0) {
    throw new Error("js/package.json has no version");
  }
  return version;
}

// CLI: assemble the site from the staged references.
async function main(argv) {
  let input = null;
  let output = null;
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === "--input" && argv[i + 1]) {
      input = argv[i + 1];
      i += 1;
    } else if (argv[i] === "--output" && argv[i + 1]) {
      output = argv[i + 1];
      i += 1;
    } else {
      throw new Error(`unknown argument: ${argv[i] ?? "(none)"}`);
    }
  }
  const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
  const inputDir = input ? resolve(input) : resolve(root, "docs-output");
  const outputDir = output ? resolve(output) : resolve(root, "docs-site");
  const version = await readVersion(root);
  await buildSite(inputDir, outputDir, version);
  console.log(`API reference site written to ${outputDir}`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main(process.argv.slice(2)).catch((error) => {
    console.error(error.message);
    process.exitCode = 1;
  });
}