// Tests for scripts/build-docs-site.mjs, the API reference site assembler
// (#240). Run with:
//   node --test scripts/test_build_docs_site.mjs
//
// The contract: the site assembles only when all five references are staged
// with a usable entry point (a nonempty index.html file); the output path
// must not overlap the input directory, and a failed run keeps the previous
// site. The landing page links all five with the shared version.

import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, readFile, rm, symlink, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

import { PLATFORMS, buildSite, landingPage, readVersion } from "./build-docs-site.mjs";

// A fixture tree: inputDir with the five references, outputDir for the site.
async function makeFixture() {
  const root = await mkdtemp(join(tmpdir(), "build-docs-site-"));
  const inputDir = join(root, "docs-output");
  for (const platform of PLATFORMS) {
    const dir = join(inputDir, platform.id);
    await mkdir(dir, { recursive: true });
    await writeFile(join(dir, "index.html"), `<title>${platform.id} reference</title>`);
    await writeFile(join(dir, "page.html"), `${platform.id} page`);
  }
  return { root, inputDir, outputDir: join(root, "docs-site") };
}

test("buildSite copies the five references and writes the landing page", async () => {
  const { root, inputDir, outputDir } = await makeFixture();
  try {
    await buildSite(inputDir, outputDir, "9.8.7");

    const page = await readFile(join(outputDir, "index.html"), "utf8");
    for (const platform of PLATFORMS) {
      assert.match(page, new RegExp(`<a href="${platform.id}/">`));
      // The reference itself is copied with its contents.
      const copied = await readFile(join(outputDir, platform.id, "page.html"), "utf8");
      assert.equal(copied, `${platform.id} page`);
    }
    assert.match(page, /Version 9\.8\.7/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite replaces a stale output directory", async () => {
  const { root, inputDir, outputDir } = await makeFixture();
  try {
    await mkdir(outputDir, { recursive: true });
    await writeFile(join(outputDir, "stale.html"), "stale");
    await buildSite(inputDir, outputDir, "1.0.0");
    await assert.rejects(readFile(join(outputDir, "stale.html")));
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite fails when a reference is missing", async () => {
  const { root, inputDir, outputDir } = await makeFixture();
  try {
    await rm(join(inputDir, "linux"), { recursive: true, force: true });
    await assert.rejects(buildSite(inputDir, outputDir, "1.0.0"), /missing reference.*linux/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite fails when a reference has no index.html", async () => {
  const { root, inputDir, outputDir } = await makeFixture();
  try {
    await rm(join(inputDir, "js", "index.html"));
    await assert.rejects(buildSite(inputDir, outputDir, "1.0.0"), /missing reference.*js.*index\.html/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite fails when index.html is an empty file", async () => {
  const { root, inputDir, outputDir } = await makeFixture();
  try {
    await writeFile(join(inputDir, "js", "index.html"), "");
    await assert.rejects(buildSite(inputDir, outputDir, "1.0.0"), /js.*index\.html is empty/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite fails when index.html is a directory", async () => {
  const { root, inputDir, outputDir } = await makeFixture();
  try {
    await rm(join(inputDir, "js", "index.html"));
    await mkdir(join(inputDir, "js", "index.html"));
    await assert.rejects(buildSite(inputDir, outputDir, "1.0.0"), /js.*index\.html is not a file/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite refuses an output directory inside the input directory", async () => {
  const { root, inputDir } = await makeFixture();
  try {
    const outputDir = join(inputDir, "docs-site");
    await assert.rejects(buildSite(inputDir, outputDir, "1.0.0"), /overlaps/);
    // The staged references survive the rejected run.
    for (const platform of PLATFORMS) {
      await readFile(join(inputDir, platform.id, "index.html"));
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite refuses an output directory that contains a dot-dot-prefixed input directory", async () => {
  const { root } = await makeFixture();
  try {
    // A directory whose name starts with two dots is an ordinary child of
    // the output directory, not an ancestor traversal: the input nested
    // inside the output must still be refused, and the staged references
    // must survive the rejected run.
    const inputDir = join(root, "docs-output", "..references");
    for (const platform of PLATFORMS) {
      const dir = join(inputDir, platform.id);
      await mkdir(dir, { recursive: true });
      await writeFile(join(dir, "index.html"), `<title>${platform.id} reference</title>`);
    }
    const outputDir = join(root, "docs-output");
    await assert.rejects(buildSite(inputDir, outputDir, "1.0.0"), /overlaps/);
    for (const platform of PLATFORMS) {
      await readFile(join(inputDir, platform.id, "index.html"));
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite refuses an input that aliases into the output directory through a symlink", async () => {
  const { root } = await makeFixture();
  try {
    // The staged references live inside the output directory, reached
    // through a symlink: the lexical paths look disjoint, but removing the
    // output would delete the references, so the run must be refused and
    // the references must survive it.
    const siteDir = join(root, "site");
    const referencesDir = join(siteDir, "references");
    for (const platform of PLATFORMS) {
      const dir = join(referencesDir, platform.id);
      await mkdir(dir, { recursive: true });
      await writeFile(join(dir, "index.html"), `<title>${platform.id} reference</title>`);
    }
    const alias = join(root, "alias");
    await symlink(referencesDir, alias, process.platform === "win32" ? "junction" : "dir");
    await assert.rejects(buildSite(alias, siteDir, "1.0.0"), /overlaps/);
    for (const platform of PLATFORMS) {
      await readFile(join(referencesDir, platform.id, "index.html"));
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite refuses an output under a symlinked ancestor that lands inside the input directory", async () => {
  const { root, inputDir } = await makeFixture();
  try {
    // The output directory does not exist yet, but its parent is a symlink
    // into the input directory: the real output path is inside the input,
    // so the run must be refused instead of writing into the references.
    const link = join(root, "link");
    await symlink(inputDir, link, process.platform === "win32" ? "junction" : "dir");
    const outputDir = join(link, "docs-site");
    await assert.rejects(buildSite(inputDir, outputDir, "1.0.0"), /overlaps/);
    for (const platform of PLATFORMS) {
      await readFile(join(inputDir, platform.id, "index.html"));
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite replaces a symlinked output directory without touching its target", async () => {
  const { root, inputDir, outputDir } = await makeFixture();
  try {
    // The output path is a symlink to a directory outside the input, holding
    // unrelated files. The overlap check runs at the real locations, so the
    // link target is checked for overlap like any other output; the removal
    // itself must delete only the link. The site is then assembled as a
    // fresh directory at the output path, and the linked directory with its
    // unrelated file must survive.
    const target = join(root, "elsewhere");
    await mkdir(target);
    await writeFile(join(target, "unrelated.txt"), "keep me");
    await symlink(target, outputDir, process.platform === "win32" ? "junction" : "dir");
    await buildSite(inputDir, outputDir, "1.0.0");
    assert.equal(await readFile(join(target, "unrelated.txt"), "utf8"), "keep me");
    const page = await readFile(join(outputDir, "index.html"), "utf8");
    assert.match(page, /Version 1\.0\.0/);
    for (const platform of PLATFORMS) {
      await readFile(join(outputDir, platform.id, "index.html"));
    }
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite refuses an output directory that is the input directory", async () => {
  const { root, inputDir } = await makeFixture();
  try {
    await assert.rejects(buildSite(inputDir, inputDir, "1.0.0"), /overlaps/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("buildSite keeps the previous site when a later run fails", async () => {
  const { root, inputDir, outputDir } = await makeFixture();
  try {
    await buildSite(inputDir, outputDir, "1.0.0");
    await rm(join(inputDir, "linux"), { recursive: true, force: true });
    await assert.rejects(buildSite(inputDir, outputDir, "1.0.0"), /missing reference.*linux/);
    // The failed run did not remove the previous assembly.
    const page = await readFile(join(outputDir, "index.html"), "utf8");
    assert.match(page, /Version 1\.0\.0/);
    await readFile(join(outputDir, "apple", "index.html"));
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("landingPage links every platform with the version", () => {
  const page = landingPage("0.7.0");
  for (const platform of PLATFORMS) {
    assert.ok(page.includes(`<a href="${platform.id}/">${platform.title}</a>`));
    assert.ok(page.includes(platform.packages));
  }
  assert.match(page, /Version 0\.7\.0/);
});

test("readVersion reads the shared version from js/package.json", async () => {
  const root = await mkdtemp(join(tmpdir(), "build-docs-version-"));
  try {
    await mkdir(join(root, "js"), { recursive: true });
    await writeFile(join(root, "js/package.json"), JSON.stringify({ name: "slimbridge", version: "1.2.3" }));
    assert.equal(await readVersion(root), "1.2.3");
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});

test("readVersion fails without a version", async () => {
  const root = await mkdtemp(join(tmpdir(), "build-docs-version-"));
  try {
    await mkdir(join(root, "js"), { recursive: true });
    await writeFile(join(root, "js/package.json"), JSON.stringify({ name: "slimbridge" }));
    await assert.rejects(readVersion(root), /no version/);
  } finally {
    await rm(root, { recursive: true, force: true });
  }
});