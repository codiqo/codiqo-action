#!/usr/bin/env bash
#
# Put Maven settings in place.
#
# The file MUST land at ~/.m2/settings.xml and nowhere else. Codiqo starts the Eclipse JDT
# language server to build the call graph, and its embedded m2e is a separate process that
# reads only the default settings location — `-s /some/other/settings.xml` never reaches it.
# When m2e cannot resolve a project's parent POM the import fails, the workspace ends up
# with no Java model, every call-hierarchy query answers null, and the analysis reports zero
# callers while otherwise looking perfectly healthy.
#
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

settings_dir="$HOME/.m2"
settings_file="$settings_dir/settings.xml"
mkdir -p "$settings_dir"

if [ -n "${CODIQO_IN_SETTINGS_XML:-}" ]; then
    if [ -f "$settings_file" ]; then
        cp "$settings_file" "$CODIQO_WORK_DIR/settings.xml.bak"
        codiqo::warn "overwriting an existing $settings_file (backed up to $CODIQO_WORK_DIR/settings.xml.bak). If a previous step ran setup-java with server-id, that is where the original came from."
    fi
    #
    # printf, not a heredoc: the reference implementation used an unquoted `cat <<EOF`, which
    # would mangle or execute a credential containing backticks or $(...).
    #
    printf '%s\n' "${CODIQO_IN_SETTINGS_XML}" > "$settings_file"
    #
    # GitHub masks a secret only as a whole, so a password inside this file would show in the live log.
    # The runner reads these commands off the output and prints them masked.
    #
    if ! codiqo::on_gitlab; then
        CODIQO_SETTINGS_XML="$CODIQO_IN_SETTINGS_XML" python3 "$CODIQO_ACTION_PATH/scripts/redact-logs.py" --masks \
            || codiqo::warn "the passwords inside settings-xml could not be masked in the live log."
    fi
    chmod 600 "$settings_file"
    codiqo::log "wrote $settings_file from the settings-xml input ($(wc -c < "$settings_file" | tr -d ' ') bytes)."
fi

#
# Decide whether to add a repository that can serve the plugin itself. `auto` only acts for a
# -SNAPSHOT plugin version, which Maven Central proper does not carry.
#
inject="no"
case "${CODIQO_IN_MANAGE_PLUGIN_REPOSITORY:-auto}" in
    never) inject="no" ;;
    always) inject="yes" ;;
    auto | '')
        case "${CODIQO_IN_VERSION:-}" in
            *-SNAPSHOT) inject="yes" ;;
        esac
        ;;
    *) codiqo::die "manage-plugin-repository must be auto, always or never, got '${CODIQO_IN_MANAGE_PLUGIN_REPOSITORY}'." ;;
esac

repo_url="${CODIQO_IN_PLUGIN_REPOSITORY_URL:-https://central.sonatype.com/repository/maven-snapshots}"

if [ "$inject" = "yes" ]; then
    if [ ! -f "$settings_file" ]; then
        #
        # Both <repositories> and <pluginRepositories> are required, not one or the other: the
        # plugin resolves its own helper artifacts (the time-machine core extension and the
        # Lombok agent) from the union of the project and plugin repository lists. The repositories of
        # codiqo's own snapshot dependencies go under <pluginRepositories> alone, as the merge below puts them.
        #
        dependency_repos=""
        for entry in "${CODIQO_DEPENDENCY_SNAPSHOT_REPOSITORIES[@]%%|*}"; do
            dependency_repos+="
        <pluginRepository>
          <id>${entry%%=*}</id>
          <url>${entry#*=}</url>
          <releases><enabled>false</enabled></releases>
          <snapshots><enabled>true</enabled><updatePolicy>always</updatePolicy></snapshots>
        </pluginRepository>"
        done
        cat > "$settings_file" << XML
<settings>
  <profiles>
    <profile>
      <id>codiqo-managed-repos</id>
      <repositories>
        <repository>
          <id>central-snapshots</id>
          <url>${repo_url}</url>
          <releases><enabled>false</enabled></releases>
          <snapshots><enabled>true</enabled><updatePolicy>always</updatePolicy></snapshots>
        </repository>
      </repositories>
      <pluginRepositories>
        <pluginRepository>
          <id>central-snapshots</id>
          <url>${repo_url}</url>
          <releases><enabled>false</enabled></releases>
          <snapshots><enabled>true</enabled><updatePolicy>always</updatePolicy></snapshots>
        </pluginRepository>${dependency_repos}
      </pluginRepositories>
    </profile>
  </profiles>
  <activeProfiles>
    <activeProfile>codiqo-managed-repos</activeProfile>
  </activeProfiles>
</settings>
XML
        chmod 600 "$settings_file"
        codiqo::log "generated $settings_file with the snapshot repositories for ${CODIQO_IN_VERSION:-the plugin}."
    elif python3 "$CODIQO_ACTION_PATH/scripts/inject-plugin-repository.py" "$settings_file" "$repo_url" "${CODIQO_DEPENDENCY_SNAPSHOT_REPOSITORIES[@]%%|*}"; then
        :
    else
        codiqo::warn "could not merge the snapshot repositories into $settings_file. If '${CODIQO_IN_VERSION:-}' fails to resolve, add this to an active profile yourself:
  <repository><id>central-snapshots</id><url>${repo_url}</url><snapshots><enabled>true</enabled></snapshots></repository>
  ... and the same under <pluginRepositories>, with one <pluginRepository> more for each of: ${CODIQO_DEPENDENCY_SNAPSHOT_REPOSITORIES[*]%%|*}."
    fi
fi

#
# A catch-all mirror silently swallows the snapshot repositories it does not exclude, which then fail to resolve
# with a message that points at the wrong place. Warn rather than edit the caller's mirror.
#
if [ "$inject" = "yes" ] && [ -f "$settings_file" ]; then
    excluded="$(printf ',!%s' central-snapshots "${CODIQO_DEPENDENCY_SNAPSHOT_REPOSITORIES[@]%%=*}")"
    while IFS= read -r mirror; do
        swallowed=""
        for id in central-snapshots "${CODIQO_DEPENDENCY_SNAPSHOT_REPOSITORIES[@]%%=*}"; do
            case ",$mirror," in *",!$id,"*) ;; *) swallowed="$swallowed $id" ;; esac
        done
        if [ -n "$swallowed" ]; then
            codiqo::warn "settings.xml declares a catch-all <mirrorOf>, which takes over the snapshot repositories it does not exclude:$swallowed. If resolution fails, exclude them, e.g. <mirrorOf>external:*$excluded</mirrorOf>."
        fi
    done < <(tr -d ' \t\r\n' < "$settings_file" | grep -oE '<mirrorOf>[^<]*</mirrorOf>' | sed -E 's/<[^>]*>//g' | grep -E '(^|,)(external:)?\*(,|$)')
fi
