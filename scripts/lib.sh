# shellcheck shell=bash
#
# Shared helpers for the Codiqo action. Sourced by every script; never executed directly.
#
# Portability: the heartbeat reads /proc, so CPU and memory columns are Linux-only and
# degrade to "n/a" elsewhere. Everything else works on bash 3.2, which is why array files
# are read with a `while read` loop rather than `mapfile` (absent before bash 4).

#
# The scripts find each other relative to this file rather than through $GITHUB_ACTION_PATH, which only
# GitHub sets: the GitLab template runs the same scripts from a copy it downloads (scripts/run.sh).
#
CODIQO_ACTION_PATH="${CODIQO_ACTION_PATH:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
CODIQO_LOGS_DIR="${CODIQO_LOGS_DIR:-${RUNNER_TEMP:-/tmp}/step-logs}"
CODIQO_WORK_DIR="${CODIQO_WORK_DIR:-${RUNNER_TEMP:-/tmp}/codiqo}"

#
# Snapshot repositories of codiqo's own dependencies, added with the plugin's (manage-plugin-repository): while
# codiqo is a snapshot it may depend on one, when the fix it needs is not in a release. Each entry is
# <id>=<url>|<Maven group served from it>. An entry goes once codiqo is back on a release of that dependency.
#
# shellcheck disable=SC2034 # read by prepare-maven.sh and prepare-gradle.sh
CODIQO_DEPENDENCY_SNAPSHOT_REPOSITORIES=(
    "lombok-edge=https://projectlombok.org/edge-releases|org.projectlombok"
)

#
# GitHub Actions turns workflow commands (::warning::, ::group::) in the log into annotations and
# collapsible groups, and carries exports, outputs and PATH additions from one step to the next through
# files it names in GITHUB_ENV, GITHUB_OUTPUT and GITHUB_PATH. GitLab CI has neither: its log folds
# sections marked with section_start/section_end, and scripts/run.sh runs every step in one job, naming
# the files itself in the CODIQO_* variables below, which win over GitHub's. Anything that is not GitLab
# keeps GitHub's form, so a script run by hand or by the action's own tests prints what it always did.
#
codiqo::on_gitlab() { [ "${GITLAB_CI:-}" = "true" ]; }

codiqo::log() { printf '%s\n' "$*"; }
codiqo::warn() {
    if codiqo::on_gitlab; then
        printf '\033[33mWARNING: %s\033[0m\n' "$*"
    else
        printf '::warning::%s\n' "$*"
    fi
}
codiqo::error() {
    if codiqo::on_gitlab; then
        printf '\033[31mERROR: %s\033[0m\n' "$*"
    else
        printf '::error::%s\n' "$*"
    fi
}
codiqo::group() {
    if codiqo::on_gitlab; then
        CODIQO_SECTION="codiqo_${RANDOM}_$(date +%s)"
        printf '\033[0Ksection_start:%s:%s[collapsed=true]\r\033[0K%s\n' "$(date +%s)" "$CODIQO_SECTION" "$*"
    else
        printf '::group::%s\n' "$*"
    fi
}
codiqo::endgroup() {
    if codiqo::on_gitlab; then
        printf '\033[0Ksection_end:%s:%s\r\033[0K\n' "$(date +%s)" "${CODIQO_SECTION:-codiqo}"
    else
        printf '::endgroup::\n'
    fi
}
codiqo::die() {
    codiqo::error "$*"
    exit 1
}
codiqo::output() {
    local file="${CODIQO_OUTPUT_FILE:-${GITHUB_OUTPUT:-}}"
    if [ -n "$file" ]; then
        printf '%s=%s\n' "$1" "$2" >> "$file"
    fi
}
codiqo::export() {
    local file="${CODIQO_ENV_FILE:-${GITHUB_ENV:-}}"
    if [ -n "$file" ]; then
        printf '%s=%s\n' "$1" "$2" >> "$file"
    fi
    export "$1=$2"
}
codiqo::add_path() {
    local file="${CODIQO_PATH_FILE:-${GITHUB_PATH:-}}"
    if [ -n "$file" ]; then
        printf '%s\n' "$1" >> "$file"
    fi
    export PATH="$1:$PATH"
}

#
# The branch the run was started for: a pull or merge request's source branch, else the pushed or
# scheduled branch. Nothing for a tag, whose ref names no branch to attribute the index to.
#
codiqo::ci_branch() {
    if codiqo::on_gitlab; then
        printf '%s' "${CI_MERGE_REQUEST_SOURCE_BRANCH_NAME:-${CI_COMMIT_BRANCH:-}}"
        return 0
    fi
    case "${GITHUB_EVENT_NAME:-}" in
        pull_request | pull_request_target) printf '%s' "${GITHUB_HEAD_REF:-}" ;;
        *)
            case "${GITHUB_REF:-}" in
                refs/heads/*) printf '%s' "${GITHUB_REF_NAME:-}" ;;
            esac
            ;;
    esac
}
codiqo::ci_change_request() {
    if codiqo::on_gitlab; then
        [ -n "${CI_MERGE_REQUEST_IID:-}" ]
        return
    fi
    case "${GITHUB_EVENT_NAME:-}" in
        pull_request | pull_request_target) return 0 ;;
    esac
    return 1
}

#
# What a user changes so the job checks out every commit, in the platform's own words.
#
codiqo::full_history_hint() {
    if codiqo::on_gitlab; then
        printf '%s' 'set GIT_DEPTH: "0" on the job (the Codiqo template does)'
    else
        printf '%s' 'set fetch-depth: 0 on actions/checkout'
    fi
}

#
# Read a file of one-per-line values into the named array. Blank lines and lines whose
# first non-space character is '#' are skipped. A missing file yields an empty array
# rather than an error, so callers need no existence check. Callers still declare the
# array first (name=()): the eval below assigns it out of the linter's sight, and from
# version 0.11 (ubuntu-26.04 runners) ShellCheck reports every later use as unassigned (SC2154).
#
codiqo::read_lines_into() {
    local target="$1" file="$2" line
    eval "$target=()"
    if [ ! -f "$file" ]; then
        return 0
    fi
    while IFS= read -r line || [ -n "$line" ]; do
        case "$line" in
            '' | '#'*) continue ;;
        esac
        eval "$target+=(\"\$line\")"
    done < "$file"
}

#
# Copies build output to the live log without the job's secrets. GitHub masks its own log, the passwords
# inside settings-xml included (prepare-maven.sh). GitLab masks only the values of masked variables, not a
# password inside the settings.xml of a File variable. When the redaction cannot run, the text is withheld.
# Give it a whole log and cut the result: a secret of several lines is not recognised once it is cut.
#
codiqo::scrub() {
    if ! codiqo::on_gitlab; then
        cat
        return 0
    fi
    CODIQO_SETTINGS_XML="${CODIQO_IN_SETTINGS_XML:-}" python3 "$CODIQO_ACTION_PATH/scripts/redact-logs.py" --filter \
        || codiqo::warn "build output could not be redacted and is not shown." >&2
}

#
# Moves a freshly unpacked tool to its final directory. Each job unpacks into a directory of its own beside
# it, so one killed halfway leaves no partial install to reuse. Jobs that share a tool cache take turns under
# a file lock, which the system releases with the process: the first complete install stays, since another job
# may be running it already, and a later one is discarded. Python, because mv puts a directory inside an
# existing one instead of failing, and flock is missing on some images. What killed jobs left goes after a day.
#
#   codiqo::install_unpacked <unpacked directory> <final directory> <path of its executable>
#
codiqo::install_unpacked() {
    python3 -I - "$1" "$2" "$3" << 'PY'
import fcntl, os, shutil, sys, time

unpacked, final, executable = sys.argv[1:]
parent = os.path.dirname(final)
with open(os.path.join(parent, ".install.lock"), "w") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    if not os.access(os.path.join(final, executable), os.X_OK):
        shutil.rmtree(final, ignore_errors=True)
        os.rename(unpacked, final)
    shutil.rmtree(unpacked, ignore_errors=True)
    for name in os.listdir(parent):
        path = os.path.join(parent, name)
        if name.startswith(".unpack.") and os.path.isdir(path) and time.time() - os.path.getmtime(path) > 86400:
            shutil.rmtree(path, ignore_errors=True)
sys.exit(not os.access(os.path.join(final, executable), os.X_OK))
PY
}

#
# Emit the tail of a log, used on failure. Kept separate so the three failure branches in
# run_step read the same.
#
codiqo::tail_log() {
    local log="$1" lines="${2:-${CODIQO_TAIL_LINES:-400}}"
    if [ ! -f "$log" ]; then
        codiqo::log "  (no log at $log)"
        return 0
    fi
    codiqo::log "=========================================================="
    codiqo::log "       last $lines lines of $(basename "$log")"
    codiqo::log "=========================================================="
    codiqo::scrub < "$log" | tail -n "$lines"
}

#
# Build output is redirected to a file so the heartbeat stays readable, which would
# otherwise hide the plugin's own diagnostics. The two that matter most in practice are the
# "deepen the clone" warning (a shallow checkout silently analyses nothing) and the
# "time-machine is not loaded in the host Maven" warning, so re-surface those lines.
#
# The grammar is the build tool's, not codiqo's. Maven prefixes every line with its level;
# Gradle prints a warn message bare, so anchoring on Maven's [WARNING] matched nothing on a
# Gradle log and swallowed the very warnings this exists to surface. Gradle logs are matched
# on the plugin's own "codiqo:" prefix plus the forked worker's slf4j-simple levels.
#
codiqo::_log_line_pattern() {
    if [ "${CODIQO_BUILD_TOOL:-maven}" = "gradle" ]; then
        printf '%s' '^(WARN|ERROR)[[:space:]]|^codiqo: '
    else
        printf '%s' '^\[(WARNING|ERROR)\]'
    fi
}

codiqo::emit_log_warnings() {
    local log="$1" limit="${2:-40}" found pattern
    if [ ! -f "$log" ]; then
        return 0
    fi
    pattern=$(codiqo::_log_line_pattern)
    # -a: one byte a test printed that is no text makes grep report "binary file matches" in place of the lines
    found=$(grep -a -c -E "$pattern" "$log" 2>/dev/null || true)
    if [ -z "$found" ] || [ "$found" = "0" ]; then
        return 0
    fi
    codiqo::group "$(basename "$log"): $found flagged line(s) (last $limit)"
    codiqo::scrub < "$log" | grep -a -E "$pattern" | tail -n "$limit" || true
    codiqo::endgroup
}

#
# The language-server version the plugin named while indexing, or nothing when the file is absent or
# names none. sed rather than grep: a grep without a match fails its pipeline, which under
# `set -euo pipefail` ended the calling script without a message.
#
codiqo::resolved_jdtls_version() {
    if [ -f "$CODIQO_METADATA_FILE" ]; then
        sed -n -E 's/^jdtlsVersion=([A-Za-z0-9._-]+)$/\1/p' "$CODIQO_METADATA_FILE" | tail -1
    fi
}

#
# Did a repository refuse the build with HTTP 429 (Too Many Requests)? Maven Central throttles
# busy addresses, and a hosted runner shares its address with everyone else's jobs, so a long
# backfill can be cut off partway. The patterns are the transport errors of each tool that fetches
# artifacts: Gradle's dependency resolver, Maven's resolver ("status code:") and its older wagon
# ("Return code is:"), the JDK's URLConnection under the Gradle and Maven wrappers, and curl. They
# are anchored on the transfer error rather than a bare "429" or "Too Many Requests", which a test
# suite exercising its own HTTP client may well log.
#
CODIQO_RATE_LIMIT_PATTERN='Received status code 429 from server|status code: 429|Return code is: 429|HTTP response code: 429|returned error: 429'

codiqo::rate_limited() {
    local log="$1"
    if [ ! -f "$log" ]; then
        return 1
    fi
    grep -q -a -E "$CODIQO_RATE_LIMIT_PATTERN" "$log" 2> /dev/null
}

#
# Download a URL to a file, waiting out a rate limit or a server error instead of failing on the
# first one. curl's own --retry gave up after about fifteen seconds of fixed pauses, far shorter
# than Maven Central's throttling lasts, and its message could not tell a rate limit from a version
# that does not exist.
#
# Only a response worth repeating is retried: 408, 429, any 5xx, and 000 (no response at all: DNS,
# a refused connection, a reset). A 404 is final at once. The pauses come from
# CODIQO_DOWNLOAD_RETRY_DELAYS, seconds separated by spaces, one retry each; a longer Retry-After
# from the server wins, capped at five minutes. CODIQO_DOWNLOAD_STATUS holds the last HTTP status,
# so on failure the caller can say what went wrong.
#
codiqo::download() {
    local url="$1" out="$2" status rc attempt=1 delay retry_after headers
    local delays="${CODIQO_DOWNLOAD_RETRY_DELAYS:-15 30 60 120}"
    local -a pauses
    read -r -a pauses <<< "$delays"
    headers="$out.headers"
    CODIQO_DOWNLOAD_STATUS=""
    while :; do
        rc=0
        status=$(curl -fsSL --connect-timeout 30 -D "$headers" -o "$out" -w '%{http_code}' "$url") || rc=$?
        CODIQO_DOWNLOAD_STATUS="${status:-000}"
        if [ "$rc" -eq 0 ]; then
            rm -f "$headers"
            return 0
        fi
        case "$CODIQO_DOWNLOAD_STATUS" in
            000 | 408 | 429 | 5??) ;;
            *)
                rm -f "$headers"
                return 1
                ;;
        esac
        if [ "$attempt" -gt "${#pauses[@]}" ]; then
            rm -f "$headers"
            return 1
        fi
        delay="${pauses[$((attempt - 1))]}"
        #
        # Only the delta-seconds form; an HTTP-date is rare from a repository and not worth parsing
        # in bash. With -L the file holds every hop's headers, and the last one is the response that
        # failed.
        #
        retry_after=$(tr -d '\r' < "$headers" 2> /dev/null | awk 'tolower($1) == "retry-after:" { v = $2 } END { print v }')
        case "$retry_after" in
            '' | *[!0-9]*) ;;
            *)
                if [ "$retry_after" -gt 300 ]; then retry_after=300; fi
                if [ "$retry_after" -gt "$delay" ]; then delay="$retry_after"; fi
                ;;
        esac
        codiqo::log "  HTTP $CODIQO_DOWNLOAD_STATUS from $url; retry $attempt of ${#pauses[@]} in ${delay}s."
        sleep "$delay"
        attempt=$((attempt + 1))
    done
}

#
# A Gradle or Java version as one comparable integer: 8.14.1 is 8014001, and a pre-release such as
# 8.14-rc-1 counts as its release, 8014000. Prints nothing, and fails, for anything else.
#
codiqo::_version_number() {
    printf '%s\n' "$1" | awk -F '[.-]' '
        $1 ~ /^[0-9]+$/ {
            printf "%d\n", $1 * 1000000 + ($2 ~ /^[0-9]+$/ ? $2 : 0) * 1000 + ($3 ~ /^[0-9]+$/ ? $3 : 0)
            found = 1
        }
        END { exit !found }'
}

#
# The Java major of a JDK home, from its release file (JAVA_VERSION="25.0.5"), else from java
# -version; 1.8.0_x reads as 8. Prints nothing when it cannot tell.
#
codiqo::java_major() {
    local home="$1" version
    version=$(sed -n 's/^JAVA_VERSION="\([^"]*\)".*/\1/p' "$home/release" 2> /dev/null | head -1)
    if [ -z "$version" ] && [ -x "$home/bin/java" ]; then
        version=$("$home/bin/java" -version 2>&1 | awk -F '"' '/version/ { print $2; exit }')
    fi
    case "$version" in
        1.*) version="${version#1.}" ;;
    esac
    version="${version%%[!0-9]*}"
    printf '%s' "$version"
}

#
# The Gradle release a checkout's wrapper pins, from the distributionUrl in
# gradle/wrapper/gradle-wrapper.properties (gradle-8.14.1-bin.zip is 8.14.1). Prints nothing when
# the checkout has no wrapper or names a distribution in some other form.
#
codiqo::gradle_wrapper_version() {
    local props="${1:-gradle/wrapper/gradle-wrapper.properties}"
    if [ ! -f "$props" ]; then
        return 0
    fi
    sed -n -E 's/^distributionUrl=.*gradle-([0-9][0-9A-Za-z.-]*)-(bin|all)\.zip[[:space:]]*$/\1/p' "$props" | head -1 || true
}

#
# The newest Java a Gradle release can run on, after the "Support for running Gradle" column of
# Gradle's compatibility matrix (docs.gradle.org/current/userguide/compatibility.html), one entry
# per Java release as JAVA:FIRST_GRADLE. A release at or past the last entry prints nothing: Gradle
# adds support for a new Java in a later release, so the table cannot know a newer Gradle's limit,
# and a newer Gradle is never held back to an older JDK. Extend the table when Gradle supports a
# new Java. Below the first entry (Gradle before 7.3) it prints 16.
#
CODIQO_GRADLE_JAVA_SUPPORT="27:9.8.0 26:9.4.0 25:9.1.0 24:8.14 23:8.10 22:8.8 21:8.5 20:8.3 19:7.6 18:7.5 17:7.3"

codiqo::gradle_max_java() {
    local version entry java first newest=yes
    version=$(codiqo::_version_number "$1") || return 0
    for entry in $CODIQO_GRADLE_JAVA_SUPPORT; do
        java="${entry%%:*}"
        first=$(codiqo::_version_number "${entry#*:}")
        if [ "$version" -ge "$first" ]; then
            if [ "$newest" = "no" ]; then
                printf '%s' "$java"
            fi
            return 0
        fi
        newest=no
    done
    printf '16'
}

#
# The newest JDK installed beside the build's own whose Java major lies in [lowest, highest], from
# the JAVA_HOME_<major>_<arch> variables that GitHub's runner images and actions/setup-java set
# for every JDK they install, and the language server's JDK, which setup-jdk.sh downloads on GitLab
# without such a variable. Each candidate is checked against its own release file rather than
# trusted by name. Prints nothing when none fits.
#
codiqo::installed_jdk() {
    local lowest="$1" highest="$2" best="" best_major=0 line major home
    while IFS= read -r line; do
        home="${line#*=}"
        if [ -z "$home" ]; then
            continue
        fi
        major=$(codiqo::java_major "$home")
        case "$major" in
            '' | *[!0-9]*) continue ;;
        esac
        if [ ! -x "$home/bin/java" ] || [ "$major" -lt "$lowest" ] || [ "$major" -gt "$highest" ]; then
            continue
        fi
        if [ "$major" -gt "$best_major" ]; then
            best="$home"
            best_major="$major"
        fi
    done < <(env | grep -E '^JAVA_HOME_[0-9]+_[A-Za-z0-9]+=' || true; printf 'CODIQO_IN_JDTLS_JAVA_HOME=%s\nCODIQO_IN_JAVA_HOME=%s\n' "${CODIQO_IN_JDTLS_JAVA_HOME:-}" "${CODIQO_IN_JAVA_HOME:-}")
    printf '%s' "$best"
}

#
# The oldest Java codiqo's own code runs on: codiqo-maven-plugin, the Gradle plugin that every commit's Gradle
# daemon loads, the analysis worker and the language server are compiled for Java 25. The analysed project's
# own build can stay on an older JDK, down to CODIQO_BUILD_MIN_JAVA: codiqo's test agent and Maven extensions
# run inside that build, and are compiled for Java 21.
#
CODIQO_PLUGIN_MIN_JAVA=25
# read by the scripts that source this library, which shellcheck does not follow back
# shellcheck disable=SC2034
CODIQO_BUILD_MIN_JAVA=21

#
# How many missing commits the Gradle index asks the server for when it filters them itself (index-commits.sh):
# the most the server returns (the limit parameter's maximum in codiqo's API), far more than max-commits-per-run,
# so the commits it drops hide the ones after them only past that many.
#
# shellcheck disable=SC2034 # read by index-commits.sh
CODIQO_GRADLE_LISTING_LIMIT=16384

#
# The project property that names the build JDK's release when Gradle runs on another JDK, which the init script
# (prepare-gradle.sh) makes the toolchain of every Java project that declares none.
#
CODIQO_GRADLE_TOOLCHAIN_PROPERTY="codiqo.action.buildJavaRelease"

#
# The project property that lets one Gradle invocation, the first of the job (index-commits.sh), check the
# repositories for a newer snapshot of the Codiqo plugin; the init script (prepare-gradle.sh) keeps every later one on
# what that call resolved.
#
# shellcheck disable=SC2034 # read by index-commits.sh and prepare-gradle.sh
CODIQO_GRADLE_REFRESH_PROPERTY="codiqo.action.refreshPlugin"

#
# The time machine's property that keeps Codiqo's own snapshot builds for the job. Every Maven call that runs the plugin
# passes the job's lock file (CODIQO_SNAPSHOT_LOCK, emptied by prepare-time-machine.sh): the first call to resolve a
# Codiqo snapshot appends the build it took, and every later call takes that build.
#
# shellcheck disable=SC2034 # read by index-commits.sh and submit-analyses.sh
CODIQO_SNAPSHOT_LOCK_PROPERTY="codiqo.timemachine.snapshotLock"

#
# Maven's resolver property that copies each timestamped snapshot it resolves over the artifact's -SNAPSHOT.jar, which
# is the file it then hands out. The calls that pass the lock turn it off. A project that depends on a Codiqo artifact
# itself resolves that dependency to the newest build, while the plugin keeps the job's build, and both read the same
# -SNAPSHOT.jar: in a real run after a second publish, the project's dependency named build 2 while its file held
# build 1, the plugin's. Off, each reads its own timestamped file. prepare-time-machine.sh turns it off too, so the
# extension's class path names its timestamped jar.
#
# shellcheck disable=SC2034 # read by prepare-time-machine.sh, index-commits.sh and submit-analyses.sh
CODIQO_SNAPSHOT_NORMALIZATION_PROPERTY="aether.artifactResolver.snapshotNormalization"

#
# The JDK choose-maven-jdk.sh chose for Maven when the build's JDK is older than the plugin's Java. It applies to
# the action's own scripts only, here, rather than by moving JAVA_HOME for the whole job: the caller's later steps
# keep the JDK java-version installed. Only JAVA_HOME moves, which mvn and ./mvnw start on: each commit's fork
# inherits PATH, and a build step that runs the java on PATH keeps the build's JDK.
#
if [ "${CODIQO_BUILD_TOOL:-maven}" != "gradle" ] && [ -n "${CODIQO_MAVEN_JAVA_HOME:-}" ]; then
    export JAVA_HOME="$CODIQO_MAVEN_JAVA_HOME"
fi

#
# The JDK the build uses: JAVA_HOME, else the home of the java on PATH (a self-hosted runner or a GitLab image may set
# no JAVA_HOME), else nothing.
#
codiqo::build_java_home() {
    if [ -n "${JAVA_HOME:-}" ]; then
        printf '%s' "$JAVA_HOME"
    elif command -v java > /dev/null 2>&1; then
        java -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java.home = //p' | head -n 1 || true
    fi
}

#
# The JDK that runs the checked-out commit's own Gradle wrapper. Each commit builds with the Gradle
# release it pins, and that Gradle's daemon loads the codiqo Gradle plugin, so the wrapper needs a JDK
# both can run on: Java 25 or newer for the plugin, and no newer than the Gradle release supports, since
# a Gradle release runs only on the Java releases that predate it (Gradle 8.14.1 fails on JDK 25 before
# configuring anything, "Unsupported class file major version 69"). A Gradle release older than 9.1 runs
# on no Java the plugin runs on, so such a commit cannot be analysed at all: CODIQO_GRADLE_UNSUPPORTED says
# why, and the caller skips the commit rather than fail on it.
#
# When the build JDK (JAVA_HOME) is outside that range, the wrapper runs on the newest installed JDK in it.
# Moving JAVA_HOME takes the build JDK out of Gradle's toolchain auto-detection, which counts JAVA_HOME as a
# source, so it is named to Gradle as an installation again, beside any the project names itself: the code
# still compiles and tests on the JDK its toolchain asks for. It is a -P property because Gradle's toolchain
# detection reads that form and ignores -Dorg.gradle.java.installations.paths. The analysis worker would
# run on the daemon's JDK, so it is kept on a build JDK too new for the commit's Gradle, unless java-home
# already chose one; a build JDK older than Java 25 cannot run it, so the worker then stays on the daemon's.
# A Gradle on PATH (no ./gradlew), or a wrapper whose release cannot be read, has no known limit: it only moves
# when the build JDK is older than the plugin's Java. A project that declares daemon JVM criteria
# (gradle/gradle-daemon-jvm.properties) chooses Gradle's JDK itself and is left alone, with a warning when the
# criteria ask for a Java older than the plugin's.
#
# Sets CODIQO_GRADLE_LAUNCH, the command prefix that starts Gradle; CODIQO_GRADLE_JAVA_ARGS, the arguments
# that go with it; CODIQO_GRADLE_NOTE, the line explaining the choice, prefixed "warn:" when no JDK fits;
# and CODIQO_GRADLE_UNSUPPORTED, empty unless the commit pins a Gradle release the plugin cannot run on.
# Callers declare the two arrays first (name=()), as for read_lines_into.
#
# the arrays are read by the scripts that source this library, which shellcheck does not follow back
# shellcheck disable=SC2034
codiqo::choose_gradle_java() {
    local label="$1" wrapper="" highest="" gradle_name build_home build_major criteria_java gradle_home gradle_major project_paths properties paths
    CODIQO_GRADLE_LAUNCH=("$CODIQO_BUILD_CMD")
    CODIQO_GRADLE_JAVA_ARGS=()
    CODIQO_GRADLE_NOTE=""
    CODIQO_GRADLE_UNSUPPORTED=""
    if [ "$CODIQO_BUILD_CMD" = "./gradlew" ]; then
        wrapper=$(codiqo::gradle_wrapper_version)
    fi
    if [ -n "$wrapper" ]; then
        highest=$(codiqo::gradle_max_java "$wrapper")
        gradle_name="Gradle $wrapper"
    else
        gradle_name="$CODIQO_BUILD_CMD"
    fi
    if [ -n "$highest" ] && [ "$highest" -lt "$CODIQO_PLUGIN_MIN_JAVA" ]; then
        CODIQO_GRADLE_UNSUPPORTED="$label pins Gradle $wrapper, which runs on Java $highest at most, while the codiqo Gradle plugin needs Java $CODIQO_PLUGIN_MIN_JAVA or newer (Gradle 9.1 or newer)"
        return 0
    fi
    if [ -f gradle/gradle-daemon-jvm.properties ]; then
        criteria_java=$(sed -n 's/^[[:space:]]*toolchainVersion[[:space:]]*=[[:space:]]*\([0-9][0-9]*\).*/\1/p' gradle/gradle-daemon-jvm.properties | tail -1)
        if [ -n "$criteria_java" ] && [ "$criteria_java" -lt "$CODIQO_PLUGIN_MIN_JAVA" ]; then
            CODIQO_GRADLE_NOTE="warn:$label asks for a Gradle daemon on Java $criteria_java (gradle/gradle-daemon-jvm.properties), but the codiqo Gradle plugin needs Java $CODIQO_PLUGIN_MIN_JAVA or newer, so its build is expected to fail. Raise toolchainVersion to $CODIQO_PLUGIN_MIN_JAVA or newer."
        fi
        return 0
    fi
    build_home=$(codiqo::build_java_home)
    if [ -z "$build_home" ]; then
        return 0
    fi
    build_major=$(codiqo::java_major "$build_home")
    if [ -z "$build_major" ]; then
        return 0
    fi
    if [ "$build_major" -ge "$CODIQO_PLUGIN_MIN_JAVA" ] && { [ -z "$highest" ] || [ "$build_major" -le "$highest" ]; }; then
        CODIQO_GRADLE_NOTE="$gradle_name runs on the build JDK $build_major."
        return 0
    fi
    #
    # A Gradle whose release is unknown (on PATH, or a wrapper the pattern cannot read) may be one that does not run
    # on the newest Java yet, so it gets the oldest Java the plugin runs on when one is installed.
    #
    if [ -n "$highest" ]; then
        gradle_home=$(codiqo::installed_jdk "$CODIQO_PLUGIN_MIN_JAVA" "$highest")
    else
        gradle_home=$(codiqo::installed_jdk "$CODIQO_PLUGIN_MIN_JAVA" "$CODIQO_PLUGIN_MIN_JAVA")
        if [ -z "$gradle_home" ]; then
            gradle_home=$(codiqo::installed_jdk "$CODIQO_PLUGIN_MIN_JAVA" 999)
        fi
    fi
    if [ -z "$gradle_home" ]; then
        CODIQO_GRADLE_NOTE="warn:$label runs $gradle_name, and no JDK from Java $CODIQO_PLUGIN_MIN_JAVA to ${highest:-the newest} is installed as JAVA_HOME_<version>_<arch> or as the language server's JDK to run it and the codiqo Gradle plugin on; the build JDK is Java $build_major. Install one (jdtls-java-version installs Java 25 for the language server) so the build can start."
        return 0
    fi
    gradle_major=$(codiqo::java_major "$gradle_home")
    paths="$build_home"
    #
    # The command line's value replaces the one in the project's and in Gradle's user home gradle.properties, so both
    # are kept beside the build JDK.
    #
    for properties in "${GRADLE_USER_HOME:-$HOME/.gradle}/gradle.properties" gradle.properties; do
        if [ -f "$properties" ]; then
            project_paths=$(sed -n 's/^[[:space:]]*org\.gradle\.java\.installations\.paths[[:space:]]*[=:][[:space:]]*//p' "$properties" | tail -1 || true)
            if [ -n "$project_paths" ]; then
                paths="$paths,$project_paths"
            fi
        fi
    done
    CODIQO_GRADLE_LAUNCH=(env "JAVA_HOME=$gradle_home" "$CODIQO_BUILD_CMD")
    CODIQO_GRADLE_JAVA_ARGS=("-Porg.gradle.java.installations.paths=$paths")
    if [ "$build_major" -lt "$CODIQO_PLUGIN_MIN_JAVA" ]; then
        #
        # A project that declares no toolchain compiles and tests on the JDK Gradle runs on, so the init script
        # (prepare-gradle.sh) gives it the build JDK's release as its toolchain: it builds on the JDK it was given, as
        # it did when Gradle ran there, and not on a newer one that its older compiler plugins or mocking libraries
        # may not support. Only when Gradle moves up: moved down, onto an older JDK than the build's, the pin would
        # also reach buildSrc and included build logic, whose classes the older Gradle JVM then cannot load.
        #
        CODIQO_GRADLE_JAVA_ARGS+=("-P$CODIQO_GRADLE_TOOLCHAIN_PROPERTY=$build_major")
        CODIQO_GRADLE_NOTE="the codiqo Gradle plugin needs Java $CODIQO_PLUGIN_MIN_JAVA or newer, so $gradle_name runs on JDK $gradle_major ($gradle_home) and so does the analysis; the code still compiles and tests on the JDK its toolchain asks for, and on the build JDK $build_major where it asks for none."
        return 0
    fi
    if [ -z "${CODIQO_IN_JAVA_HOME:-}" ]; then
        CODIQO_GRADLE_JAVA_ARGS+=("-Pcodiqo.javaHome=$build_home")
    fi
    CODIQO_GRADLE_NOTE="$gradle_name runs on Java $highest at most, so it runs on JDK $gradle_major ($gradle_home); the code compiles and tests on the JDK its toolchain asks for, and on JDK $gradle_major where it asks for none, and the analysis runs on JDK $build_major."
}

#
# Prints CODIQO_GRADLE_NOTE unless it repeats the last one printed, so a backfill names the Gradle
# JDK once per change of Gradle release rather than once per commit.
#
codiqo::print_gradle_note() {
    if [ -z "$CODIQO_GRADLE_NOTE" ] || [ "$CODIQO_GRADLE_NOTE" = "${CODIQO_GRADLE_NOTE_SHOWN:-}" ]; then
        return 0
    fi
    case "$CODIQO_GRADLE_NOTE" in
        warn:*) codiqo::warn "${CODIQO_GRADLE_NOTE#warn:}" ;;
        *) codiqo::log "$CODIQO_GRADLE_NOTE" ;;
    esac
    CODIQO_GRADLE_NOTE_SHOWN="$CODIQO_GRADLE_NOTE"
}

#
# Did the forked analysis worker get its submission accepted? The engine logs the backend's
# acceptance ("accepted analysis id: ... status: ...", or the degraded variant when the build
# failed), which is the only evidence in the step log that the deliverable was produced. The
# Gradle path needs it because a build can end BUILD FAILED — a Test task that hit its timeout —
# long after codiqoSubmitAnalysis has posted.
#
codiqo::analysis_accepted() {
    local log="$1"
    if [ ! -f "$log" ]; then
        return 1
    fi
    grep -q -a -E 'accepted (degraded )?analysis id:' "$log" 2> /dev/null
}

codiqo::_mem_summary() {
    if command -v free > /dev/null 2>&1; then
        free -h 2>/dev/null | awk '/^Mem:/ {printf "mem %s/%s", $3, $2} /^Swap:/ {printf " swap %s/%s", $3, $2}'
    else
        printf 'mem n/a'
    fi
}

#
# Largest process by resident set, read from /proc because ps differs between images: BusyBox's
# (Alpine) prints a large size with a unit, 142m, where procps prints kilobytes. Read through cat,
# since a process that ends during the scan is a file awk cannot open, which some awks treat as fatal.
#
codiqo::_top_process() {
    cat /proc/[0-9]*/status 2> /dev/null |
        awk '$1 == "Name:" { current = $2 }
             $1 == "VmRSS:" && $2 + 0 > max { max = $2 + 0; name = current }
             END { if (name != "") printf "top: %s %.1fG", name, max / 1048576; else printf "top n/a" }'
}

codiqo::_load_average() {
    if [ -r /proc/loadavg ]; then
        awk '{printf "load %s", $1}' /proc/loadavg
    else
        printf 'load n/a'
    fi
}

#
# CPU busy ratio between two /proc/stat samples. "steal" counts as busy so a throttled
# shared runner does not look idle while it is starved.
#
# Sets CODIQO_CPU_TEXT rather than printing, because the carried-over sample must survive
# the call: inside $(...) the assignments would land in a subshell and every reading would
# degrade to a cumulative average instead of an interval rate.
#
codiqo::_cpu_sample() {
    CODIQO_CPU_TEXT='cpu n/a'
    if [ ! -r /proc/stat ]; then
        return 0
    fi
    local busy total dbusy dtotal
    busy=$(awk '/^cpu /{print $2+$3+$4+$7+$8+$9; exit}' /proc/stat)
    total=$(awk '/^cpu /{print $2+$3+$4+$5+$6+$7+$8+$9; exit}' /proc/stat)
    dbusy=$((busy - ${CODIQO_CPU_BUSY_PREV:-0}))
    dtotal=$((total - ${CODIQO_CPU_TOTAL_PREV:-0}))
    CODIQO_CPU_BUSY_PREV="$busy"
    CODIQO_CPU_TOTAL_PREV="$total"
    CODIQO_CPU_TOTAL_DELTA="$dtotal"
    if [ "$dtotal" -gt 0 ]; then
        CODIQO_CPU_TEXT="cpu $((dbusy * 100 / dtotal))%"
    fi
}

#
# Memory and CPU of the OpenCode server that the local review runs beside the build. It is never
# the largest process, so _top_process does not show it, and while the review waits for the model
# the log gains no lines, which leaves nothing else in the status line that names it. The commands
# OpenCode starts (grep, git) are processes of their own and are not counted.
#
# Call it right after _cpu_sample: the CPU share is of the whole machine over the same interval,
# so it compares directly with the "cpu" figure. It has one decimal because a server waiting for
# the model uses well under 1%. Ticks are remembered per pid, since every commit's review starts a
# server of its own, and one first seen in this interval has spent all of its ticks in it.
#
# Sets CODIQO_OPENCODE_TEXT, empty while no server runs, for the reason _cpu_sample sets its text.
#
codiqo::_opencode_sample() {
    CODIQO_OPENCODE_TEXT=''
    if [ ! -r /proc/stat ]; then
        return 0
    fi
    local pid rss ticks prev seen='' memory=0 spent=0
    while IFS= read -r pid; do
        pid="${pid#/proc/}"
        pid="${pid%/comm}"
        # the name in parentheses may hold spaces
        ticks=$(awk '{ sub(/^.*\) /, ""); print $12 + $13 }' "/proc/$pid/stat" 2> /dev/null) || continue
        rss=$(awk '$1 == "VmRSS:" { print $2 }' "/proc/$pid/status" 2> /dev/null) || continue
        #
        # Empty when the process ended since it was listed. Only digits may reach the arithmetic below: an
        # error there drops the caller's whole commit loop, past its `|| rc=$?`, and the step then passes.
        #
        case "$ticks:$rss" in
            :* | *: | *[!0-9:]*) continue ;;
        esac
        prev=0
        case "${CODIQO_OPENCODE_TICKS_PREV:-}" in
            *" $pid:"*)
                prev="${CODIQO_OPENCODE_TICKS_PREV#*" $pid:"}"
                prev="${prev%% *}"
                ;;
        esac
        seen="$seen $pid:$ticks "
        memory=$((memory + rss))
        spent=$((spent + ticks - prev))
    done < <(grep -lx opencode /proc/[0-9]*/comm 2> /dev/null || true)
    CODIQO_OPENCODE_TICKS_PREV="$seen"
    if [ -n "$seen" ]; then
        CODIQO_OPENCODE_TEXT=$(awk -v rss="$memory" -v spent="$spent" -v total="${CODIQO_CPU_TOTAL_DELTA:-0}" \
            'BEGIN { printf "opencode %.1fG cpu %.1f%%", rss / 1048576, (total > 0 ? spent * 100 / total : 0) }')
    fi
}

#
# What the review's model is doing, from the plugin's last MODEL line in the progress file: calls open,
# answered and failed, and when the model last sent anything. The model is remote, so a review waiting for
# it shows in no figure of this machine, and a model that stopped answering looks like one at work: here
# the age of its last data grows. Empty without a MODEL line, which a plugin too old for it never writes.
#
codiqo::_model_summary() {
    local file="$1"
    if [ -z "$file" ] || [ ! -s "$file" ]; then
        return 0
    fi
    awk -F '\t' -v now="$(date +%s)" '
        $2 == "MODEL" && NF >= 6 { open = $3; answered = $4; failed = $5; last = $6; seen = 1 }
        END {
            if (!seen) exit
            printf "model %d open, %d answered", open, answered
            if (failed > 0) printf ", %d failed", failed
            age = now - int(last / 1000)
            if (last > 0) printf ", last data %ds ago", (age > 0 ? age : 0)
        }' "$file"
}

#
# Echo the progress lines appended since the last call, one log line per event, from the file
# the plugin writes during a commit: tab-separated SESSION (module count), STARTED, SUCCESS,
# FAILED or SKIPPED lines for each module the build (the Maven fork's event spy or the Gradle
# build service) works through, and STAGE_STARTED, STAGE_FINISHED or STAGE_FAILED lines for
# each analysis stage, with its duration and an optional detail such as the peak heap. A plugin
# too old to write the file leaves the log as it was. Any other line, such as the ABORT line that
# submit-analyses.sh reads after the commit, is skipped rather than printed as a module event.
#
# Only newline-terminated lines are read, so a line caught mid-write waits for the next call.
# The whole file is scanned each time to keep the done count, which stays cheap at a few
# hundred modules. Called directly rather than in $(...), so CODIQO_PROGRESS_SEEN survives.
#
# The count restarts at every SESSION line: one commit's file holds a build per session (the
# Maven fork's compile run and then its test run), and a count carried across them reported the
# test run's modules as "17/15" after the compile run's fifteen.
#
codiqo::_emit_progress() {
    local file="$1" complete
    if [ -z "$file" ] || [ ! -s "$file" ]; then
        return 0
    fi
    complete=$(wc -l < "$file" | tr -d ' ')
    if [ "$complete" -le "${CODIQO_PROGRESS_SEEN:-0}" ]; then
        return 0
    fi
    awk -F '\t' -v from="${CODIQO_PROGRESS_SEEN:-0}" -v to="$complete" '
        NR > to { exit }
        $2 == "SESSION" { total = $3; done = 0 }
        $2 == "SUCCESS" || $2 == "FAILED" || $2 == "SKIPPED" { done++ }
        NR <= from { next }
        $2 == "STAGE_STARTED" { printf "[stage] %s started\n", $3; next }
        $2 == "STAGE_FINISHED" || $2 == "STAGE_FAILED" {
            secs = int($4 / 1000)
            printf "[stage] %s %s in %dm%02ds%s\n", $3, ($2 == "STAGE_FAILED" ? "FAILED" : "finished"), secs / 60, secs % 60, ($5 == "" ? "" : " (" $5 ")")
            next
        }
        $2 == "SESSION" || $2 == "STARTED" || $2 == "SUCCESS" || $2 == "FAILED" || $2 == "SKIPPED" {
            # without the groupId (Maven) or the leading colon (Gradle)
            id = $3; sub(/^[^:]*:/, "", id)
            if ($2 == "SESSION") {
                printf "[module] building %s modules\n", $3
            } else if ($2 == "STARTED") {
                printf "[module] started %s\n", id
            } else {
                secs = int($4 / 1000)
                printf "[module] %d/%s %s %s in %dm%02ds\n", done, (total == "" ? "?" : total), $2, id, secs / 60, secs % 60
            }
        }' "$file"
    CODIQO_PROGRESS_SEEN="$complete"
}

#
# Wait for a pid, printing one status line per interval. Two reasons this exists rather
# than letting Maven stream: GitHub abandons a job it believes has lost contact with the
# runner, and a "+0 lines" delta is the clearest signal that a build has wedged rather
# than merely gone quiet.
#
# MUST be called as `codiqo::heartbeat_wait ... || rc=$?` — a bare call aborts the step
# under `set -e` when the wrapped command fails.
#
codiqo::heartbeat_wait() {
    local pid="$1" label="$2" log="$3" start="$4"
    local interval="${CODIQO_HEARTBEAT_INTERVAL:-30}"
    local waited=0 lines_prev=0 lines_now elapsed slice review
    CODIQO_CPU_BUSY_PREV=0
    CODIQO_CPU_TOTAL_PREV=0
    CODIQO_PROGRESS_SEEN=0
    CODIQO_OPENCODE_TICKS_PREV=''
    codiqo::_cpu_sample
    codiqo::_opencode_sample

    while kill -0 "$pid" 2> /dev/null; do
        slice=10
        if [ "$slice" -gt "$interval" ]; then slice="$interval"; fi
        sleep "$slice"
        waited=$((waited + slice))
        codiqo::_emit_progress "${CODIQO_PROGRESS_FILE:-}"
        if [ "$waited" -lt "$interval" ]; then
            continue
        fi
        waited=0
        elapsed=$(($(date +%s) - start))
        lines_now=0
        if [ -f "$log" ]; then
            lines_now=$(wc -l < "$log" | tr -d ' ')
        fi
        codiqo::_cpu_sample
        codiqo::_opencode_sample
        # the model's calls belong to the running review, so they leave the line with its server
        review="$CODIQO_OPENCODE_TEXT"
        if [ -n "$review" ]; then
            review=" | $review$(codiqo::_model_summary "${CODIQO_PROGRESS_FILE:-}" | sed 's/^/ | /')"
        fi
        printf '[status] %s: %ss elapsed | %s | %s%s | %s %s | log %s lines (+%s)\n' \
            "$label" "$elapsed" "$(codiqo::_mem_summary)" "$(codiqo::_top_process)" \
            "$review" \
            "$CODIQO_CPU_TEXT" "$(codiqo::_load_average)" \
            "$lines_now" "$((lines_now - lines_prev))"
        lines_prev="$lines_now"
    done
    # the modules that finished in the last slice before the process exited
    codiqo::_emit_progress "${CODIQO_PROGRESS_FILE:-}"

    wait "$pid"
}

#
# Run a Maven invocation into a log file with a heartbeat, then assert it truly succeeded.
# Exit code alone is not enough: Maven can exit 0 with BUILD FAILURE in some plugin
# configurations, and a killed JVM can leave a truncated log with neither marker.
#
# Set CODIQO_STEP_TIMEOUT_SECONDS to wrap the command in `timeout -k 60`. Returns the exit
# status; 124/137 mean the deadline or a kill (GNU timeout, or an OOM kill).
#
codiqo::run_step() {
    local name="$1"
    shift
    local log="$CODIQO_LOGS_DIR/${name}.log"
    local start rc=0
    mkdir -p "$CODIQO_LOGS_DIR"
    start=$(date +%s)

    codiqo::log "running $name (log: $log)"
    if [ -n "${CODIQO_STEP_TIMEOUT_SECONDS:-}" ] && command -v timeout > /dev/null 2>&1; then
        timeout -k 60 "$CODIQO_STEP_TIMEOUT_SECONDS" "$@" > "$log" 2>&1 &
    else
        if [ -n "${CODIQO_STEP_TIMEOUT_SECONDS:-}" ]; then
            codiqo::warn "coreutils timeout is unavailable; running $name without a deadline"
        fi
        "$@" > "$log" 2>&1 &
    fi
    codiqo::heartbeat_wait $! "$name" "$log" "$start" || rc=$?

    # read by the scripts that source this library, which shellcheck does not follow back
    # shellcheck disable=SC2034
    CODIQO_LAST_LOG="$log"
    # shellcheck disable=SC2034
    CODIQO_LAST_ELAPSED=$(($(date +%s) - start))
    return "$rc"
}

#
# The three-way success assertion, split out so submit-analyses.sh can add its own
# per-commit messaging around it. On failure it echoes a reason on stdout and returns
# non-zero, so callers use `if ! reason=$(...)`. On success it prints nothing — anything
# written here would be captured by that command substitution instead of reaching the log.
#
codiqo::assert_build_success() {
    local log="$1" rc="$2"
    if [ "$rc" -eq 124 ] || [ "$rc" -eq 137 ]; then
        printf 'timed out or was killed (exit %s)' "$rc"
        return 1
    fi
    if [ "$rc" -ne 0 ]; then
        printf 'failed with exit %s' "$rc"
        return 1
    fi
    #
    # Only the LAST reactor result belongs to this invocation. Codiqo forks a build per analysed
    # commit, and that fork writes its own summary into the same log — so a commit codiqo
    # deliberately excluded (an unresolvable historical dependency, say) leaves a BUILD FAILURE
    # behind even though the outer run went on to succeed and reported the exclusion. Matching
    # anywhere in the file turned every such exclusion into a failed step, which is a normal
    # backfill outcome, not a failure.
    #
    #
    # The two build tools word this differently, and the wordings overlap: Gradle's BUILD SUCCESSFUL
    # contains Maven's BUILD SUCCESS as a prefix, so a shared pattern would read a Gradle success
    # correctly and then miss BUILD FAILED entirely. Each tool gets its own pair.
    #
    local pattern success failure
    if [ "${CODIQO_BUILD_TOOL:-maven}" = "gradle" ]; then
        pattern='BUILD (SUCCESSFUL|FAILED)'
        success='BUILD SUCCESSFUL'
        failure='BUILD FAILED'
    else
        pattern='BUILD (SUCCESS|FAILURE)'
        success='BUILD SUCCESS'
        failure='BUILD FAILURE'
    fi

    local result
    result=$(grep -aoE "$pattern" "$log" 2> /dev/null | tail -1)
    if [ -z "$result" ]; then
        printf 'did not log %s' "$success"
        return 1
    fi
    if [ "$result" = "$failure" ]; then
        printf 'logged %s despite exit 0' "$failure"
        return 1
    fi
    return 0
}
