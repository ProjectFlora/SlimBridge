# Documentation

SlimBridge is an independent project by ProjectFlora.

| Document | Contents |
| --- | --- |
| [agent-workflows/issue-to-pr.md](agent-workflows/issue-to-pr.md) | Entry point for the agent-driven issue → PR workflow: execution modes, phases, and how scheduled runs choose work |
| [agent-workflows/common-rules.md](agent-workflows/common-rules.md) | The rules that apply to every phase: post markers, verification, and prohibited actions |
| [agent-workflows/phase-plan.md](agent-workflows/phase-plan.md) | Plan phase (steps 1–2): understand the issue, post the plan |
| [agent-workflows/phase-implement.md](agent-workflows/phase-implement.md) | Implement phase (steps 3–5): implement, self-review, open the PR |
| [agent-workflows/phase-pr.md](agent-workflows/phase-pr.md) | PR phase (steps 6–7): handle CI and reviews, final report |
| [api-references.md](api-references.md) | The API reference pipeline: one generator per package, the GitHub Pages site, PR CI, and where each piece lives |
| [api-review-1.0.md](api-review-1.0.md) | The API review for 1.0: what changed, what was kept on purpose, and what must land before the freeze is complete |
| [public-api.md](public-api.md) | The committed public API listings: how CI checks them, and how to update them |
| [releasing.md](releasing.md) | The release process for maintainers: the checklist from the version bump to checking the published packages |
| [ci-runner-retry.md](ci-runner-retry.md) | How to read CI runs that failed only because GitHub never assigned a macOS runner, the automatic retry rule, and its review date |
| [ci-swift-codeql-profiling.md](ci-swift-codeql-profiling.md) | Measurements of the Swift CodeQL CI build: phase timings, with/without CodeQL comparison, and the optimization decisions (#161) |
| [coverage.md](coverage.md) | Coverage reporting: Codecov as the standard PR report, the changed-line table fallback, per-platform flags, missing-report handling, and onboarding an adapter |
| [dependabot.md](dependabot.md) | The weekly Dependabot update schedule, how to validate it, and how to compare CI queue times |
| [guides/README.md](guides/README.md) | The user guides: getting started on each platform, and the bridge's features across platforms |
| [test-analytics.md](test-analytics.md) | Codecov Test Analytics: which CI suite uploads test results, tokenless-upload behavior, and where to find the results |
| [threat-model.md](threat-model.md) | The threat model: what the bridge protects and from whom, what the app must do, the fuzz tests, and the record of the security review |
| [../CHANGELOG.md](../CHANGELOG.md) | What changed for an app in each release, per package |
| [../SECURITY.md](../SECURITY.md) | How to report a vulnerability, and which versions get fixes |
| [../CONTRIBUTING.md](../CONTRIBUTING.md) | Conventions for humans and agents: branches, commits, PR rules |

The workflow docs are adapted from [ProjectFlora/NativeOIDC](https://github.com/ProjectFlora/NativeOIDC)
and carry no NativeOIDC-specific content: they reference only `gh` commands
and this repository's labels.
