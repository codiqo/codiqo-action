#!/usr/bin/env bash
#
# Resolve the codiqo-maven-time-machine core extension and export its classpath, at the start of every Maven job.
#
# Why the host Maven needs it: analysing a historical commit means building POMs as they were
# at that moment. Without the extension, a -SNAPSHOT parent or imported BOM resolves to the
# LATEST deploy, so a dependency that was removed later makes the historical commit fail as a
# "broken POM" before analysis even starts. Maven loads core extensions only at bootstrap,
# which is why this has to arrive via -Dmaven.ext.class.path rather than plugin configuration.
#
# The extension also keeps Codiqo's own snapshot builds for the job, so it loads whatever time-machine says, before the
# first call that runs the plugin. Every Maven call that runs the plugin passes it the same lock file
# (CODIQO_SNAPSHOT_LOCK): the first call to resolve a Codiqo snapshot, from the repositories that call uses, appends the
# build it took, and every later call takes that build, -U or not. A snapshot of Codiqo is published one module after
# another, minutes apart, and a call that checked the repository again during a publish paired a new codiqo-api with
# the previous plugin, and its commit failed with a NoSuchMethodError. A job that starts during a publish can still
# keep such a mixed set, and then fails every commit alike rather than some.
#
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ext_pom="$CODIQO_WORK_DIR/tm-ext-pom.xml"
ext_cp="$CODIQO_WORK_DIR/tm-ext-cp.txt"
lock="$CODIQO_WORK_DIR/codiqo-snapshot-lock.txt"
repo_url="${CODIQO_IN_PLUGIN_REPOSITORY_URL:-https://central.sonatype.com/repository/maven-snapshots}"

{
    cat << XML
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <modelVersion>4.0.0</modelVersion>
  <groupId>io.codiqo.ci</groupId>
  <artifactId>codiqo-tm-ext</artifactId>
  <version>1</version>
  <packaging>pom</packaging>
  <dependencies>
    <dependency>
      <groupId>io.codiqo</groupId>
      <artifactId>codiqo-maven-time-machine</artifactId>
      <version>${CODIQO_IN_VERSION}</version>
    </dependency>
  </dependencies>
  <repositories>
    <repository>
      <id>central-snapshots</id>
      <url>${repo_url}</url>
      <releases><enabled>false</enabled></releases>
      <snapshots><enabled>true</enabled></snapshots>
    </repository>
XML
    #
    # Extra repositories let a caller with a private registry resolve the extension from it.
    # Credentials come from settings-xml, matched by repository id.
    #
    if [ -n "${CODIQO_IN_TIME_MACHINE_REPOSITORIES:-}" ]; then
        printf '%s\n' "${CODIQO_IN_TIME_MACHINE_REPOSITORIES}" | while IFS= read -r line; do
            trimmed="${line#"${line%%[![:space:]]*}"}"
            trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
            case "$trimmed" in '' | '#'*) continue ;; esac
            case "$trimmed" in
                *=*) : ;;
                *)
                    codiqo::error "time-machine-repositories line $trimmed is not id=url" >&2
                    exit 1
                    ;;
            esac
            #
            # Written as XML text, so a URL's &, as in a query string, and any < or > are escaped, or Maven could not read
            # the POM.
            #
            entry="$(printf '%s' "$trimmed" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')"
            printf '    <repository><id>%s</id><url>%s</url><releases><enabled>true</enabled></releases><snapshots><enabled>true</enabled></snapshots></repository>\n' \
                "${entry%%=*}" "${entry#*=}"
        done
    fi
    printf '  </repositories>\n</project>\n'
} > "$ext_pom"

#
# The call builds a throwaway POM, so maven-args that pick the analysed project's POM or modules are left out: Maven
# builds the first -f it is given, and no module a -pl names is in this POM. Each is left out in every form Maven reads
# (-f x, -fx, -f=x, --file x, --file=x), while the options that only start like -f are kept: -fae, -ff, -fn, and
# Maven 4's -fos with its severity.
#
extra_args=()
codiqo::read_lines_into extra_args "$CODIQO_WORK_DIR/build-args"
maven_args=()
skip_value="no"
for arg in ${extra_args[@]+"${extra_args[@]}"}; do
    if [ "$skip_value" = "yes" ]; then
        skip_value="no"
        continue
    fi
    case "$arg" in
        -f | --file | -pl | --projects | -rf | --resume-from) skip_value="yes" ;;
        -fae | -ff | -fn | -fos | -fos=*) maven_args+=("$arg") ;;
        -f?* | -pl?* | -rf?* | --file=* | --projects=* | --resume-from=* | -am | --also-make | -amd | --also-make-dependents) : ;;
        *) maven_args+=("$arg") ;;
    esac
done
user_props=()
codiqo::read_lines_into user_props "$CODIQO_WORK_DIR/build-props"

#
# Snapshot normalization is off, as on every call that passes the lock, so the class path names the extension's
# timestamped jar, a file no later download replaces. On, it names codiqo-maven-time-machine-<version>.jar, which any
# later download of a newer build overwrites, and every Maven call of the job loads the extension from it.
#
cmd=("$CODIQO_BUILD_CMD" -B -ntp -e -U)
cmd+=(${maven_args[@]+"${maven_args[@]}"})
cmd+=(${user_props[@]+"${user_props[@]}"})
cmd+=(-f "$ext_pom" dependency:build-classpath -DincludeScope=runtime "-Dmdep.outputFile=$ext_cp" "-D${CODIQO_SNAPSHOT_NORMALIZATION_PROPERTY}=false")
log="$CODIQO_LOGS_DIR/codiqo-time-machine.log"
rc=0
codiqo::run_step "codiqo-time-machine" "${cmd[@]}" || rc=$?

#
# This is the job's first download of Codiqo. A snapshot being published at this moment can leave its metadata pointing
# at jars the repository does not serve yet; only that failure is retried, once, after the publish has had time to
# finish.
#
if [ "$rc" -ne 0 ] && grep -qE "io\.codiqo:codiqo-" "$log"; then
    codiqo::warn "codiqo ${CODIQO_IN_VERSION} could not be downloaded, likely while a new snapshot was being published; retrying in 2 minutes."
    sleep 120
    rc=0
    codiqo::run_step "codiqo-time-machine" "${cmd[@]}" || rc=$?
fi
codiqo::emit_log_warnings "$log"

#
# This is a hard failure on purpose. The plugin resolves the same artifact itself, unguarded
# (unlike its optional extensions), so a run that continued here would fail on every commit
# with a far less obvious message.
#
if ! reason=$(codiqo::assert_build_success "$CODIQO_LOGS_DIR/codiqo-time-machine.log" "$rc"); then
    codiqo::error "could not resolve io.codiqo:codiqo-maven-time-machine:${CODIQO_IN_VERSION} — it $reason."
    codiqo::log "repositories tried: ${repo_url}${CODIQO_IN_TIME_MACHINE_REPOSITORIES:+, plus time-machine-repositories}"
    codiqo::log "fixes: point codiqo-version at a version your repositories carry, add the repository via settings-xml or time-machine-repositories."
    codiqo::log "note: time-machine: false does NOT avoid this — the extension also holds Codiqo's own builds for the job, and the plugin resolves it regardless."
    codiqo::tail_log "$CODIQO_LOGS_DIR/codiqo-time-machine.log"
    exit 1
fi

if [ ! -s "$ext_cp" ]; then
    codiqo::die "dependency:build-classpath produced no classpath at $ext_cp."
fi
#
# Emptied, since the work directory can outlive a job on a self-hosted runner and a lock from an earlier job would keep
# its builds for good.
#
: > "$lock"
codiqo::export CODIQO_TM_EXT_CLASSPATH "$(tr -d '\r\n' < "$ext_cp")"
codiqo::export CODIQO_SNAPSHOT_LOCK "$lock"
codiqo::log "time-machine extension classpath resolved ($(wc -c < "$ext_cp" | tr -d ' ') bytes)."
