#!/usr/bin/env bash
#
# Start Maven on a JDK codiqo-maven-plugin runs on, without changing the JDK the commits are built with.
#
# The plugin is compiled for Java 25, and the Maven that runs it (mvn, or the project's ./mvnw) runs on
# JAVA_HOME. A project may build only on an older JDK: java-version installs that one as JAVA_HOME, and the
# language server's Java 25 JDK (jdtls-java-version) sits beside it. When JAVA_HOME is older than Java 25,
# Maven moves to the newest installed JDK of Java 25 or newer, CODIQO_MAVEN_JAVA_HOME, which lib.sh applies
# in every later script of the action (resolving dependencies, indexing, the time machine, the submissions)
# and nowhere else: the caller's own later steps keep java-version's JDK. The JDK Maven leaves becomes the
# build's, CODIQO_BUILD_JAVA_HOME, which submit-analyses.sh passes as -Dcodiqo.javaHome, the JDK the plugin
# forks each commit's build on, unless java-home already names one. Both are cleared when JAVA_HOME needs no
# move, so a second run of the action in the same job does not inherit the first one's choice.
#
set -euo pipefail
#
# Read before lib.sh, which replaces JAVA_HOME with an earlier run's choice.
#
host_home="${JAVA_HOME:-}"
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if [ -z "$host_home" ]; then
    if ! command -v java > /dev/null 2>&1; then
        codiqo::die "no JDK found: JAVA_HOME is not set and there is no java on PATH. Set java-version, or install a JDK before the action."
    fi
    host_home="$(java -XshowSettings:properties -version 2>&1 | sed -n 's/^ *java.home = //p' | head -n 1)"
fi
host_major="$(codiqo::java_major "$host_home")"
case "$host_major" in
    '' | *[!0-9]*) codiqo::die "could not read the Java release of JAVA_HOME ($host_home)." ;;
esac
if [ "$host_major" -ge "$CODIQO_PLUGIN_MIN_JAVA" ]; then
    codiqo::export CODIQO_MAVEN_JAVA_HOME ""
    codiqo::export CODIQO_BUILD_JAVA_HOME ""
    codiqo::log "Maven runs on Java $host_major at $host_home."
    exit 0
fi

plugin_home="$(codiqo::installed_jdk "$CODIQO_PLUGIN_MIN_JAVA" 999)"
if [ -z "$plugin_home" ]; then
    codiqo::die "codiqo-maven-plugin runs on Java $CODIQO_PLUGIN_MIN_JAVA or newer, but Maven would run on Java $host_major ($host_home) and no JDK of Java $CODIQO_PLUGIN_MIN_JAVA or newer is installed beside it. Keep jdtls-java-version at $CODIQO_PLUGIN_MIN_JAVA or newer, which installs one, or name one in jdtls-java-home."
fi

build_home="${CODIQO_IN_JAVA_HOME:-}"
codiqo::export CODIQO_BUILD_JAVA_HOME ""
if [ -z "$build_home" ]; then
    if [ "$host_major" -lt "$CODIQO_BUILD_MIN_JAVA" ]; then
        if codiqo::on_gitlab; then
            codiqo::die "every commit would be built on Java $host_major ($host_home), but codiqo's test agent and Maven extensions run inside that build and need Java $CODIQO_BUILD_MIN_JAVA or newer. Use a job image whose JDK is Java $CODIQO_BUILD_MIN_JAVA or newer."
        fi
        codiqo::die "every commit would be built on Java $host_major ($host_home), but codiqo's test agent and Maven extensions run inside that build and need Java $CODIQO_BUILD_MIN_JAVA or newer. Set java-version to $CODIQO_BUILD_MIN_JAVA or newer."
    fi
    build_home="$host_home"
    codiqo::export CODIQO_BUILD_JAVA_HOME "$host_home"
fi
codiqo::export CODIQO_MAVEN_JAVA_HOME "$plugin_home"
codiqo::log "codiqo-maven-plugin runs on Java $CODIQO_PLUGIN_MIN_JAVA or newer, so Maven runs on Java $(codiqo::java_major "$plugin_home") at $plugin_home; every commit is still built on the JDK at $build_home."
