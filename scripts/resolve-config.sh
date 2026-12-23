#!/usr/bin/env bash
#
# Validate the environment and normalise every input exactly once, so the later steps are
# straight-line and no shorthand is parsed twice.
#
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

mkdir -p "$CODIQO_WORK_DIR" "$CODIQO_LOGS_DIR"

# ------------------------------------------------------------------------------- credentials

#
# A secret that does not reach the workflow arrives as an empty string, not as a missing input, so
# GitHub never enforces `required`. Left to the plugin, it fails after the JDK and Maven are set up
# and advises a browser login, which a runner cannot do. The usual causes are all on the GitHub side.
#
if [ "${CODIQO_IN_HAS_API_KEY:-true}" = "false" ]; then
    if codiqo::on_gitlab; then
        codiqo::die "CODIQO_API_KEY is empty. Add your Codiqo API key as a masked CI/CD variable named CODIQO_API_KEY (Settings > CI/CD > Variables). A protected variable reaches only pipelines of protected branches and tags."
    fi
    codiqo::die "api-key is empty. Add your Codiqo API key as a secret named CODIQO_API_KEY and pass api-key: \${{ secrets.CODIQO_API_KEY }}. An organization secret must also grant this repository access, and a workflow run for a pull request from a fork receives no secrets."
fi

# ---------------------------------------------------------------- repository preconditions

#
# `[ -d .git ]` is wrong: in a linked worktree or a submodule .git is a *file*. Ask git.
#
if ! git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
    codiqo::die "no git repository in $(pwd). Check the repository out with its full history first: $(codiqo::full_history_hint)."
fi

if ! git rev-parse --verify HEAD > /dev/null 2>&1; then
    codiqo::die "the repository has no commits at HEAD, so there is nothing to analyse."
fi

#
# A shallow or filtered clone is the single most common cause of a run that reports success
# while analysing nothing: index-commits drops any sha whose commit or first parent is
# missing locally, so the missing-analyses file comes back empty.
#
shallow=$(git rev-parse --is-shallow-repository 2> /dev/null || echo "false")
partial=$(git config --get remote.origin.partialclonefilter 2> /dev/null || true)
if [ "$shallow" = "true" ] || [ -n "$partial" ]; then
    detail="shallow=$shallow partial-filter=${partial:-none}"
    if [ "${CODIQO_IN_REQUIRE_FULL_HISTORY:-true}" = "true" ]; then
        codiqo::die "this repository has incomplete history ($detail). Codiqo needs full history to walk commits — $(codiqo::full_history_hint), or set require-full-history: false to proceed anyway."
    fi
    codiqo::warn "repository history is incomplete ($detail); commits whose parent is missing locally will be skipped silently."
fi

# ---------------------------------------------------------------------------- commit window

case "${CODIQO_IN_COMMIT_WINDOW:-3m}" in
    0) commit_window="P0D" ;;
    1m) commit_window="P1M" ;;
    3m) commit_window="P3M" ;;
    6m) commit_window="P6M" ;;
    1year) commit_window="P1Y" ;;
    "") commit_window="P3M" ;;
    *) commit_window="${CODIQO_IN_COMMIT_WINDOW}" ;;
esac
case "$commit_window" in
    P*) : ;;
    *) codiqo::die "commit-window '${CODIQO_IN_COMMIT_WINDOW}' is neither a known shorthand (0, 1m, 3m, 6m, 1year) nor an ISO-8601 period such as P2W." ;;
esac

# --------------------------------------------------------------------------------- timeouts

#
# Sets CODIQO_MINUTES. Must not be called inside $(...): codiqo::die exits, and in a
# subshell that would only end the subshell, leaving the caller with an empty value.
#
codiqo::_require_minutes() {
    case "$1" in
        '' | *[!0-9]*) codiqo::die "$2 must be a known shorthand or a positive whole number of minutes, got '$1'." ;;
    esac
    if [ "$1" -le 0 ]; then
        codiqo::die "$2 must be greater than zero, got '$1'."
    fi
    CODIQO_MINUTES="$1"
}

#
# Empty is left empty here: its value depends on the review, resolved just below.
#
per_commit_raw="${CODIQO_IN_PER_COMMIT_TIMEOUT:-}"
case "$per_commit_raw" in
    '') per_commit_minutes="" ;;
    30m) per_commit_minutes=30 ;;
    1h) per_commit_minutes=60 ;;
    90m) per_commit_minutes=90 ;;
    2h) per_commit_minutes=120 ;;
    *)
        codiqo::_require_minutes "$per_commit_raw" "per-commit-timeout"
        per_commit_minutes="$CODIQO_MINUTES"
        ;;
esac

#
# The local review runs beside the build inside this deadline, and its labelling and triage follow-ups
# run after the build. A deadline the review cannot fit kills the whole analysis instead of letting the
# review time out on its own, and stop-on-first-failure then ends the run, so with the review on the
# deadline is the review's limit plus a margin: an empty per-commit-timeout takes it silently, and a
# smaller explicit value is raised to it with a warning. The plugin's review default is 150 minutes
# since its coordinator may take 128 steps and its reviewers 256; some caller workflows still pass 1h,
# so the floor has to live here. The margin holds the follow-ups: one answer turn for the
# labelling and, for each 200 static-analysis findings, one round of triage turns that run together.
#
REVIEW_PLUGIN_DEFAULT_MINUTES=150
REVIEW_MARGIN_MINUTES=30
if [ "${CODIQO_IN_REVIEW:-false}" = "true" ]; then
    review_limit_raw="${CODIQO_IN_REVIEW_TIMEOUT_MINUTES:-$REVIEW_PLUGIN_DEFAULT_MINUTES}"
    case "$review_limit_raw" in
        '' | *[!0-9]*) ;; # validated with the other review settings below
        *)
            review_floor=$(( review_limit_raw + REVIEW_MARGIN_MINUTES ))
            if [ -z "$per_commit_minutes" ]; then
                per_commit_minutes="$review_floor"
            elif [ "$per_commit_minutes" -lt "$review_floor" ]; then
                codiqo::warn "per-commit-timeout ${per_commit_minutes}m cannot hold a ${review_limit_raw}m review and its follow-ups; using ${review_floor}m."
                per_commit_minutes="$review_floor"
            fi
            ;;
    esac
fi
# Without the review the deadline only has to hold the build: two hours fits build-timeout-minutes'
# default of 90 under the three-quarters rule below, so the defaults never clamp each other.
per_commit_minutes="${per_commit_minutes:-120}"

case "${CODIQO_IN_PER_TEST_TIMEOUT:-15m}" in
    off | 0) per_test_minutes=0 ;;
    5m) per_test_minutes=5 ;;
    10m) per_test_minutes=10 ;;
    15m | '') per_test_minutes=15 ;;
    *)
        codiqo::_require_minutes "${CODIQO_IN_PER_TEST_TIMEOUT}" "per-test-timeout"
        per_test_minutes="$CODIQO_MINUTES"
        ;;
esac

#
# The three deadlines nest, and the nesting is load-bearing rather than cosmetic. The outer per-commit
# timeout kills the whole analysis. The build timeout ends one forked build, which is what lets codiqo
# record the commit as a build failure instead of dying with it. The test timeout ends the test phase,
# leaving the build free to finish and report. Each must be able to fire before the one outside it —
# and the outer clock starts first, so an equal pair means the outer one always wins and the graceful
# path is unreachable. Rather than reject the combination, derive each budget from the one around it
# and clamp anything that does not fit: a caller who lowers per-commit-timeout wants a shorter run,
# not a failed one, and every value below is passed explicitly so nothing falls back to a compiled
# default that could reinstate the equality.
#
codiqo::_fit_within() {
    local fitted
    fitted=$(( $1 * 3 / 4 ))
    if [ "$fitted" -lt 1 ]; then
        fitted=1
    fi
    CODIQO_MINUTES="$fitted"
}

codiqo::_fit_within "$per_commit_minutes"
build_ceiling="$CODIQO_MINUTES"
build_timeout_minutes="$build_ceiling"
if [ -n "${CODIQO_IN_BUILD_TIMEOUT_MINUTES:-}" ]; then
    codiqo::_require_minutes "${CODIQO_IN_BUILD_TIMEOUT_MINUTES}" "build-timeout-minutes"
    build_timeout_minutes="$CODIQO_MINUTES"
    if [ "$build_timeout_minutes" -gt "$build_ceiling" ]; then
        codiqo::warn "build-timeout-minutes ${build_timeout_minutes}m leaves no room under the ${per_commit_minutes}m per-commit deadline; using ${build_ceiling}m so a fork timeout can still be reported as a build failure."
        build_timeout_minutes="$build_ceiling"
    fi
fi

codiqo::_fit_within "$build_timeout_minutes"
test_ceiling="$CODIQO_MINUTES"
test_timeout_minutes="${CODIQO_IN_TEST_TIMEOUT_MINUTES:-30}"
codiqo::_require_minutes "$test_timeout_minutes" "test-timeout-minutes"
test_timeout_minutes="$CODIQO_MINUTES"
if [ "$test_timeout_minutes" -gt "$test_ceiling" ]; then
    codiqo::warn "test-timeout-minutes ${test_timeout_minutes}m cannot fire inside a ${build_timeout_minutes}m build; using ${test_ceiling}m so a hung test phase is reaped instead of taking the whole build down."
    test_timeout_minutes="$test_ceiling"
fi

#
# The last rung: half the test budget, which is what the plugin derives for itself when the property
# is absent. The action always passes it, so that derivation never runs here and the ceiling has to be
# applied on this side. `off` stays off.
#
per_test_ceiling=$(( test_timeout_minutes / 2 ))
if [ "$per_test_ceiling" -lt 1 ]; then
    per_test_ceiling=1
fi
if [ "$per_test_minutes" -gt "$per_test_ceiling" ]; then
    codiqo::warn "per-test-timeout ${per_test_minutes}m leaves no room inside a ${test_timeout_minutes}m test phase; using ${per_test_ceiling}m."
    per_test_minutes="$per_test_ceiling"
fi

# ----------------------------------------------------------------------------------- branch

#
# The plugin needs a branch name to attribute the index, and fails on a detached HEAD it
# cannot resolve. `github.ref_name` alone is wrong for pull_request events, where it is
# "<number>/merge" rather than the source branch.
#
branch="${CODIQO_IN_BRANCH:-}"
if [ -z "$branch" ]; then
    branch=$(codiqo::ci_branch)
fi
if [ -z "$branch" ]; then
    codiqo::log "no branch could be derived from the event; letting the plugin auto-detect."
fi

# -------------------------------------------------------------------------------- build tool

build_tool="${CODIQO_IN_BUILD_TOOL:-maven}"
case "$build_tool" in
    maven | gradle) ;;
    *) codiqo::die "build-tool must be 'maven' or 'gradle', not '$build_tool'." ;;
esac

# ------------------------------------------------------------------------------ local review

#
# The review is the only judge of a commit: the server has no prompt of its own, so a run without
# it has every commit excluded. Both plugins read the same codiqo.review properties.
#
review="${CODIQO_IN_REVIEW:-false}"
case "$review" in
    true | false) ;;
    *) codiqo::die "review must be 'true' or 'false', not '$review'." ;;
esac
if [ "$review" = "false" ]; then
    codiqo::warn "review: false leaves every commit unjudged, and the server excludes each one; set review: true to have commits scored."
fi

review_timeout_minutes=""
if [ "$review" = "true" ] && [ -n "${CODIQO_IN_REVIEW_TIMEOUT_MINUTES:-}" ]; then
    codiqo::_require_minutes "${CODIQO_IN_REVIEW_TIMEOUT_MINUTES}" "review-timeout-minutes"
    review_timeout_minutes="$CODIQO_MINUTES"
fi
#
# The review runs beside the build and is awaited before scoring, so it lives inside the per-commit
# deadline too; the floor above normally guarantees it fits. REVIEW_PLUGIN_DEFAULT_MINUTES is the
# plugin's own default when the property is absent.
#
if [ "$review" = "true" ] && [ "${review_timeout_minutes:-$REVIEW_PLUGIN_DEFAULT_MINUTES}" -ge "$per_commit_minutes" ]; then
    codiqo::warn "the ${review_timeout_minutes:-$REVIEW_PLUGIN_DEFAULT_MINUTES}m review timeout does not fit inside the ${per_commit_minutes}m per-commit deadline; a slow review kills the whole analysis instead of timing out on its own. Lower review-timeout-minutes or raise per-commit-timeout."
fi

# ----------------------------------------------------------------------------- build command

if [ "$build_tool" = "gradle" ]; then
    build_command="${CODIQO_IN_GRADLE_COMMAND:-auto}"
    if [ "$build_command" = "auto" ]; then
        #
        # The wrapper is strongly preferred over a PATH gradle: it pins the distribution the project
        # was written against, and analysing a historical commit means running whatever wrapper that
        # commit shipped.
        #
        if [ -x "./gradlew" ]; then
            build_command="./gradlew"
            codiqo::log "using the project's Gradle wrapper (./gradlew)."
        else
            build_command="gradle"
        fi
    fi
    label="gradle command   "
else
    build_command="${CODIQO_IN_MAVEN_COMMAND:-auto}"
    if [ "$build_command" = "auto" ]; then
        if [ -x "./mvnw" ]; then
            build_command="./mvnw"
            codiqo::log "using the project's Maven wrapper (./mvnw)."
        else
            build_command="mvn"
        fi
    fi
    label="maven command    "
fi
#
# A plain mvn is installed by a later step when maven-version is set, so a runner without Maven
# of its own is not an error yet.
#
if [ "$build_command" = "mvn" ] && [ -n "${CODIQO_IN_MAVEN_VERSION:-}" ]; then
    codiqo::log "using Maven ${CODIQO_IN_MAVEN_VERSION}, installed by a later step."
elif ! command -v "$build_command" > /dev/null 2>&1 && [ ! -x "$build_command" ]; then
    codiqo::die "$label '$build_command' was not found on PATH and is not an executable file."
fi

# --------------------------------------------------------- build arguments and user properties

#
# One argument per line. Whitespace splitting is kept only for a single-line value, so
# `maven-args: '-T 1C -Dfoo=bar'` keeps working while a multi-line value can carry paths
# containing spaces.
#
# Tool-aware for the same reason the properties below are: the two tools do not share a flag
# grammar. `-ntp` is not a Gradle option at all, and `-Pci` is a profile to Maven but a project
# property to Gradle — so passing maven-args to Gradle would either abort the build or silently
# mean something else.
#
args_file="$CODIQO_WORK_DIR/build-args"
: > "$args_file"
if [ "$build_tool" = "gradle" ]; then
    raw_args="${CODIQO_IN_GRADLE_ARGS:-}"
else
    raw_args="${CODIQO_IN_MAVEN_ARGS:-}"
fi
if [ -n "$raw_args" ]; then
    case "$raw_args" in
        *"
"*)
            printf '%s\n' "$raw_args" | while IFS= read -r line; do
                trimmed="${line#"${line%%[![:space:]]*}"}"
                trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
                case "$trimmed" in '' | '#'*) continue ;; esac
                printf '%s\n' "$trimmed" >> "$args_file"
            done
            ;;
        *)
            # word splitting is wanted, globbing is not: `--tests *Test` must not match workspace files
            set -f
            # shellcheck disable=SC2086 # deliberate word splitting of a single-line value
            for word in $raw_args; do printf '%s\n' "$word" >> "$args_file"; done
            set +f
            ;;
    esac
fi

#
# key=value per line, split at the FIRST '=' so values may contain '='. Emitted as
# individual -Dkey=value elements so a value containing spaces survives.
#
#
# One file, whichever tool is driving: only one of the two inputs can be in play per run, and the
# only difference downstream is the flag each tool spells its user properties with.
#
props_file="$CODIQO_WORK_DIR/build-props"
: > "$props_file"
if [ "$build_tool" = "gradle" ]; then
    props_input="${CODIQO_IN_GRADLE_PROJECT_PROPERTIES:-}"
    props_label="gradle-project-properties"
    props_flag="-P"
else
    props_input="${CODIQO_IN_MAVEN_USER_PROPERTIES:-}"
    props_label="maven-user-properties"
    props_flag="-D"
fi
if [ -n "$props_input" ]; then
    printf '%s\n' "$props_input" | while IFS= read -r line; do
        trimmed="${line#"${line%%[![:space:]]*}"}"
        trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
        case "$trimmed" in '' | '#'*) continue ;; esac
        case "$trimmed" in
            *=*) : ;;
            *)
                codiqo::error "$props_label line '$trimmed' is not key=value."
                exit 1
                ;;
        esac
        key="${trimmed%%=*}"
        case "$key" in
            *[[:space:]]* | '')
                codiqo::error "$props_label key '$key' is empty or contains whitespace."
                exit 1
                ;;
        esac
        printf -- '%s%s\n' "$props_flag" "$trimmed" >> "$props_file"
    done
fi

# -------------------------------------------------------------------------------------- logs

#
# Refused here rather than where they are used: an interval of 0 prints status lines without a pause,
# and a line count `tail` cannot read fails the submit step before it reports its counts.
#
heartbeat_interval="${CODIQO_IN_HEARTBEAT_INTERVAL:-30}"
case "$heartbeat_interval" in
    *[!0-9]* | 0*) codiqo::die "heartbeat-interval-seconds must be a whole number greater than zero, got '$heartbeat_interval'." ;;
esac
tail_lines="${CODIQO_IN_TAIL_LINES:-400}"
case "$tail_lines" in
    *[!0-9]*) codiqo::die "maven-step-tail-lines must be a whole number, got '$tail_lines'." ;;
esac

# ------------------------------------------------------------------------------------ exports

codiqo::export CODIQO_WORK_DIR "$CODIQO_WORK_DIR"
codiqo::export CODIQO_LOGS_DIR "$CODIQO_LOGS_DIR"
codiqo::export CODIQO_COMMIT_WINDOW "$commit_window"
codiqo::export CODIQO_PER_COMMIT_TIMEOUT_MINUTES "$per_commit_minutes"
codiqo::export CODIQO_PER_COMMIT_TIMEOUT_SECONDS "$((per_commit_minutes * 60))"
codiqo::export CODIQO_BUILD_TIMEOUT_MINUTES "$build_timeout_minutes"
codiqo::export CODIQO_TEST_TIMEOUT_MINUTES "$test_timeout_minutes"
codiqo::export CODIQO_PER_TEST_TIMEOUT_MINUTES "$per_test_minutes"
codiqo::export CODIQO_BRANCH "$branch"
codiqo::export CODIQO_BUILD_TOOL "$build_tool"
codiqo::export CODIQO_REVIEW "$review"
codiqo::export CODIQO_REVIEW_TIMEOUT_MINUTES "$review_timeout_minutes"
#
# `-` rather than `:-`: the composite action always sets this variable, so an empty value is the
# documented way to analyse without running tests. `:-` would substitute on empty too and quietly
# reinstate `test`, making that opt-out unreachable. Newlines collapse to spaces because the export
# travels through GITHUB_ENV as a single KEY=value line, which a block scalar would break.
#
gradle_tasks=$(printf '%s' "${CODIQO_IN_GRADLE_TASKS-test}" | tr '\n' ' ')
codiqo::export CODIQO_GRADLE_TASKS "$gradle_tasks"
codiqo::export CODIQO_BUILD_CMD "$build_command"
codiqo::export CODIQO_HEARTBEAT_INTERVAL "$heartbeat_interval"
codiqo::export CODIQO_TAIL_LINES "$tail_lines"
codiqo::export CODIQO_MISSING_FILE "$CODIQO_WORK_DIR/missing-analyses.txt"
codiqo::export CODIQO_METADATA_FILE "$CODIQO_WORK_DIR/index-metadata.properties"

#
# Maven runs the analysis in its own JVM, so an unsized heap is a quarter of the runner's RAM: enough
# for most projects, and a silent OutOfMemoryError in copy-paste detection or diagnostics for a large
# one, which then fails every scheduled run on the same commit. Half is what the largest projects
# analysed so far needed, on 16 GB and 31 GB runners alike; three quarters let the analysis, the
# language server and the forked build together exhaust the runner, which is then lost rather than
# one JVM failing. A percentage rather than an -Xmx follows the runner's size, container limits
# included, and any -Xmx the project sets (here or in .mvn/jvm.config) still takes precedence.
#
DEFAULT_HEAP_OPTS="-XX:MaxRAMPercentage=50"
#
# One line, since the export is a single KEY=value line: from a block scalar, everything after the
# first newline, the default heap included, became an environment variable of its own.
#
effective_maven_opts=$(printf '%s' "${CODIQO_IN_MAVEN_OPTS:-${MAVEN_OPTS:-}}")
effective_maven_opts="${effective_maven_opts//$'\n'/ }"
heap_limit="as set in MAVEN_OPTS"
if [ "$build_tool" = "maven" ] && ! grep -qE -- '-Xmx|MaxHeapSize|MaxRAMPercentage|MaxRAM=' <<< "$effective_maven_opts"; then
    effective_maven_opts="${effective_maven_opts:+$effective_maven_opts }$DEFAULT_HEAP_OPTS"
    heap_limit="$DEFAULT_HEAP_OPTS (the default: half this runner's memory)"
fi
if [ "$effective_maven_opts" != "${MAVEN_OPTS:-}" ]; then
    codiqo::export MAVEN_OPTS "$effective_maven_opts"
fi

codiqo::group "resolved codiqo configuration"
codiqo::log "plugin version   : ${CODIQO_IN_VERSION:-unset}"
codiqo::log "api url          : ${CODIQO_IN_API_URL:-default}"
codiqo::log "build tool       : $build_tool"
codiqo::log "$label: $build_command"
codiqo::log "branch           : ${branch:-<auto-detect>}"
codiqo::log "commit window    : $commit_window"
codiqo::log "per-commit limit : ${per_commit_minutes}m"
codiqo::log "build limit      : ${build_timeout_minutes}m"
codiqo::log "test limit       : ${test_timeout_minutes}m"
codiqo::log "per-test limit   : ${per_test_minutes}m (0 = disabled)"
codiqo::log "local review     : $review"
if [ "$build_tool" = "maven" ]; then
    codiqo::log "maven heap       : $heap_limit"
fi
codiqo::log "extra args       : $(wc -l < "$args_file" | tr -d ' ') line(s)"
codiqo::log "user properties  : $(wc -l < "$props_file" | tr -d ' ') line(s)"
codiqo::endgroup
