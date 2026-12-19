#!/usr/bin/env bash
#
# Ask the backend which commits still need analysis. This must run before any submission:
# the backend rejects a sha it has never seen indexed.
#
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

extra_args=()
codiqo::read_lines_into extra_args "$CODIQO_WORK_DIR/build-args"
user_props=()
codiqo::read_lines_into user_props "$CODIQO_WORK_DIR/build-props"

#
# env: indirection keeps the key out of the process table and out of any echo of the command
# line; both plugins resolve it via io.codiqo.util.Env.
#
if [ "${CODIQO_BUILD_TOOL:-maven}" = "gradle" ]; then
    #
    # Indexing runs the checked-out commit's own Gradle, which may predate the build JDK as an
    # analysed commit's can (see codiqo::choose_gradle_java).
    #
    CODIQO_GRADLE_LAUNCH=()
    CODIQO_GRADLE_JAVA_ARGS=()
    codiqo::choose_gradle_java "the checked-out commit"
    if [ -n "$CODIQO_GRADLE_UNSUPPORTED" ]; then
        codiqo::die "$CODIQO_GRADLE_UNSUPPORTED, so the commits cannot be indexed. Upgrade the project's Gradle wrapper to 9.1 or newer."
    fi
    #
    # codiqo's test agent runs in every test JVM and is compiled for Java 21, so a project whose code builds on an
    # older JDK would fail every test run, which would be scored as the commit's.
    #
    build_major=$(codiqo::java_major "$(codiqo::build_java_home)")
    if [ -n "$build_major" ] && [ "$build_major" -lt "$CODIQO_BUILD_MIN_JAVA" ]; then
        codiqo::die "the build JDK is Java $build_major, but codiqo's test agent runs in every test JVM and needs Java $CODIQO_BUILD_MIN_JAVA or newer. Set java-version (on GitLab, the job image's JDK) to $CODIQO_BUILD_MIN_JAVA or newer."
    fi
    codiqo::print_gradle_note
    cmd=("${CODIQO_GRADLE_LAUNCH[@]}" --console=plain --init-script "$CODIQO_GRADLE_INIT")
    cmd+=(${CODIQO_GRADLE_JAVA_ARGS[@]+"${CODIQO_GRADLE_JAVA_ARGS[@]}"})
    cmd+=(${extra_args[@]+"${extra_args[@]}"})
    #
    # The project properties belong on this invocation too, not only on the submit one: a build
    # whose settings.gradle needs -PbuildEnv=ci to configure cannot even be evaluated without them,
    # and indexing is the first Gradle run of the job.
    #
    cmd+=(${user_props[@]+"${user_props[@]}"})
    cmd+=("codiqoIndexCommits")
    #
    # The first Gradle call of the job, so the only one that checks for a newer snapshot of the plugin (prepare-gradle.sh).
    #
    cmd+=("-P${CODIQO_GRADLE_REFRESH_PROPERTY}=true")
    cmd+=("-Pcodiqo.apiKey=env:CODIQO_API_KEY")
    cmd+=("-Pcodiqo.commitWindow=${CODIQO_COMMIT_WINDOW}")
    cmd+=("-Pcodiqo.firstParentOnly=${CODIQO_IN_FIRST_PARENT_ONLY:-true}")
    cmd+=("-Pcodiqo.indexOutputFile=${CODIQO_MISSING_FILE}")
    cmd+=("-Pcodiqo.indexMetadataFile=${CODIQO_METADATA_FILE}")

    if [ -n "${CODIQO_IN_JDTLS_VERSION:-}" ]; then cmd+=("-Pcodiqo.jdtlsVersion=${CODIQO_IN_JDTLS_VERSION}"); fi
    if [ "${CODIQO_IN_JDTLS_USE_SNAPSHOT:-false}" = "true" ]; then cmd+=("-Pcodiqo.jdtlsUseSnapshot=true"); fi

    if [ -n "${CODIQO_IN_API_URL:-}" ]; then cmd+=("-Pcodiqo.apiUrl=${CODIQO_IN_API_URL}"); fi
    if [ -n "${CODIQO_BRANCH:-}" ]; then cmd+=("-Pcodiqo.branch=${CODIQO_BRANCH}"); fi
    if [ -n "${CODIQO_IN_INCLUDE_BRANCHES:-}" ]; then cmd+=("-Pcodiqo.includeBranches=${CODIQO_IN_INCLUDE_BRANCHES}"); fi
    if [ -n "${CODIQO_IN_EXCLUDE_AUTHOR_EMAILS:-}" ]; then cmd+=("-Pcodiqo.excludeAuthorEmails=${CODIQO_IN_EXCLUDE_AUTHOR_EMAILS}"); fi
    if [ -n "${CODIQO_IN_INCLUDE_AUTHOR_EMAILS:-}" ]; then cmd+=("-Pcodiqo.includeAuthorEmails=${CODIQO_IN_INCLUDE_AUTHOR_EMAILS}"); fi
    #
    # Through ./gradlew, the commits whose Gradle the plugin cannot run on are dropped below before
    # max-commits-per-run applies, so the server lists every missing commit of the window
    # (CODIQO_GRADLE_LISTING_LIMIT) rather than the capped few, which could all be such commits.
    #
    if [ "$CODIQO_BUILD_CMD" = "./gradlew" ]; then
        cmd+=("-Pcodiqo.missingAnalysesLimit=${CODIQO_GRADLE_LISTING_LIMIT}")
    elif [ -n "${CODIQO_IN_MAX_COMMITS:-}" ]; then
        cmd+=("-Pcodiqo.missingAnalysesLimit=${CODIQO_IN_MAX_COMMITS}")
    fi
    if [ -n "${CODIQO_IN_INDEX_REF:-}" ]; then cmd+=("-Pcodiqo.indexRef=${CODIQO_IN_INDEX_REF}"); fi
    if [ -n "${CODIQO_IN_API_CONNECT_TIMEOUT:-}" ]; then cmd+=("-Pcodiqo.connectTimeoutSeconds=${CODIQO_IN_API_CONNECT_TIMEOUT}"); fi
    if [ -n "${CODIQO_IN_API_READ_TIMEOUT:-}" ]; then cmd+=("-Pcodiqo.readTimeoutSeconds=${CODIQO_IN_API_READ_TIMEOUT}"); fi
else
    plugin="io.codiqo:codiqo-maven-plugin:${CODIQO_IN_VERSION}"

    #
    # -N because the goal needs only the root POM's identity, and Maven otherwise reads every
    # module of the checked-out tip before any goal runs, whatever the goal declares. One invalid
    # module POM at the tip (a duplicate dependency, say) then failed the whole job, so not even
    # the healthy historical commits were indexed.
    #
    cmd=("$CODIQO_BUILD_CMD" -B -ntp -e -U -N)
    cmd+=("-Dmaven.ext.class.path=${CODIQO_TM_EXT_CLASSPATH}" "-D${CODIQO_SNAPSHOT_LOCK_PROPERTY}=${CODIQO_SNAPSHOT_LOCK}" "-D${CODIQO_SNAPSHOT_NORMALIZATION_PROPERTY}=false")
    cmd+=(${extra_args[@]+"${extra_args[@]}"})
    cmd+=(${user_props[@]+"${user_props[@]}"})
    cmd+=("${plugin}:index-commits")
    cmd+=("-Dcodiqo.apiKey=env:CODIQO_API_KEY")
    cmd+=("-Dcodiqo.commitWindow=${CODIQO_COMMIT_WINDOW}")
    cmd+=("-Dcodiqo.firstParentOnly=${CODIQO_IN_FIRST_PARENT_ONLY:-true}")
    cmd+=("-Dcodiqo.missingAnalysesOutputFile=${CODIQO_MISSING_FILE}")
    cmd+=("-Dcodiqo.indexMetadataFile=${CODIQO_METADATA_FILE}")

    if [ -n "${CODIQO_IN_JDTLS_VERSION:-}" ]; then cmd+=("-Dcodiqo.jdtlsVersion=${CODIQO_IN_JDTLS_VERSION}"); fi
    if [ "${CODIQO_IN_JDTLS_USE_SNAPSHOT:-false}" = "true" ]; then cmd+=("-Dcodiqo.jdtlsUseSnapshot=true"); fi

    if [ -n "${CODIQO_IN_API_URL:-}" ]; then cmd+=("-Dcodiqo.apiUrl=${CODIQO_IN_API_URL}"); fi
    if [ -n "${CODIQO_BRANCH:-}" ]; then cmd+=("-Dcodiqo.branch=${CODIQO_BRANCH}"); fi
    if [ -n "${CODIQO_IN_INCLUDE_BRANCHES:-}" ]; then cmd+=("-Dcodiqo.includeBranches=${CODIQO_IN_INCLUDE_BRANCHES}"); fi
    if [ -n "${CODIQO_IN_EXCLUDE_AUTHOR_EMAILS:-}" ]; then cmd+=("-Dcodiqo.excludeAuthorEmails=${CODIQO_IN_EXCLUDE_AUTHOR_EMAILS}"); fi
    if [ -n "${CODIQO_IN_INCLUDE_AUTHOR_EMAILS:-}" ]; then cmd+=("-Dcodiqo.includeAuthorEmails=${CODIQO_IN_INCLUDE_AUTHOR_EMAILS}"); fi
    if [ -n "${CODIQO_IN_MAX_COMMITS:-}" ]; then cmd+=("-Dcodiqo.missingAnalysesLimit=${CODIQO_IN_MAX_COMMITS}"); fi
    if [ -n "${CODIQO_IN_INDEX_BATCH_SIZE:-}" ]; then cmd+=("-Dcodiqo.indexBatchSize=${CODIQO_IN_INDEX_BATCH_SIZE}"); fi
    if [ -n "${CODIQO_IN_INDEX_REF:-}" ]; then cmd+=("-Dcodiqo.indexRef=${CODIQO_IN_INDEX_REF}"); fi
    if [ -n "${CODIQO_IN_API_CONNECT_TIMEOUT:-}" ]; then cmd+=("-Dcodiqo.connectTimeoutSeconds=${CODIQO_IN_API_CONNECT_TIMEOUT}"); fi
    if [ -n "${CODIQO_IN_API_READ_TIMEOUT:-}" ]; then cmd+=("-Dcodiqo.readTimeoutSeconds=${CODIQO_IN_API_READ_TIMEOUT}"); fi
fi

rc=0
codiqo::run_step "codiqo-index" "${cmd[@]}" || rc=$?

#
# This is the first step to download the Codiqo plugin. A snapshot being published at that moment
# can leave its metadata pointing at jars the repository does not serve yet, and the step fails to
# resolve the plugin. Only that failure is retried, once, after the publish has had time to finish;
# any other failure stops the job as before. On Maven the lock is emptied first: the failed call
# kept the builds it saw half-way through the publish.
#
if [ "$rc" -ne 0 ] && grep -qE "(Plugin|Could not find artifact|Could not resolve).*io\.codiqo[.:]codiqo-(maven|gradle)-plugin" "$CODIQO_LOGS_DIR/codiqo-index.log"; then
    codiqo::warn "the Codiqo plugin could not be downloaded, likely while a new snapshot was being published; retrying in 2 minutes."
    sleep 120
    if [ -n "${CODIQO_SNAPSHOT_LOCK:-}" ]; then : > "$CODIQO_SNAPSHOT_LOCK"; fi
    rc=0
    codiqo::run_step "codiqo-index" "${cmd[@]}" || rc=$?
fi
codiqo::emit_log_warnings "$CODIQO_LOGS_DIR/codiqo-index.log"

if ! reason=$(codiqo::assert_build_success "$CODIQO_LOGS_DIR/codiqo-index.log" "$rc"); then
    codiqo::error "index-commits $reason"
    codiqo::tail_log "$CODIQO_LOGS_DIR/codiqo-index.log"
    exit 1
fi

#
# A commit that pins a Gradle release older than 9.1 cannot start the codiqo Gradle plugin, and no exclusion
# can be recorded for it, so the server lists it on every run, oldest first. Dropping such commits before
# max-commits-per-run is applied keeps them from filling the capped list, which would leave every later
# commit unanalysed. The submit loop checks each checkout again (codiqo::choose_gradle_java).
#
dropped=0
if [ "${CODIQO_BUILD_TOOL:-maven}" = "gradle" ] && [ "$CODIQO_BUILD_CMD" = "./gradlew" ] && [ -f "$CODIQO_MISSING_FILE" ]; then
    kept=()
    oldest_gradle=""
    props="$CODIQO_WORK_DIR/listed-wrapper.properties"
    shas="$CODIQO_WORK_DIR/listed-shas"
    blobs="$CODIQO_WORK_DIR/listed-wrapper-blobs"
    mkdir -p "$CODIQO_WORK_DIR"
    #
    # Each listed commit's wrapper file is looked up in one git call, and each distinct file read once: such
    # commits are listed again on every run, and a backlog of thousands shares a handful of wrapper files. A
    # commit without the file prints "<name> missing" in place of a blob id and is kept.
    #
    sed -e 's/[[:space:]]//g' -e '/^$/d' "$CODIQO_MISSING_FILE" > "$shas"
    prefix=$(git rev-parse --show-prefix)
    sed "s|\$|:${prefix}gradle/wrapper/gradle-wrapper.properties|" "$shas" | git cat-file --batch-check='%(objectname)' > "$blobs"
    known=" "
    while read -r sha blob _; do
        highest=""
        wrapper=""
        case "$blob" in
            '' | *[!0-9a-f]*) ;;
            *)
                case "$known" in
                    *" $blob="*)
                        entry="${known#* "$blob"=}"
                        entry="${entry%% *}"
                        ;;
                    *)
                        git cat-file blob "$blob" > "$props"
                        wrapper=$(codiqo::gradle_wrapper_version "$props")
                        if [ -n "$wrapper" ]; then
                            highest=$(codiqo::gradle_max_java "$wrapper")
                        fi
                        entry="${highest:--}/${wrapper:--}"
                        known="$known$blob=$entry "
                        ;;
                esac
                highest="${entry%%/*}"
                wrapper="${entry#*/}"
                ;;
        esac
        if [ "$highest" != "-" ] && [ -n "$highest" ] && [ "$highest" -lt "$CODIQO_PLUGIN_MIN_JAVA" ]; then
            dropped=$((dropped + 1))
            oldest_gradle="${oldest_gradle:-$wrapper}"
            continue
        fi
        kept+=("$sha")
        if [ -n "${CODIQO_IN_MAX_COMMITS:-}" ] && [ "${#kept[@]}" -ge "$CODIQO_IN_MAX_COMMITS" ]; then
            break
        fi
    done < <(paste -d ' ' "$shas" "$blobs")
    rm -f "$props" "$shas" "$blobs"
    if [ "${#kept[@]}" -gt 0 ]; then
        printf '%s\n' "${kept[@]}" > "$CODIQO_MISSING_FILE"
    else
        : > "$CODIQO_MISSING_FILE"
    fi
    if [ "$dropped" -gt 0 ]; then
        codiqo::warn "skipping $dropped listed commit(s) that pin a Gradle release older than 9.1 (the oldest pins Gradle $oldest_gradle): the codiqo Gradle plugin needs Java $CODIQO_PLUGIN_MIN_JAVA, which no such release runs on. They stay unanalysed."
    fi
fi

missing_count=0
if [ -f "$CODIQO_MISSING_FILE" ]; then
    missing_count=$(sed 's/[[:space:]]//g' "$CODIQO_MISSING_FILE" | grep -c -v '^$' || true)
fi

codiqo::output "missing-count" "$missing_count"
codiqo::output "skipped-count" "$dropped"
codiqo::output "missing-file" "$CODIQO_MISSING_FILE"

#
# The plugin reports the language-server version the analysis will use, so the download cache can be
# keyed on the version itself rather than on the jdtls-version input alone: with the input unset every
# plugin default change would otherwise leave the stale archive in the cache and download the new one
# on every ephemeral runner. An old plugin writes no file, and the action then falls back to the input.
#
resolved_jdtls_version=""
if [ -f "$CODIQO_METADATA_FILE" ]; then
    resolved_jdtls_version=$(grep -E '^jdtlsVersion=[A-Za-z0-9._-]+$' "$CODIQO_METADATA_FILE" | tail -1 | cut -d= -f2-)
fi
codiqo::output "resolved-jdtls-version" "$resolved_jdtls_version"

if [ "$missing_count" -eq 0 ] && [ "$dropped" -gt 0 ]; then
    codiqo::log "no commits require analysis that the codiqo Gradle plugin can run on: every listed commit pins a Gradle release older than 9.1."
elif [ "$missing_count" -eq 0 ]; then
    codiqo::log "no commits require analysis."
    #
    # A zero here is normal on a quiet repository, but it is also what an incomplete clone
    # produces, so point at that explicitly rather than leaving a silent success.
    #
    codiqo::log "if that is unexpected, check the clone holds every commit ($(codiqo::full_history_hint)) and that commit-window covers the commits you expect."
else
    codiqo::log "$missing_count commit(s) require analysis (oldest first)."
fi
