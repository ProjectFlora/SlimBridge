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

## Commit style

- English, imperative mood: `Add the protocol version handshake`, `Fix ...`
- One logical change per commit; keep the diff free of unrelated changes
- Reference the issue in the commit body: `Refs #13` or `Closes #13`

## Pull requests

- One issue per PR, with `Closes #{number}` in the description
- The description carries: the linked issue, a summary of the changes, the
  platforms affected, and the test evidence (what ran and passed, and what
  could not run locally and why)
- **The maintainer does the final merge.** The contributor (human or agent)
  brings the PR to a mergeable state — CI green, review feedback handled —
  and reports; the maintainer merges.
- Do not merge, or change the CI configuration, to make checks pass.

## License

SlimBridge is Apache-2.0 (see [LICENSE](LICENSE)). By submitting a pull
request you agree that your contribution is licensed under the same terms;
Apache-2.0 §5 makes that explicit, so there is no separate CLA.
