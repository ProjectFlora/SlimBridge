// Tests for scripts/build-docs-site.mjs, the API reference site assembler
// (#240). Run with:
//   node --test scripts/test_build_docs_site.mjs
//
// The contract: the site assembles only when all five references are staged
// with an entry point, and the landing page links all five with the shared
// version.

import test from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, mkdir, readFile, rm, writeFile } from "node:fs/promises";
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