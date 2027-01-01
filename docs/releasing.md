# Releasing

How to release a version of SlimBridge, for maintainers. The rules for version
numbers and compatibility are in
[Versioning and releases](../CONTRIBUTING.md#versioning-and-releases). Every
package is released together, with one version number.

A published version cannot be replaced. SwiftPM caches the tag, and npm, Maven
Central, and NuGet refuse a second upload of the same version. If a release is
wrong, fix it in a new version.

## What a release publishes

| Package | Tag | Workflow | Details |
| --- | --- | --- | --- |
| `SlimBridge` (Swift), and the Linux source | `v{version}` | `release-apple.yml` | [apple](../apple/README.md#releasing), [linux](../linux/README.md#building-and-testing) |
| `slimbridge` (npm) | `js-v{version}` | `release-js.yml` | [js](../js/README.md#publishing) |
| `slimbridge` and `slimbridge-processor` (Maven Central) | `maven-v{version}` | `release-android.yml` | [android](../android/README.md#publishing) |
| `SlimBridge.Core`, `SlimBridge.WebView2`, and `SlimBridge.WinUI` (NuGet) | `nuget-v{version}` | `release-nuget.yml` | [windows](../windows/README.md#publishing) |

Linux has no workflow of its own: the `v{version}` tag is its release.

## 1. Prepare the pull request

Name the branch `issue-{number}-release-{version}`, with dashes where the
version has dots, for example `issue-118-release-0-3-0`.

- [ ] Every issue of the milestone is closed or moved
- [ ] The version number fits the changes. Compare the
      [public API listings](public-api.md) with the previous tag: anything
      removed, renamed, or incompatible needs a major version
- [ ] The version is set in every source that records it:
  - `js/package.json` and `js/package-lock.json`: run
    `npm version {version} --no-git-tag-version` in `js/`
  - `android/gradle.properties` (`slimbridge.version`)
  - `windows/dotnet/Directory.Build.props` (`Version`)
  - `linux/meson.build` (`version`)
- [ ] The shim copies are rebuilt: run `npm run build:shim` in `js/`, after the
      version is set
- [ ] In [CHANGELOG.md](../CHANGELOG.md), `Unreleased` is renamed to the
      version. It says what changed for an app in each package, and how to
      migrate. Compare it with the pull requests merged since the previous tag
- [ ] If a package starts or stops supporting a protocol version, the changelog
      says so, and each package README lists the versions it supports
- [ ] For a new major version: the versions in the install instructions of the
      [guides](guides/README.md) and the READMEs are updated
- [ ] For a new major or minor version: the
      [platform minimums](../README.md#supported-platforms) still get security
      fixes. Changing one needs its own issue

The Swift package has no version in its sources.

## 2. Tag the merge commit

After the pull request is merged:

- [ ] Every workflow on the merge commit passed, including the Apple jobs. They
      can wait a long time for a macOS runner. Do not tag before they finish
- [ ] Push the four tags on that commit, **one at a time**. GitHub starts no
      workflow when more than three tags are pushed at once

```sh
version=1.0.0
commit=...   # the full SHA of the merge commit on main

for tag in "js-v$version" "maven-v$version" "nuget-v$version" "v$version"; do
  git tag -a -m "$tag" "$tag" "$commit" || break
  git push origin "refs/tags/$tag" || break
done
```

The loop stops at the first failure, because a published version cannot be
replaced. If it stops, find out why before you push anything else: check which
commit the tag points to, here (`git rev-parse "$tag^{commit}"`) and on GitHub
(`git ls-remote origin "refs/tags/$tag^{}"`). If the tag is not on GitHub, delete
the local one if there is one (`git tag -d "$tag"`). Never move or delete a tag
that is on GitHub. Then run the loop again with only the tags that are not on
GitHub yet, in the same order.

`v{version}` goes last, because SwiftPM can use it the moment it is pushed.

## 3. Publish

- [ ] Approve the publish jobs of npm and NuGet on GitHub. They wait for a
      reviewer in the `npm` and `nuget` environments. Maven Central publishes
      without approval
- [ ] All four workflows finished, and each created its GitHub Release
- [ ] If a job failed, follow the README of that package before running it
      again. For Maven Central, first check whether the deployment was
      published after all
      ([If a publish fails](../android/README.md#if-a-publish-fails))

## 4. Check the published packages

A new version can take a while to show up in a registry.

- [ ] Each package installs from its registry in an empty project outside this
      repository, with the instructions of its
      [getting-started guide](guides/README.md#getting-started)
- [ ] The first call of the guide works. Fix a guide that does not match
- [ ] The [documentation site](https://projectflora.github.io/SlimBridge/)
      shows the new version
- [ ] The milestone is closed
