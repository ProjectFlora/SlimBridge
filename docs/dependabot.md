# Dependabot schedule

SlimBridge updates its pinned dependencies with Dependabot
(`.github/dependabot.yml`). Every ecosystem checks once a week, but each one
checks on its **own weekday at a fixed time**, so update PRs do not arrive all
at once and trigger overlapping CI runs.

## Schedule

All times are `Etc/UTC`. The times avoid the scheduled CodeQL run
(`cron: '27 4 * * 1'` in `.github/workflows/codeql.yml`, Monday 04:27 UTC,
which includes a macOS build), and Monday is left free of Dependabot checks
altogether.

| Ecosystem | Directory | Day | Time (UTC) | Why this day |
| --- | --- | --- | --- | --- |
| github-actions | `/` | Tuesday | 06:00 | Most expensive: its PRs touch `.github/workflows/ci-platform.yml` and the `ci-*.yml` path triggers, so every platform workflow runs, including the macOS jobs in `ci-apple.yml` and `ci-conformance.yml` |
| npm | `/js` | Wednesday | 06:00 | Also expensive: `js/**` starts every platform workflow, including macOS |
| gradle | `/android` | Thursday | 06:00 | `android/**` starts the Android and conformance jobs |
| pip | `/conformance/tools` | Friday | 06:00 | Lightweight dev tooling |
| pip | `/spec/tools` | Saturday | 06:00 | Lightweight dev tooling; separated from the other pip directory |

Before this stagger (issue #162), no `day`, `time`, or `timezone` was set, so
Dependabot assigned a random run time to every ecosystem. On December 15 four
update PRs arrived within a minute; together with a `main` push they started
19 macOS jobs in about two minutes, and one Apple build waited nearly 38
minutes in the queue.

## Ignored dependencies

| Ecosystem | Dependency | Why | Removed by |
| --- | --- | --- | --- |
| gradle | `org.jetbrains.kotlin:abi-tools` | Kept on the Kotlin version of the build's compiler, which AGP brings in (KGP 2.2.10 with AGP 9.5.3). 2.5.0 moved its API to other packages, and the API listing task failed ([#343](https://github.com/ProjectFlora/SlimBridge/pull/343)) | [#345](https://github.com/ProjectFlora/SlimBridge/issues/345) |
| gradle | `dev.zacsweers.kctfork:*` | Releases after 0.11.1 bundle Kotlin metadata that the 2.2.10 compiler cannot read | [#345](https://github.com/ProjectFlora/SlimBridge/issues/345) |

Both entries are temporary. AGP is not ignored, so Dependabot still opens
the AGP 9.6 update; #345 moves the build to AGP 9.6 and its Kotlin 2.5,
updates both tools, and removes these entries.

## What the schedule does not change

- **Directories and grouping**: the same five update entries and the same
  `groups` as before
- **Frequency**: still `weekly` for every ecosystem
- **Security updates**: Dependabot security updates are alert-driven and run
  whenever a vulnerability is detected, regardless of `schedule`. The
  schedule only controls version updates

## Validating the configuration

There is no Dependabot CLI, so validate changes by parsing the file and
checking the schedule fields (from the repository root):

```sh
ruby -ryaml -e 'YAML.load_file(".github/dependabot.yml"); puts "YAML ok"'

ruby -ryaml -e '
config = YAML.load_file(".github/dependabot.yml")
days = []
config.fetch("updates").each do |entry|
  schedule = entry.fetch("schedule")
  abort "#{entry}: not weekly" unless schedule["interval"] == "weekly"
  abort "#{entry}: missing day" unless (day = schedule["day"]) =~ /\A(monday|tuesday|wednesday|thursday|friday|saturday|sunday)\z/
  abort "#{entry}: bad time" unless schedule["time"] =~ /\A([01]\d|2[0-3]):[0-5]\d\z/
  abort "#{entry}: bad timezone" unless schedule["timezone"] == "Etc/UTC"
  days << day
end
abort "duplicate day: #{days.inspect}" unless days.uniq == days
puts "schedule ok: #{days.join(", ")}"
'
```

GitHub also reports configuration errors on the repository's
**Settings → Code security and analysis → Dependabot** page (or as a check on
the PR that changes the file); look there after editing.

## Comparing queue times after the next weekly cycle

After the first full week with the stagger (Tuesday through Saturday), compare
the macOS queue waits of the Dependabot-triggered runs against the December 15
burst. Measure **per job**, not per run: run-level timestamps report no wait
for these runs (in the baseline run below, `created_at` and `run_started_at`
are the same second) because the wait happens when individual jobs wait for a
runner:

1. List recent runs of the macOS-heavy workflows and their branches:

   ```sh
   gh run list --repo ProjectFlora/SlimBridge --workflow "CI - apple" --limit 30 \
     --json databaseId,headBranch,event
   ```

   `CI - conformance` also runs a macOS job (`apple-macos`); list it the same
   way with `--workflow "CI - conformance"`.

2. For each run of interest, list its macOS jobs and compute the wait as
   `started_at - created_at` per job:

   ```sh
   gh api --paginate "repos/ProjectFlora/SlimBridge/actions/runs/{run-id}/jobs?per_page=100" \
     --jq '.jobs[] | select(.name | test("apple|macos"; "i"))
           | {name, created_at, started_at}'
   ```

3. Compare the jobs of the runs whose `headBranch` starts with `dependabot/`
   from this week (one per weekday) with the December 15 burst. Baseline: run
   [49529523261](https://github.com/ProjectFlora/SlimBridge/actions/runs/49529523261)
   waited `37m 55s` on `apple / apple` (created `11:28:14Z`, started
   `12:06:09Z`) and `4m 50s` on `apple-minimum / apple`. With one Dependabot
   entry per day, each run should queue alone instead of competing with three
   other bursts and a `main` push.

If macOS queues are still long with a single Dependabot PR per day, the cause
is runner availability rather than the stagger; consider it then, not before.
