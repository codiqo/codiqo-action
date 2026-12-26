# Codiqo Analyze

Measure the engineering effort behind your commits. For every commit that has not been analysed
yet, this action builds the project as it was at that commit, resolves the call graph of the code
that changed, and submits the result to [Codiqo](https://codiqo.io).

Because it replays each commit's own build, the analysis reflects what the change actually touched
rather than a count of diff lines.

## Quick start

Add your API key as a secret named `CODIQO_API_KEY` — a repository secret, or an organization secret
granted to this repository — then add `.github/workflows/codiqo.yml`:

```yaml
name: Codiqo

on:
  push:
    branches: [main]              # your default branch
  schedule:
    - cron: '23 4,16 * * *'       # a safety run; give each repository its own minute
  workflow_dispatch:

permissions:
  contents: read

concurrency:
  group: codiqo
  cancel-in-progress: false

jobs:
  analyze:
    runs-on: ubuntu-latest
    timeout-minutes: 360
    steps:
      - uses: actions/checkout@v7
        with:
          fetch-depth: 0          # required, see Requirements

      - uses: codiqo/codiqo-action@main
        with:
          api-key: ${{ secrets.CODIQO_API_KEY }}
          java-version: '21'      # 21 or newer, and able to build your project
          # One Maven thread per runner core for the per-commit build. Lower it, or remove it to build
          # serially, if a commit dies with exit 137: each concurrently built module may fork a test JVM.
          maven-parallelism: '1C'
```

The action is incremental: commits already scored are skipped, so each push analyses what it
brought and the schedule picks up anything a push run missed. The rest of the workflow is
deliberate:

- **Pushes to the default branch, not `pull_request`.** A pull request run checks out GitHub's
  temporary merge commit, which never lands on a branch, and a pull request from a fork receives no
  secrets.
- **One run at a time.** `cancel-in-progress: false` lets a running analysis finish and queues the
  next one behind it, rather than killing an hour of build work or having two runs build and
  review the same pending commits.
- **A schedule off the hour.** Many repositories starting at minute 0 queue together on the
  review's rate limit, and minute 0 is also when GitHub's schedules are busiest.

Before the first scheduled run, prove the wiring once with
[`examples/codiqo-first-run.yml`](examples/codiqo-first-run.yml): two commits and no tests. Each
analysis should then show a non-zero caller count in Codiqo; zero means the language server never
built a Java model (see Troubleshooting).

## Requirements

- **A Maven or Gradle project.** Maven is the default; set `build-tool: gradle` for a Gradle
  build, and read the Gradle section below first — it has no time machine.
- **A Linux runner.** The status heartbeat reads `/proc` and the per-commit deadline uses GNU
  `timeout`. Other platforms degrade rather than fail, but are untested.
- **Full git history** — `fetch-depth: 0`. Codiqo walks history to find commits needing analysis
  and skips any commit whose parent is missing locally, so a shallow clone yields a run that
  succeeds having analysed nothing. The action refuses to start on a shallow or partially-cloned
  repository; set `require-full-history: false` if you accept that consequence.
- **A JDK that can build your project, Java 21 or newer.** codiqo's test agent and Maven extensions
  run inside each commit's build, so it cannot be older. Set `java-version` accordingly, or `''` to
  manage the JDK yourself. Under `build-tool: gradle` the same JDK runs every analysed commit's own
  wrapper when it is Java 25 or newer and that commit's Gradle supports it; see the Gradle section.
- **Java 25 for codiqo.** Both plugins, the analysis and the Eclipse JDT language server (jdt.ls
  1.62.0 and later, the plugin's default) need Java 25 or newer. The action installs it beside your
  build's JDK (`jdtls-java-version`, default `25`). When your build's JDK is older, Maven and Gradle
  start on that Java 25 JDK, and your project keeps building on its own JDK, `java-version` on GitHub
  or the job image's on GitLab: Maven forks each commit's build on it, and Gradle finds it as a
  toolchain installation. `jdtls-java-home` names one the runner already has.
- **Time.** Each commit runs a full `clean verify`. Give the job a generous `timeout-minutes`, cap
  the first run with `max-commits-per-run`, and consider `ignore-coverage: true` while trialling
  (under Gradle, pair it with `gradle-tasks: ''` — see the Gradle section).
- **Memory.** The analysis JVM, the language server and the forked build run side by side. Unless
  `maven-opts` or the job's `MAVEN_OPTS` sets a heap limit, the action caps each at half the
  runner's memory (`-XX:MaxRAMPercentage=50`), which is what the largest projects analysed so far
  needed. GitHub's standard runner for private repositories is smaller than the one public
  repositories get, so a large reactor may need a larger or self-hosted runner; exit 137 on a
  commit is the usual sign. Under Maven with `review` on, the language server also stays up
  through the commit's test run, beside the test JVMs, so the review can ask it about the code
  while the tests run: allow about 1.5 GB more than the build and its tests need on their own.

## Rolling out across an organization

Everything above is per repository. For a team adding many repositories at once:

- **One organization secret.** Add `CODIQO_API_KEY` once under the organization's Actions secrets
  and grant it to the repositories you analyse. A repository it is not granted to receives an empty
  value, and the action stops at its first step saying so.
- **Allow the actions it uses.** If your organization restricts which actions may run, allow
  `codiqo/codiqo-action` and the actions it calls: `actions/setup-java`, `actions/cache` and
  `actions/upload-artifact`, plus `actions/checkout` from the workflow itself (and
  `actions/setup-node` if a self-hosted runner lacks the `npm` the review needs).
- **Offer the workflow from your own organization.** Copy [`starter-workflow/codiqo.yml`](starter-workflow/codiqo.yml)
  and [`codiqo.properties.json`](starter-workflow/codiqo.properties.json) into your organization's
  `.github` repository under `workflow-templates/`, and every Maven repository offers Codiqo under
  **Actions → New workflow**.
- **Stagger the schedules.** Give each repository its own cron minute and hour, so their safety runs
  do not queue together on the review's rate limit.
- **Start small.** A repository's first run backfills `commit-window` (three months by default) with
  one paid review per commit. Prove the wiring on one repository first, then add the rest a few at a
  time, with `commit-window: 1m` where three months of history is not worth reviewing.
- **Pin the ref your policy requires.** See [Versioning](#versioning): `@main` moves with every
  push to this repository; an organization that requires pinned actions uses `@<sha>`.

## GitLab CI

The same analysis runs on GitLab CI from `gitlab/codiqo.yml`, a template generated from this action's
`action.yml`: it takes every input of the action under the same name and default, and its job runs the
action's own scripts. Add your API key as a **masked** CI/CD variable named `CODIQO_API_KEY` (Settings >
CI/CD > Variables), then include the template in `.gitlab-ci.yml`:

```yaml
include:
  - remote: https://raw.githubusercontent.com/codiqo/codiqo-action/main/gitlab/codiqo.yml
    inputs:
      action-ref: main            # the ref in the URL above; the job downloads the scripts at this ref
      image: eclipse-temurin:25-jdk   # a JDK that builds your project, 21 or newer
      # any input of the action, for example:
      # maven-parallelism: 1C
```

That adds one job, `codiqo-analyze`, which does on GitLab what the action does on GitHub:

- **It indexes the history and analyses every pending commit**, oldest first, each under its own deadline,
  so a push of five commits scores five, and a run that a failure stopped is picked up by the next one.
  Running `submit-commit-analysis` for `$CI_COMMIT_SHA` alone scores only the tip of each push and never
  backfills.
- **It runs for pushes to the default branch, schedules, manual runs and API triggers**, never for merge
  request pipelines or tags, whose commits are not the history being measured. Add a pipeline schedule
  (CI/CD > Schedules) as the safety run for anything a push run missed, at a minute of its own.
- **One job at a time per project** (`resource_group: codiqo-analyze`), so two pipelines never build and
  review the same pending commits.
- **Full history** (`GIT_DEPTH: "0"`): GitLab fetches 20 commits by default, and a commit whose parent is
  missing is not analysed.
- **Pinned tools**: Maven `maven-version`, OpenCode `opencode-version` and, when the image has no npm, a
  SHA-256-checked Node.js `node-version` for its installer. A slim JDK image is enough: `git`, `python3`,
  `curl`, `tar` and `gzip` are installed with the image's package manager when missing.
- **Cached and kept**: the Maven repository, the language-server download and the installed tools are
  cached under `.codiqo/cache/`; the per-commit logs are the job's artifact (`.codiqo/logs/`, redacted first,
  kept `log-retention-days`), with the run summary in `summary.md` and printed at the end of the log.

Inputs the template adds: `stage`, `image`, `job-timeout` (default `6h`, at most the runner's limit),
`action-ref`, `action-archive-url` (a mirror of the scripts for a runner without access to GitHub),
`node-version` and `log-retention-days`. Secrets never go in inputs: `CODIQO_API_KEY` is a masked variable,
and a `settings.xml` with credentials is a **File** variable named `CODIQO_IN_SETTINGS_XML` (a masked
variable must be a single line). Any other input can also be set as a CI/CD variable under the name the
job uses for it (`CODIQO_IN_…`, listed in the template), which wins over the input. The job is a normal
GitLab job, so extending it works as usual, for example with a `before_script` that trusts a corporate CA.

## Gradle

Set `build-tool: gradle`. The action then applies the Codiqo Gradle plugin through a generated
init script, so none of your build files change, and runs `gradle-tasks` (default `test`) followed
by `codiqoSubmitAnalysis` for each pending commit.

Four differences from the Maven path are worth knowing before you enable it.

**The workspace is checked out per commit.** The Maven goal clones the repository itself and builds
each commit in a temporary tree. A Gradle build reads its entire model at startup, so it cannot
re-target itself at another commit from inside a task — the action checks out each commit in the
workspace instead and restores the original **ref** afterwards, including on failure. It does not
restore file *content*: the checkout is `--force`, so uncommitted changes to tracked files would be
overwritten. The action refuses to start when it finds any, rather than destroying them, so run this
action before the steps that modify the checkout, and do not run other steps concurrently with it.

**Tests are on the action's command line, not inside a fork.** `ignore-coverage: true` therefore
does not skip them the way it does on Maven; it only drops jacoco and the coverage analysis. To skip
tests under Gradle, set `gradle-tasks` to something cheaper (`classes`) or to `''`.

**Gradle 9.1 or newer.** Each commit runs its own `./gradlew`, whose daemon loads the codiqo Gradle
plugin, which needs Java 25, and a Gradle release refuses a JDK newer than it knows about: Gradle
8.14.1 fails on JDK 25 with "Unsupported class file major version 69". Gradle 9.1 is the first release
that runs on Java 25, so a commit that pins an older Gradle cannot be analysed: the action skips it
with a warning, neither failing the run nor halting the project, and it stays unanalysed. A repository
whose current commit pins such a Gradle cannot be indexed, and the run fails with that reason. When
the build JDK is outside what a commit's Gradle and the plugin both run on (older than Java 25, or
newer than that Gradle supports), that Gradle runs on the newest installed JDK in that range, found
through the `JAVA_HOME_<version>_<arch>` variables that GitHub's runner images and
`actions/setup-java` set, or the language server's JDK. The build JDK stays a toolchain installation,
so the code still compiles and tests on the JDK its toolchain asks for, and stays the analysis JDK
when it is Java 25 or newer. When Gradle moves up to Java 25, a project that declares no toolchain is
given the build JDK's release as its toolchain, so it still compiles and tests on the build JDK rather
than on the one Gradle runs on; a build script that sets its source compatibility from the JVM running
Gradle (`JavaVersion.current()`) needs a toolchain of its own, and an Android module builds on Java 25.
A project with daemon JVM criteria (`gradle/gradle-daemon-jvm.properties`)
keeps choosing Gradle's JDK itself.

**A few inputs are Maven-only.** There is no time machine (`time-machine` is ignored), so a historical
commit resolves today's snapshot dependencies rather than the ones current at the time. The inputs about
the Maven goal's own fork of the build are ignored too: `settings-xml`, the `maven-*` inputs,
`fork-maven-opts`, `resolve-dependencies`, `jdt-source-exclusions` and `build-timeout-minutes` (the
Gradle build is the action's own command, held to `per-commit-timeout` and, test task by test task, to
`test-timeout-minutes`), and so is `index-batch-size`. Every other input, the local review and the
analysis-tuning inputs included, reaches the Gradle plugin as a project property of the same name the
Maven goal reads as a user property (`pmd-rules` is `codiqo.pmdRules` on both), so tuning one changes both
build tools alike. A failed build is classified as on Maven, a dependency or download failure as the
environment's and a compiler crash as codiqo's, except that Gradle cannot report a build that timed out or
a crash of javac itself; with the review on, those are scored as the author's broken build.

Gradle-specific inputs: `gradle-command`, `gradle-tasks`, `gradle-project-properties` (the
counterpart of `maven-user-properties`: a Codiqo setting takes the same name in both, such as
`codiqo.review.timeoutMinutes`, and a value the plugin cannot read fails the build naming it),
`gradle-args` (the counterpart of `maven-args`, which is never passed to Gradle) and `analysis-max-heap`. The last one matters: the analysis runs in its own
JVM, so the project's `org.gradle.jvmargs` does not size it, and an `-Xmx` in `maven-opts` does not
reach it either. It defaults to 8g, which is worth lowering on a standard runner.

## Local review

Local mode is on by default (`review: true`): the plugin runs its local agent review beside the
analysis, an [OpenCode](https://opencode.ai) session reads the commit and the code around it, reviews
and assesses it and judges its PMD and SpotBugs findings after the build, and the server scores the
commit from that assessment alone. The server has no prompt of its own, so with `review: false`
every commit is excluded. There are no other review switches. It works with Maven and Gradle.

```yaml
# ... the quick start workflow; the review needs nothing beyond api-key ...

      - uses: codiqo/codiqo-action@main
        with:
          api-key: ${{ secrets.CODIQO_API_KEY }}
          # review: false   # skips the review; every commit is then excluded
```

- **It spends your organization's LLM budget.** The review's model calls go through the Codiqo LLM
  proxy (`https://mcp.codiqo.io/v1`), authenticated with the same `api-key`; no other secret is
  needed. Every call is recorded against the organization.
- **Every analysed commit is reviewed.** The review's agents read the commit's own checkout, the
  temporary clone the analysis builds it in, so a run that backfills many historical commits reviews
  each of them: one paid review per commit. A commit that changes no file the analysis reads (only
  a workflow file, say) logs `local review skipped` and costs nothing.
- **It takes time.** A review can take several minutes, and up to `review-timeout-minutes` (150 by
  default). It runs beside the build but is awaited before scoring, so it must fit inside
  `per-commit-timeout`: left empty, that deadline is the review limit plus 30 minutes (180 by
  default), and a smaller value is raised to it with a warning. Being on by default, it also reviews every commit a scheduled catch-up or a
  first run with a long `commit-window` backfills; shorten `commit-window` if that backlog is not
  worth a review per commit.
- **A review that fails excludes the commit** (category `LOCAL_REVIEW_FAILURE`), so no later run
  pays for the review again. Deleting the analysis retries it.
- **OpenCode is installed by the action**, from npm as `@opencode/cli` at `opencode-version`
  (default `2.5.1`, the version the engine is validated with), into the runner tool cache, and is
  cached with `actions/cache` per runner OS, architecture and version. This needs `npm` on the
  runner: GitHub-hosted images have it; on a self-hosted runner add `actions/setup-node` first.
  The install is skipped when `review` is off or nothing is pending, and a failed install fails the
  run with the reason.
- **The language-server download is cached** under `~/.cache/fetch`, keyed by the JDT LS version the
  index step resolves — `jdtls-version` when pinned, the plugin's own default otherwise, so a plugin
  that moves its default gets a fresh cache entry instead of a per-run download on ephemeral runners.

## Inputs

### Identity and authentication

| Input | Default | Description |
| --- | --- | --- |
| `api-key` | — (required) | Codiqo API key. Reaches Maven by environment reference, never on the command line. |
| `api-url` | `https://api.codiqo.io` | Override only for a self-hosted backend. |
| `branch` | `''` | Branch to attribute the index to. Empty derives it from the event; the head branch is used for pull requests. |

### Versions and tooling

| Input | Default | Description |
| --- | --- | --- |
| `codiqo-version` | `1.0-SNAPSHOT` | Plugin version. Codiqo is pre-1.0, so a snapshot repository is added automatically. |
| `java-version` | `21` | The build's JDK to install, 21 or newer — the floor for a commit's build, not the newest release. `''` skips JDK setup entirely. codiqo runs on Java 25: when this JDK is older, Maven and Gradle start on the language server's JDK and this one stays the build's. Under `build-tool: gradle` this JDK otherwise runs each analysed commit's own wrapper, except one whose Gradle release predates it (see the Gradle section). |
| `java-distribution` | `temurin` | Passed to `actions/setup-java`. |
| `java-home` | `''` | Explicit JDK for the per-commit build, and for the language server when neither `jdtls-java-home` nor `jdtls-java-version` gives it one. Under `build-tool: gradle` it runs only the analysis, so it must be Java 25 or newer. |
| `jdtls-java-version` | `25` | Java release the Eclipse JDT language server runs on, beside the JDK that builds the project: from jdt.ls 1.62.0, the plugin's default, the server needs Java 25 or newer. When the build's JDK (`java-version`, or the job image's on GitLab) is older than 25, Maven and Gradle start on it too. On GitHub it is installed with `actions/setup-java`, or taken from `java-version` when the two are equal; on GitLab the image's JDK serves when it is this release or newer, and otherwise Temurin's latest build is downloaded, SHA-256 checked and cached. Either way the plugin gets that JDK's home as `codiqo.jdtlsJavaHome`. `''` runs the server on the build's JDK, which must then be 25 or newer. |
| `jdtls-java-home` | `''` | Explicit JDK for the language server alone, Java 25 or newer; takes precedence over `jdtls-java-version`. |
| `build-tool` | `maven` | `maven` or `gradle`. See the Gradle section — that path is not at full parity. |
| `gradle-command` | `auto` | `auto` prefers `./gradlew`, else `gradle`. Gradle only. |
| `gradle-tasks` | `test` | Whitespace-separated tasks run before `codiqoSubmitAnalysis` on each commit. Empty runs none, so the analysis has no coverage to read. Gradle only. |
| `gradle-project-properties` | `''` | Newline-separated `key=value`, passed as `-Pkey=value`. The counterpart of `maven-user-properties`. Gradle only. |
| `gradle-args` | `''` | Extra Gradle arguments, one per line. The counterpart of `maven-args`, which is never passed to Gradle. Gradle only. |
| `analysis-max-heap` | `''` (plugin default `8g`) | Heap for the forked analysis JVM. The project's `org.gradle.jvmargs` does not size it. Gradle only. |
| `maven-command` | `auto` | `auto` prefers `./mvnw`, else `mvn`. |
| `maven-version` | `3.10.3` | Apache Maven installed from Maven Central (SHA-512 checked) and put first on PATH, so every run builds with the same Maven. The forked build inherits it unless `maven-home` is set. A project's `./mvnw` still wins under `maven-command: auto`. `''` uses the runner's Maven. Maven only. The install is cached between runs, and a download Maven Central rate-limits (HTTP 429) or fails with a server error is retried for about four minutes. |
| `maven-home` | `''` | Maven home for the forked build. Maven only. |
| `jdtls-version` | `''` | Language server version override. A version before 1.64.0 also searches the library jars for callers, which is slower and can fail on a Scala library. |
| `jdtls-use-snapshot` | `false` | Resolve the language server from Eclipse's snapshot channel; `jdtls-version` is then ignored. |
| `cache` | `auto` | `actions/setup-java` cache; `auto` follows `build-tool`. Name it explicitly (`maven`, `gradle`) or set `''` to disable. A `maven` cache on a Gradle-only repository fails the job: `setup-java` errors when its `**/pom.xml` glob matches nothing. |

### Scope and filters

| Input | Default | Description |
| --- | --- | --- |
| `commit-window` | `3m` | `0`, `1m`, `3m`, `6m`, `1year`, or a raw ISO-8601 period such as `P2W`. |
| `exclude-author-emails` | `''` | Comma-separated; a trailing `*` is allowed, e.g. `bot@*`. Their commits are never built, reviewed or scored. A single-parent one is still indexed and recorded as excluded, so it can be named as the fix of a finding; a merge credited to such an author is not indexed. |
| `include-author-emails` | `''` | Restrict analysis to these authors. |
| `include-branches` | `''` | Comma-separated regex patterns; only commits on a matching branch are indexed and analysed. Applied while walking history, so a non-matching commit costs no build. |
| `first-parent-only` | `true` | Measure a merge as what it brought to the target branch. |
| `max-commits-per-run` | `1024` | Upper bound per run. Lower it for a first adoption. |
| `index-batch-size` | `''` | Commits per index request (Maven only). Empty uses the plugin default of 256; the API accepts at most 512. |
| `index-ref` | `''` | Ref whose history is walked for pending commits. Empty uses `HEAD`. |

### Timeouts

| Input | Default | Description |
| --- | --- | --- |
| `per-commit-timeout` | `''` | `30m`, `1h`, `90m`, `2h`, or raw minutes. The outer deadline everything else is fitted under. Empty is `review-timeout-minutes` plus 30 with `review` on (180 by default) and `2h` with it off; with `review` on, a smaller value is raised to that, with a warning. |
| `build-timeout-minutes` | `90` | Forked build of one commit. It must fit inside three quarters of `per-commit-timeout`, so a larger value is clamped back to that with a warning; the default fits with `review` on or off. Empty uses that three quarters. Maven only. |
| `test-timeout-minutes` | `30` | Test phase of the forked build. Clamped to three quarters of the build timeout. |
| `per-test-timeout` | `15m` | One JUnit 5 test or lifecycle method, interrupted on its own thread; `off` disables. A test that ignores the interrupt runs until `test-timeout-minutes` ends its test JVM, and the commit's score is held. Capped at 15 minutes and at half the test-phase budget. |
| `import-timeout-minutes` | `15` | Language server project import. Raise for a large reactor. |
| `api-connect-timeout-seconds` | `30` | |
| `api-read-timeout-seconds` | `60` | |

The three limits nest, and the order matters. `per-commit-timeout` is enforced from outside the JVM and kills
the whole analysis; `build-timeout-minutes` ends one forked build, which is what lets codiqo record the commit
as a build failure instead of dying with it; `test-timeout-minutes` ends the test phase, leaving the build free
to finish and report. Each therefore has to be able to fire before the one around it. Rather than reject a
combination that cannot, the action derives each budget from the one outside it and clamps anything that does
not fit — so lowering `per-commit-timeout` shortens the run instead of failing it.

### Maven wiring

| Input | Default | Description |
| --- | --- | --- |
| `settings-xml` | `''` | Complete `settings.xml` content, written to `~/.m2/settings.xml`. Maven only. |
| `maven-user-properties` | `''` | Newline `key=value`, passed as `-Dkey=value`. Never secrets. |
| `maven-args` | `''` | Extra arguments, one per line. Maven only; use `gradle-args` for Gradle. |
| `maven-opts` | `''` | `MAVEN_OPTS`. The forked build inherits it. Without a heap limit here or in the job's `MAVEN_OPTS` the action adds `-XX:MaxRAMPercentage=50`, half the runner's memory per JVM; an `-Xmx` in `.mvn/jvm.config` still wins. |
| `fork-maven-opts` | `''` | `MAVEN_OPTS` for the forked per-commit build only. Empty inherits `maven-opts`; set it when the analysis needs more heap than the build. It replaces the inherited value whole, so repeat any `-D` the project's build relies on. Maven only. |
| `maven-parallelism` | `''` | `-T` value, e.g. `1C`, which the templates set. Propagates into the forked build; each concurrently built module may fork its own test JVM, so lower it on exit 137. Maven only. |
| `manage-plugin-repository` | `auto` | `auto` (snapshot versions only), `always`, `never`. Adds the plugin's snapshot repository and those of the snapshots Codiqo itself depends on, at present Lombok's edge builds. |
| `plugin-repository-url` | Central snapshots | Where the plugin and its extension are resolved from. |
| `time-machine-repositories` | `''` | Extra `id=url` lines for resolving the extension privately. |
| `resolve-dependencies` | `false` | Run `dependency:go-offline` once up front to warm the local repository. Off by default: `go-offline` misses plugin-only dependencies and fails on some reactors. A failure is reported as a warning and the run continues. Maven only. |

### Behaviour

| Input | Default | Description |
| --- | --- | --- |
| `exclude-reverted-commits` | `true` | Analysing a revert also retroactively excludes what it reverted, so reverted work stops counting. |
| `ignore-coverage` | `false` | Skip tests in the forked build. Much faster, no coverage data. Maven only in that sense: under Gradle the tasks are on the action's own command line, so this drops jacoco and the coverage analysis but does not stop the tests — use `gradle-tasks` for that. |
| `time-machine` | `true` | Resolve a historical commit's snapshot dependencies as of that commit. `false` stops the pinning only: the extension still loads, as it keeps Codiqo's own snapshot builds for the job. Maven only. |
| `dump-analysis` | `true` | Write the submission document to disk. Without `analysis-output-directory` it lands in a runner temporary file and is not collected. |
| `analysis-output-directory` | `''` | Where the dumped submission document is written. Point it inside the log directory to have it uploaded; one document per commit, so mind artifact size. Scoring is server-side here, so no local HTML report is produced. |
| `stop-on-first-failure` | `true` | Stop at the first commit that genuinely fails to analyse (timeout, OOM, failed analysis run). Commits codiqo excludes do not count. A failure that halts the project in Codiqo stops the run either way. A commit that a repository refuses with HTTP 429 (Too Many Requests) is retried once after a ten-minute pause; if it fails again, the run stops either way, and the commits left unattempted stay pending for the next run. |
| `require-full-history` | `true` | Refuse to run on a shallow or filtered clone. |
| `skip-on-build-failure` | `true` | Record a commit whose build fails as an exclusion. Turn off and a failed or timed-out build fails the step instead. |
| `fail-on-uninstrumented-module` | `true` | Fail when a module with tests produced no coverage data, which usually means the coverage agent never attached. |
| `test-failure-hold-share` | (plugin default 0.75) | Hold the commit's score until someone accepts it in Codiqo when at least this share of executed tests fail: the commit broke what its tests share, or the analysis could not rebuild their environment. The commit is still reviewed and scored. `1` or more turns the check off, and the hold of a test run the test-phase timeout cut short with it, for tests that need a database or Docker the CI lacks. |
| `test-failure-hold-min-tests` | (plugin default 20) | Fewer executed tests than this never hold a score. |
| `test-failure-halt-share` / `test-failure-halt-min-tests` | `''` | Deprecated former names of the two inputs above, used when those are empty. |
| `fail-on-jdtls-error` | `false` | Fail when the language server reports an error during import. Off by default: an import warning usually degrades blast-radius data rather than invalidating the analysis. |
| `move-detection` | `true` | Charge relocated code a small relocation cost instead of full per-line effort. |
| `agent-instructions` | `true` | Attach the repository's agent instruction files (`AGENTS.md`, `CLAUDE.md`, and equivalents) to the local review as a triage hint. They cannot change any score. |
| `agent-instruction-files` | `''` | Comma-separated extra instruction paths, relative to the repository root. A path may name a file or a directory of rule files. |
| `agent-instructions-max-chars` | `''` | Ceiling on the assembled instruction text. Exceeding it fails the analysis rather than truncating. Empty uses the engine default (64 KiB). |

### Local review

Maven and Gradle; see [Local review](#local-review) for what it costs and which commit it reviews.

| Input | Default | Description |
| --- | --- | --- |
| `review` | `true` | Local mode (`-Dcodiqo.review`): review, assess and triage every analysed commit, scored from that assessment alone. Spends the organization's LLM budget through the Codiqo proxy, authenticated with `api-key`. |
| `review-timeout-minutes` | `''` | Limit for one review (`-Dcodiqo.review.timeoutMinutes`). Empty uses the plugin default of 150. `per-commit-timeout` is raised to fit it plus 30 minutes. |
| `review-temperature` | `''` | Sampling temperature of the review agents (`-Dcodiqo.review.temperature`), set on every model call. Empty uses the plugin default of 1.0. |
| `review-top-p` | `''` | Nucleus-sampling cut-off of the review agents (`-Dcodiqo.review.topP`). Empty uses the plugin default of 0.95. |
| `opencode-version` | `2.5.1` | Version of the OpenCode CLI (`@opencode/cli` on npm) installed for the review. |

### Analysis depth

Every input here is optional and empty by default, meaning "use the engine's own default". They exist to trade
analysis cost against detail; none of them changes how effort is scored except where noted.

| Input | Default | Description |
| --- | --- | --- |
| `ignore-complexity` | `false` | Skip complexity metric collection. |
| `hotspots` | `true` | Rank the most important classes and the hotspots of the commit the run started on, with what can be done about each, for the Codiqo project view and MCP tools. Costs seconds: it reuses that commit's analysis. Runs only on pushes to the default branch, which owns the project's one snapshot. |
| `ignore-cpd` | `false` | Skip copy-paste detection. Duplication then scores neutral rather than clean — no copy-paste-free bonus, since nothing was measured. |
| `ignore-diagnostics` | `false` | Skip PMD and SpotBugs collection. Static analysis then scores neutral rather than clean, on the same reasoning. |
| `pmd-rules` | `''` | Comma-separated PMD ruleset resources. **Replaces** the default set rather than adding to it. The default codestyle entry is codiqo's own `codiqo/pmd/java-codestyle.xml`, which allows underscore-named test methods; substituting `category/java/codestyle.xml` makes every such test an ERROR-severity finding and costs quality score. |
| `pmd-min-priority` | `''` | Lowest PMD rule priority to collect: `high`, `medium_high`, `medium`, `medium_low`, `low`. Hyphens and spaces are accepted. |
| `spotbugs-priority-threshold` | `''` | Lowest SpotBugs priority to collect, as an integer (`1` = high). |
| `spotbugs-omit-visitors` | `''` | Comma-separated SpotBugs detectors to skip, for detectors that are slow or noisy on your codebase. |
| `cpd-minimum-tile-size` | `''` | Minimum token count for a copy-paste clone to be reported. |
| `cpd-ignore-identifiers` | `''` | Let copy-paste detection match code whose identifiers were renamed (the engine default). `false` reports only clones that keep their names. |
| `diff-context-lines` | `''` | Context lines included around each hunk in the diffs sent for scoring. |
| `build-error-capture-limit` | `''` | Maximum characters of build output captured into a build-failure report. |
| `jdt-use-shared-index` | `true` | Reuse the shared language-server index across runs. Much faster; turn off to force a clean index. |
| `jdt-lombok-agent` | `true` | Attach lombok to the language server so call hierarchy resolves the members lombok generates. Turn off for a project that does not use lombok: the agent also widens every caller lookup, which costs time and can reach a JDT failure. |
| `jdt-source-exclusions` | `''` | Comma-separated groupId prefixes whose `-sources.jar` is removed before the language server imports. **Replaces** the default list, which covers the Scala and Kotlin families whose source jars stall the import. Extend it if a dependency of yours ships non-Java sources and the import hangs. Maven only. |
| `lsp-query-timeout-seconds` | `''` | Timeout for a single language-server query, such as a call-hierarchy lookup. |
| `max-requests` | `''` | Maximum concurrent HTTP requests the engine issues. |
| `max-requests-per-host` | `''` | Maximum concurrent HTTP requests per host. |

### Scoring parameters

Changing these changes how effort is scored, so a project's history stops being comparable across the change.
Leave them empty unless you are deliberately recalibrating.

| Input | Default | Description |
| --- | --- | --- |
| `move-similarity-threshold` | `''` | Multiset containment threshold (0-1) above which a deleted and an added line count as the same relocated line. |
| `moved-line-coefficient` | `''` | Fraction of normal per-line effort charged to a confirmed relocated line. |
| `driver-score-cap-multiplier` | `''` | Ceiling on a commit's total raw effort, as a multiple of its summed baseline. Individual block scores are never clipped. |
| `driver-factor-max-deviation` | `''` | Deviation from the bucket median ratio above which a block is reported as a statement or invocation outlier. |
| `driver-score-cap-dry-run` | `false` | Report where the driver-score cap would apply without applying it. |

### Observability

| Input | Default | Description |
| --- | --- | --- |
| `heartbeat-interval-seconds` | `30` | Status line cadence while Maven runs into its log. |
| `maven-step-tail-lines` | `400` | Log lines echoed on failure. |
| `upload-logs` | `true` | Upload logs as an artifact. |
| `log-artifact-name` | `codiqo-analyze-logs` | Must be unique within a workflow run. |
| `log-retention-days` | `7` | |
| `redact-env-names` | `''` | Env var names whose values are scrubbed from logs before upload, and from what the review sends to its model and to Codiqo. |
| `log-commit-authors` | `false` | Include author names and emails in the log. |

## Outputs

| Output | Description |
| --- | --- |
| `missing-count` | Commits that needed analysis. |
| `analysed-count` | Commits analysed and submitted successfully. |
| `failed-count` | Commits that failed. |
| `abort-reason` | Why the run stopped because the project was halted in Codiqo; empty otherwise. |
| `missing-file` | Path to the list of pending commits, oldest first. |
| `logs-dir` | Directory holding the step and per-commit logs. |

## Private repositories

This section is Maven-only: `settings-xml` is not read under `build-tool: gradle`, and
`gradle-project-properties` reaches the command line, so it is no place for credentials. Give a
Gradle build its credentials the way it already expects them — `~/.gradle/gradle.properties` or the
environment, written by one of your own steps before this action runs.

Pass a complete `settings.xml` through `settings-xml`, and any properties your POMs interpolate
through `maven-user-properties`:

```yaml
      - uses: codiqo/codiqo-action@main
        with:
          api-key: ${{ secrets.CODIQO_API_KEY }}
          maven-user-properties: |
            my.registry.url=${{ vars.REGISTRY_URL }}
          settings-xml: |
            <settings>
              <servers>
                <server>
                  <id>my-registry</id>
                  <username>${{ secrets.REGISTRY_USER }}</username>
                  <password><![CDATA[${{ secrets.REGISTRY_TOKEN }}]]></password>
                </server>
              </servers>
              <profiles>
                <profile>
                  <id>my-registry</id>
                  <properties>
                    <my.registry.url>${{ vars.REGISTRY_URL }}</my.registry.url>
                  </properties>
                  <repositories>
                    <repository>
                      <id>my-registry</id>
                      <url>${{ vars.REGISTRY_URL }}</url>
                      <releases><enabled>true</enabled></releases>
                      <snapshots><enabled>true</enabled></snapshots>
                    </repository>
                  </repositories>
                  <pluginRepositories>
                    <pluginRepository>
                      <id>my-registry</id>
                      <url>${{ vars.REGISTRY_URL }}</url>
                      <releases><enabled>true</enabled></releases>
                      <snapshots><enabled>true</enabled></snapshots>
                    </pluginRepository>
                  </pluginRepositories>
                </profile>
              </profiles>
              <activeProfiles>
                <activeProfile>my-registry</activeProfile>
              </activeProfiles>
            </settings>
          redact-env-names: REGISTRY_TOKEN
```

Four details matter, and every one of them has caused a silent failure in practice:

1. **The settings file must be at the default location.** The action writes it to
   `~/.m2/settings.xml`, because Codiqo's language server runs an embedded m2e in a separate
   process that reads only that path. `-s /some/other/settings.xml` never reaches it.
2. **Declare both `<repositories>` and `<pluginRepositories>`.** Codiqo resolves its own helper
   artifacts from the union of the two lists.
3. **Put registry properties in a `<profile><properties>` block**, not only in
   `maven-user-properties`. The forked per-commit build does not inherit the host's `-D`
   properties, and neither does m2e; an active profile is the only channel that reaches both.
4. **The parent POM must be resolvable from `settings.xml` alone.** Maven resolves a POM's parent
   *before* it can read that POM's own `<repositories>`.

Get any of these wrong and the analysis still completes — but with **zero callers** and an
understated blast radius, because the language server silently ended up with no Java model.

## How it works

1. **Time machine.** On Maven the Codiqo core extension is resolved and placed on the host
   Maven's extension classpath, so a historical commit resolves the snapshot dependencies it had
   at the time rather than today's. Without it, a `dependencyManagement` entry removed later makes
   an old commit fail as a broken POM before analysis starts. The extension also keeps Codiqo's
   own snapshot builds for the job: the index call resolves the plugin and the jars it injects
   into each commit's build, records the build of each, and every later call takes those builds.
   On Gradle the first call checks for a newer plugin and the later ones keep it. A snapshot of
   Codiqo published while the job runs, one module after another, then cannot pair a new module
   with the previous plugin; a job that starts in the middle of such a publish can still keep a
   mixed set.
2. **Index.** `index-commits` reports which commits within `commit-window` still need analysis,
   **oldest first**, capped at `max-commits-per-run`.
3. **Submit.** Each commit is analysed in turn under its own deadline: the project is built,
   coverage and static analysis are collected, the call graph is resolved, and the result is
   submitted. Commits run sequentially on purpose — two full builds plus two language servers on
   one runner produce timeouts that look like build failures.

## Logs and secrets

Every Maven invocation writes to its own file under `${{ runner.temp }}/step-logs/`, uploaded as
an artifact. A status line prints on a heartbeat so a long job stays visibly alive, and warning and
error lines are echoed back into the live log. While the local review runs, that line also shows the
memory and CPU of the OpenCode server and what the remote model is doing, for example
`opencode 0.6G cpu 0.4% | model 2 open, 37 answered, last data 3s ago`. During a commit build each module (a Maven
reactor module or a Gradle project) is also logged as it starts and finishes, for example
`[module] 319/448 SUCCESS jetty-ee9-servlets in 1m42s`, and so is each analysis stage after it,
for example `[stage] cpd finished in 3m10s (peak heap 5 GB/8 GB)`. Both come from
`progress-<commit>.tsv` beside the commit's log.

GitHub masks registered secrets in the **live** log only — artifact bytes are uploaded verbatim.
List any sensitive environment variable in `redact-env-names` and the action scrubs its value, its
base64 form, and its `user:value` Basic-auth form before upload. `api-key` and `settings-xml` are
always scrubbed. List every secret, whatever its name: the log
scrubbing knows only the names given here. The plugin masks the same variables in the local review's
requests to its model, in the review trace and in a halt's text, and starts the review's agents without
them. In requests to the model it leaves a value that reads as an ordinary word (letters in one case,
under 16 characters), since masking it would alter the code under review. Commit author identity is excluded by default; set `log-commit-authors: true` if
you want it.

Every password, passphrase, token, secret and HTTP header value inside `settings-xml` is scrubbed on
its own as well, and masked in the live log. Values shorter than eight characters are not. On GitLab, a
variable exported in `before_script` is not visible to the redaction of a cancelled job; define it as a
CI/CD variable instead.

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| **Zero callers, external impact "none"** | `settings.xml` is not at `~/.m2/settings.xml`, or m2e cannot resolve your parent POMs. See the four details above. |
| `api-key is empty` | The secret never reached the workflow: it is misnamed, an organization secret not granted to this repository, or the run is for a pull request from a fork, which receives no secrets. |
| `repository has incomplete history` | Add `fetch-depth: 0` to `actions/checkout`. |
| `0 commits require analysis`, unexpectedly | Widen `commit-window`, check `exclude-author-emails`, confirm full history. |
| **Plugin or `codiqo-maven-time-machine` will not resolve** | The version is not in your repositories. Check `codiqo-version`; note that a catch-all `<mirrorOf>` swallows the snapshot repository — exclude it with `<mirrorOf>external:*,!central-snapshots,!lombok-edge</mirrorOf>`. |
| **Commit killed at the deadline** | Raise `per-commit-timeout`; `build-timeout-minutes` follows it automatically. Raising only the build timeout is clamped back, since it must stay inside the outer deadline. Exit 137 can also be a kernel OOM kill: lower `maven-parallelism` or use a larger runner. |
| `local review skipped: ... changes no file the analysis reads` | Expected: the commit is excluded as having nothing to analyse, so no review is paid for. |
| **Artifact name conflict** | Give each job a distinct `log-artifact-name`. |

## Versioning

**No release exists yet.** This action is pre-1.0 and still moving, so `@main` is currently the
only ref that resolves — it is the equivalent of depending on a snapshot.

| Ref | Use it for | Stability |
| --- | --- | --- |
| `@main` | Everything today. Resolved at job start, so each push is live immediately. | None. May break without warning. |
| `@<sha>` | Reproducing an exact run, or insulating one repository from `main` moving. | Immutable. |
| `@v0` | Not available yet. Appears with the first `v0.x.y` tag and then tracks it. | Inputs may change between minors. |
| `@v1` | Not available yet. Waits until the input surface stops changing. | `v1` moves across `v1.x.y`; breaking changes go to `v2`. |

Two consequences of `@main` worth knowing. A push mid-run means two jobs in the same workflow run
can execute different code, because the branch is resolved per job. And a broken `main` breaks every
consumer at once — which is precisely why `.github/workflows/ci.yml` gates it.

When you want a release, push a tag: `v0.1.0` publishes a pre-release and points `v0` at it. The
machinery is already in `.github/workflows/release.yml`; nothing needs adding.

## Licence

Apache-2.0. See [LICENSE](LICENSE).
