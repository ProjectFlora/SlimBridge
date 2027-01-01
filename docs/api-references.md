# API references

The API references of every package, generated from the source documentation
comments and published on one GitHub Pages site:
[projectflora.github.io/SlimBridge](https://projectflora.github.io/SlimBridge/)
(#240). The site's landing page links to each package's reference with the
shared repository version (CONTRIBUTING.md, "Versioning and releases").

| Package | Language | Generator | Reference |
| --- | --- | --- | --- |
| `apple/` (Swift) | Swift | [DocC](https://developer.apple.com/documentation/docc), via `xcodebuild docbuild` | [/apple/](https://projectflora.github.io/SlimBridge/apple/) |
| `android/` (Kotlin) | Kotlin | [Dokka](https://kotlinlang.org/docs/dokka-gradle.html) (Dokka Gradle plugin) | [/android/](https://projectflora.github.io/SlimBridge/android/) |
| `js/` (TypeScript) | TypeScript | [TypeDoc](https://typedoc.org), via `typedoc-ts7` | [/js/](https://projectflora.github.io/SlimBridge/js/) |
| `windows/dotnet/` (C#) | C# | [DocFX](https://dotnet.github.io/docfx/) | [/windows/](https://projectflora.github.io/SlimBridge/windows/) |
| `linux/` (C) | C | [gi-docgen](https://gnome.pages.gitlab.gnome.org/gi-docgen/), reads the meson introspection data | [/linux/](https://projectflora.github.io/SlimBridge/linux/) |

The JS generator deserves a note: the `js` package is on TypeScript 7, which
official TypeDoc does not support yet (TypeStrong/typedoc#3098). `typedoc-ts7`
is the maintained compatibility fork for TypeScript 7.1; it is a devDependency
that never ships in the package, and the switch back to official TypeDoc
happens once TypeDoc supports TypeScript 7. Its minimatch 10 dependency sits
inside the GHSA-g3hv-75wg-m249 advisory range with no fixed release below
minimatch 11 (which breaks the fork's API usage); the dependency is
build-time only and never part of the published package.

## The pipeline

`.github/workflows/docs.yml` builds the five references:

- **On pull requests**, the same five jobs run, and an assemble job downloads
  their output, runs `scripts/build-docs-site.mjs` (which validates that all
  five references are present with a usable entry point and generates the
  landing page), and uploads the assembled site without deploying: a change
  that breaks a generator or the assembly fails the PR.
- **On pushes to `main`**, a deploy job publishes that assembled site to
  GitHub Pages. Publishing from `main` keeps the site current; a release tags
  a `main` commit, so the references at release time are built from it.
  Versioned snapshots per release are a possible later addition (Actions
  deploys replace the whole site, so per-version history needs more machinery).

Both triggers are path-filtered: the workflow runs only when a change could
affect the references or the site — the five package directories, the site
assembler and its test, and the workflow itself. A push to `main` that touches
none of those paths cannot change the site's content, so it skips the rebuild.

Each reference keeps its generator's own output layout; the site only adds the
landing page. The DocC reference is the exception: its root `index.html` is an
SPA shell whose asset URLs ignore the hosting base path, so the workflow
replaces it with a static landing page that links to both Swift modules.

The Apple reference is uploaded as a tar archive: DocC names topic directories
and data files after Swift symbols that contain characters GitHub artifact
uploads reject (such as ':'), and a tar archive preserves the generated paths.
The assemble job extracts the archive and verifies that the site serves a
colon-named topic together with the data file its client fetches for it. The
assembled site carries those same colon-named paths, so the assemble job
archives it as a tar for its upload too; the deploy job extracts the archive
before publishing. `upload-pages-artifact` packs the site directory into its
own artifact, so the published site keeps every generated path.

The DocFX landing page (`windows/dotnet/index.md`) links to the generated
`api/toc.html`, which DocFX reports as an `InvalidFileLink` warning: the link
target is generated, not a source file, and the link works in the output. The
warning is expected; the workflow does not treat DocFX warnings as errors.

## Where the pieces live

| Piece | Path |
| --- | --- |
| The workflow | [.github/workflows/docs.yml](../.github/workflows/docs.yml) |
| TypeDoc configuration | [js/typedoc.json](../js/typedoc.json), `npm run docs` in `js/` |
| Dokka configuration | [android/slimbridge/build.gradle.kts](../android/slimbridge/build.gradle.kts), `:slimbridge:dokkaGeneratePublicationHtml` in `android/` |
| DocFX configuration | [windows/dotnet/docfx.json](../windows/dotnet/docfx.json) |
| gi-docgen configuration | [linux/gi-docgen.toml](../linux/gi-docgen.toml) |
| The Linux container script | [linux/ci/build-docs.sh](../linux/ci/build-docs.sh) |
| The site assembler | [scripts/build-docs-site.mjs](../scripts/build-docs-site.mjs) |
| The link from the Swift Package Index to the DocC reference | [.spi.yml](../.spi.yml) |

The DocC reference needs no configuration of its own: `xcodebuild docbuild`
reads the documentation comments of the Swift sources. The gi-docgen version
is pinned in `linux/ci/build-docs.sh`, and the DocFX version in the workflow.