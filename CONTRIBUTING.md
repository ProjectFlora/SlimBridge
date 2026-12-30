# Contributing to SlimBridge

Thanks for your interest in SlimBridge! This guide covers the repository's
conventions. If you (or an agent you use) work on an issue, also read the
agent workflow docs, which this guide defers to for the process:

- [docs/agent-workflows/issue-to-pr.md](docs/agent-workflows/issue-to-pr.md) — the issue → PR workflow (entry point)
- [docs/agent-workflows/common-rules.md](docs/agent-workflows/common-rules.md) — the rules that apply to every phase
- [scripts/agent-precheck.sh](scripts/agent-precheck.sh) — the precheck for scheduled runs

## Language policy

- All GitHub content is written in **English**: issue and PR comments, PR
  titles and descriptions, review replies, commit messages, and branch names.
- Issues and comments may be read in any language; answers on GitHub are
  still posted in English. When referring to Japanese (or other non-English)
  domain terms or UI labels, keep the original text (e.g. the `「保存」` button)
  so it can be matched against the issue and the code.
- User-facing text in the code is not translated unless an issue asks for it.

## Branch naming

Name branches after the issue they implement:

```
issue-{number}-{short-description}        # e.g. issue-13-swift-core-wkwebview
```

The base branch is `main`. Never push directly to `main`, and never
force-push.

## Development flow

This repository follows **GitHub Flow**: ordinary work starts from the
latest `main` on a short-lived branch (named as above), and lands on `main`
through a pull request. Review and the required CI checks are part of the
merge path (see [Pull requests](#pull-requests)).

### Branch lifetime

A branch lives from its creation until its pull request merges or closes:

- When the PR **merges**, delete the branch. GitHub's "Delete branch" button
  does this at merge time.
- When the PR **closes unmerged**, delete the branch.
- When the work is **abandoned**, delete the branch.

Do not leave stale branches around: they clutter the branch list and invite
reuse of names a later issue expects.

The branch is the **shared unit of work** — it carries the commits between
machines, between people, and between agent runs.

### Worktrees

A `git worktree` is a **local checkout convenience**, not a unit of
collaboration: it is a second directory that checks out a branch, so several
branches can be on disk at once. A worktree says nothing about the branch
model:

- Reuse the existing worktree that already has the branch you need checked
  out; create another one only when you need a second branch on disk at the
  same time.
- A resumed (or stalled) agent run continues on its existing
  `issue-{number}-*` branch instead of starting a new one.

## Commit style

- English, imperative mood: `Add the protocol version handshake`, `Fix ...`
- One logical change per commit; keep the diff free of unrelated changes
- Reference the issue in the commit body: `Refs #13` or `Closes #13`

## Code style

Each language gets the style its ecosystem already uses; one style for every
language is not a goal. Brace placement alone differs by ecosystem (Swift,
Kotlin, and TypeScript put `{` at the end of the line, and C# puts it on its
own line), and forcing one style would fight each ecosystem's tools. Choose
each language's style in this order:

1. **The language's official style or standard tool default**, if it has one.
2. **Otherwise, the style of the framework the code is built on.**
3. **Otherwise, a style chosen for this repository.**

The root [.editorconfig](.editorconfig) encodes the result — the indentation
per language, plus final newline, charset, and trailing whitespace — and
editors pick it up automatically. It does not check ecosystem conventions such
as brace placement.

| Language | Style | Indentation | Rule |
| --- | --- | --- | --- |
| Swift | Xcode defaults | 4 spaces | 1 (Xcode; `swift-format` defaults to 2, but contributors use Xcode) |
| Kotlin | Kotlin coding conventions / Android Kotlin style | 4 spaces | 1 |
| C# | .NET conventions (Allman braces) | 4 spaces | 1 |
| Python | PEP 8 | 4 spaces | 1 |
| C (`linux/`) | GLib/GTK coding style | 2 spaces | 2: the adapter is a GObject library. WebKitGTK's public C headers use the GTK style too. Its C++ implementation uses the WebKit style, which does not apply to C |
| TypeScript / JavaScript | Current style | 2 spaces | 3 |
| Shell, YAML, JSON, XML / `.csproj` | Current style | 2 spaces | 3 |
| `project.pbxproj` | Written by Xcode | tabs | Generated, never hand-formatted |

## Documentation comments

Every package's public API carries documentation comments: the API reference
(docs/api-references.md) is generated from them, and each package's CI fails
when a public declaration has none. The rule covers what an app sees: the
committed listings of [docs/public-api.md](docs/public-api.md) say what the
public API is, and these checks say it is documented. Internal code needs no
comment by this rule. A declaration the compiler synthesizes has no place to
carry one and is exempt; a conformance you write yourself is a declaration,
and it needs a comment like any other.

| Package | Check | Runs in |
| --- | --- | --- |
| `slimbridge` (npm) | TypeDoc's `notDocumented` validation, with its warnings as errors: `npm run check:docs` | the js job |
| `SlimBridge` (Swift, with its macros) | `scripts/doc_comments.py` over the package's symbol graph | the `apple` job on the latest supported Xcode |
| `slimbridge` (Maven) | Dokka's `reportUndocumented`, with `failOnWarning` under `SLIMBRIDGE_DOKKA_STRICT` | the android job |
| `SlimBridge.Core`, `SlimBridge.WebView2` (NuGet) | the compiler's CS1591 as an error (`GenerateDocumentationFile` with `TreatWarningsAsErrors`) | every `dotnet build` |
| `slimbridge` (Linux) | `gi-docgen check` on the build's GIR, with the `check_ignore` exemptions of `linux/gi-docgen.toml` | the linux job, in `linux/ci/build-and-test.sh` |

## Pull requests

- One issue per PR, with `Closes #{number}` in the description
- The description carries: the linked issue, a summary of the changes, the
  platforms affected, and the test evidence (what ran and passed, and what
  could not run locally and why)
- **The maintainer does the final merge.** The contributor (human or agent)
  brings the PR to a mergeable state — CI green, review feedback handled —
  and reports; the maintainer merges.
- Do not merge, or change the CI configuration, to make checks pass.

## Versioning and releases

From 0.3.0 on, every package of this repository is released together, with
one version number. Before that, each package had its own version (the JS
package reached `js-v0.1.2`, the Swift package `v0.2.0`); 0.3.0 is the first
number above both.

- **One version for every package.** Each release publishes every released
  package with the same version, including a package with no changes since
  the previous release. A package that is not released yet joins at the
  version of the release that first publishes it.
- **Pre-1.0 semantics.** Until 1.0, a minor version (0.3.0 → 0.4.0) may make
  breaking changes to the protocol or any package's API; a patch version
  (0.3.0 → 0.3.1) does not. This applies to every package. The protocol
  version is a separate number (see
  [Protocol versions and package versions](spec/protocol.md#132-protocol-versions-and-package-versions)).
- **From 1.0**, the rules in [Compatibility from 1.0](#compatibility-from-10)
  apply.
- **Tags keep their per-package prefixes.** Each package's release workflow
  triggers on its own tag, and SwiftPM resolves only `v{version}` (or a bare
  version). Linux is the exception: it has no workflow of its own and ships
  as source in the shared `v{version}` tag. A release therefore puts all of
  its tags on the same commit:

  | Package | Tag | Release procedure |
  | --- | --- | --- |
  | `SlimBridge` (Swift) | `v{version}` | [apple/README.md](apple/README.md#releasing) |
  | `slimbridge` (npm) | `js-v{version}` | [js/README.md](js/README.md#publishing) |
  | `slimbridge`, `slimbridge-processor` (Maven) | `maven-v{version}` | [android/README.md](android/README.md#publishing) |
  | `SlimBridge.Core`, `SlimBridge.WebView2` (NuGet) | `nuget-v{version}` | [windows/README.md](windows/README.md#publishing) |
  | `slimbridge` (Linux) | none of its own: it ships as source in `v{version}` | No registry: build it per [linux/README.md](linux/README.md#building-and-testing) |

  Later packages add their own prefix on that same commit, and a row
  here.
- **Milestones carry the version they release**, for example
  "M4: Android (v0.4.0)".

To release a version:

1. Merge one pull request that bumps the version in every package source
   that records it (today the JS, Android, Windows, and Linux packages: see
   [js/README.md](js/README.md#publishing),
   [android/README.md](android/README.md#publishing),
   [windows/README.md](windows/README.md#publishing), and
   `linux/meson.build`; the Swift package has no version in its sources).
   Name its branch `issue-{number}-release-{version}`,
   with dashes where the version has dots (for example
   `issue-118-release-0-3-0`), following the convention above.
2. Tag that merge commit on `main` once per package, with the same version
   (for example `v0.3.0` and `js-v0.3.0`), and push each tag separately
   (`git push origin v0.3.0`, then `git push origin js-v0.3.0`). GitHub
   Actions creates no push event when more than three tags are pushed at
   once, so a combined push of every package's tag could leave the release
   workflows unstarted.
3. Each tag starts its package's release workflow, which checks, publishes,
   and creates that package's GitHub Release. The package READMEs linked in
   the table above describe what each workflow does and needs.

### Compatibility from 1.0

From 1.0 on, removing or renaming public API, or changing its behavior
incompatibly, needs a major version. A minor version may add API.

| Package | Promise within a major version |
| --- | --- |
| Maven, NuGet | Source and binary: an app compiled against an earlier version also runs with a later one |
| Swift, npm, Linux | Source only: recompile (or rebundle) the app with the new version |

- **New diagnostic kinds and new error reasons may arrive in a minor
  version.** Apps that switch over them need a default branch (`default` in
  Swift, C#, C, and TypeScript, `else` in Kotlin).
- **Not covered:** `@_spi`, internal, and test-only API.
- Public API is what the committed listings contain. CI fails when a listing
  and the code differ, so a pull request that changes public API updates the
  listing too: see [docs/public-api.md](docs/public-api.md).

What the freeze covers, and why the API looks the way it does, is recorded in
[docs/api-review-1.0.md](docs/api-review-1.0.md).

## License

SlimBridge is Apache-2.0 (see [LICENSE](LICENSE)). By submitting a pull
request you agree that your contribution is licensed under the same terms;
Apache-2.0 §5 makes that explicit, so there is no separate CLA.
