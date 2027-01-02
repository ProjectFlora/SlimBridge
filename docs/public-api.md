# Public API listings

Every package has a committed listing of its public API. CI compares the
listing with the code, and fails when they differ. A change to public API, an
addition included, is therefore always visible as a diff of a listing in the
pull request. What may change in which version is defined in
[CONTRIBUTING.md](../CONTRIBUTING.md#compatibility-from-10).

| Package | Listing | Checked by | Update it with |
| --- | --- | --- | --- |
| `slimbridge` (npm) | `js/api/slimbridge.api.txt` | `npm run check:api`, in the js job | `npm run build && npm run build:api`, in `js/` |
| `slimbridge`, `slimbridge-processor` (Maven) | `android/*/api/*.api` | `./gradlew checkApiListing`, part of `./gradlew build` | `./gradlew updateApiListing`, in `android/` |
| `SlimBridge.Core`, `SlimBridge.WebView2`, `SlimBridge.WinUI` (NuGet) | `windows/dotnet/src/*/PublicAPI.Shipped.txt` | every `dotnet build` (errors `RS0016` and `RS0017`) | Edit the file: the error message contains the line to add or remove |
| `SlimBridge` (Swift, with its macros) | `apple/api/slimbridge.api.txt` | the `apple` job on the latest supported Xcode | The CI artifact (below) |
| `slimbridge` (Linux) | `linux/api/slimbridge.api.txt` | `linux/ci/build-and-test.sh`, for both WebKitGTK APIs | The CI artifact (below) |
| Native C++ for Windows (in progress, not released yet) | `windows/cpp/api/slimbridge.api.txt` | the `cpp-format` job in `ci-windows.yml` | The command below, on any OS |

## Changing public API

1. Make the change, and update the listing in the same commit.
2. Read the diff of the listing. It must contain the change you meant to make,
   and nothing else.
3. Name the change in the pull request description, and say whether it is
   breaking.

A failing check on a change that was not meant to touch public API means that
something became public by accident. Make it internal instead of updating the
listing.

### Swift and Linux: the listing from CI

These two listings need a Mac with the latest supported Xcode, or a Linux
build. Without one, push the change: when the check fails, the job prints the
difference and uploads the current listing as the artifact `api-listing-apple`
or `api-listing-linux`. Download it, review it, and commit it over the old one:

```sh
gh run download <run-id> --name api-listing-apple --dir <empty directory>
```

With a local build, `scripts/api_listing.py` writes the file directly. The
commands are in `.github/workflows/ci-platform.yml` (Swift) and
`linux/ci/build-and-test.sh` (Linux); add `--update` to them.

### C++: the listing from the headers

The listing is read from the text of the headers in `windows/cpp/include/`, so
it needs Python and no compiler. From the repository root:

```sh
python3 scripts/api_listing.py cpp windows/cpp/api/slimbridge.api.txt --include windows/cpp/include --update
```

Without `--update`, the command checks the listing. It leaves out private
members and the namespace `Detail`, which is internal, and fails on a
declaration it cannot read.

### .NET: one listing

The analyzer supports two files, for shipped and unshipped API. This
repository keeps the whole API in `PublicAPI.Shipped.txt`, and leaves
`PublicAPI.Unshipped.txt` empty, so that a release needs no extra step.

## What the listings do not show

A listing holds declarations, not behavior, and each tool leaves something out.
Review these by hand:

- **Behavior**: defaults, limits, and which error or diagnostic is reported
- **Kotlin**: the listing is the JVM ABI. It does not show nullability,
  parameter names, or the values of constants
- **.NET**: the listing does not show whether a class is `sealed`
- **npm**: the listing reads an installed copy of the package. A `// Uses:`
  line above a declaration says which types its names refer to. The `SlimBridge`
  page global, its members, and those of `SlimBridge.bridge` are listed with
  their kind and what a page may do to them; the signatures are those of the
  package exports with the same name, and of the `Bridge` type. The command line
  of `slimbridge-generate` is listed as its usage text
- **Linux**: function-like macros of the public header, such as the type casts,
  are not part of the GIR
- **C++**: the listing keeps the order of the headers, because the order of
  enumerators and of the members of a struct is API, so moving a declaration
  shows up as a change. It does not show the members the compiler adds by
  itself, the bodies of inline functions, or which headers a header includes
- **Generated code** (the Swift macros, the annotation processor, and
  `slimbridge-generate`): the golden tests of each generator cover it
