#!/usr/bin/env bash
#
# Write the init script that applies the Codiqo Gradle plugin to the analysed build without
# editing any of its build files, and force-applies jacoco to every java subproject.
#
# The init script is generated rather than shipped so the plugin coordinate always matches the
# codiqo-version the rest of the run uses; a checked-in copy would drift the moment either side
# moved. It lands in the work directory, outside the repository, so the analysed checkout stays
# byte-identical to what actions/checkout produced — the per-commit loop relies on that.
#
set -euo pipefail
# shellcheck source=scripts/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

init_script="$CODIQO_WORK_DIR/codiqo.init.gradle"
repo_url="${CODIQO_IN_PLUGIN_REPOSITORY_URL:-https://central.sonatype.com/repository/maven-snapshots}"

#
# Same rule as the Maven side: a -SNAPSHOT plugin is not on Maven Central proper, so the snapshot
# repository is added for it and only for it unless the caller overrides the decision.
#
case "${CODIQO_IN_MANAGE_PLUGIN_REPOSITORY:-auto}" in
    always) manage="yes" ;;
    never) manage="no" ;;
    auto)
        manage="no"
        case "${CODIQO_IN_VERSION}" in
            *-SNAPSHOT) manage="yes" ;;
        esac
        ;;
    *) codiqo::die "manage-plugin-repository must be auto, always or never, got '${CODIQO_IN_MANAGE_PLUGIN_REPOSITORY}'." ;;
esac

managed_repo=""
freshness=""
if [ "$manage" = "yes" ]; then
    managed_repo="        maven { url = uri('${repo_url}') }"
    codiqo::log "adding ${repo_url} to the init script's plugin classpath repositories."

    #
    # A snapshot is a changing module, and Gradle caches one for 24 hours — while a copy picked up
    # from mavenLocal() is never freshness-checked at all. The Maven path passes -U on every
    # invocation, so without this the two tools would analyse the same commit with plugins built a
    # day apart, and the version string in the summary would read 1.0-SNAPSHOT either way. Scoped
    # to the initscript classpath, so the analysed project's own dependencies are untouched.
    #
    freshness="    configurations.classpath {
        resolutionStrategy.cacheChangingModulesFor 0, 'seconds'
        resolutionStrategy.cacheDynamicVersionsFor 0, 'seconds'
    }"
fi

#
# Codiqo owns coverage in the analysis build, so jacoco is applied whether or not the project uses
# it: the plugin then normalises every Test task's exec file, and the analysis reads a uniform
# per-module location instead of whatever the project happened to configure. With ignore-coverage
# there is no coverage to read, so instrumenting every test JVM would be pure cost.
#
jacoco_block="
allprojects { project ->
    project.pluginManager.withPlugin('java') {
        project.pluginManager.apply('jacoco')
    }
}"
if [ "${CODIQO_IN_IGNORE_COVERAGE:-false}" = "true" ]; then
    jacoco_block=""
    codiqo::log "ignore-coverage is set: leaving jacoco out of the init script."
fi

#
# A project that declares no toolchain compiles and tests on the JDK Gradle runs on. When Gradle moves up from an older
# build JDK (codiqo::choose_gradle_java: the codiqo Gradle plugin needs Java 25), the build JDK's release arrives as a
# project property and becomes the toolchain of every Java project that has none, read after the project's own build
# script, so a toolchain it declares is left alone, and source compatibility or a release option keep applying on top
# of it. Without it, a project built on Java 21 would compile on Java 25, where an older Lombok, Mockito or Byte Buddy
# fails, and the broken build would be scored as its author's. A build script that sets its source compatibility from
# the JVM running Gradle (JavaVersion.current()) then asks the older toolchain for a newer release, which fails; an
# Android module, which does not apply the java plugin, keeps building on the JDK Gradle runs on.
#
toolchain_block="
allprojects { project ->
    project.pluginManager.withPlugin('java') {
        def release = project.findProperty('${CODIQO_GRADLE_TOOLCHAIN_PROPERTY}')
        if (release) {
            def pin = {
                def toolchain = project.extensions.getByType(JavaPluginExtension).toolchain
                if (!toolchain.languageVersion.isPresent()) {
                    toolchain.languageVersion = JavaLanguageVersion.of(release as int)
                }
            }
            if (project.state.executed) {
                pin()
            } else {
                project.afterEvaluate { pin() }
            }
        }
    }
}"

mkdir -p "$CODIQO_WORK_DIR"
cat > "$init_script" <<EOF
initscript {
    repositories {
        mavenLocal()
        mavenCentral()
${managed_repo}
    }
    dependencies {
        classpath 'io.codiqo:codiqo-gradle-plugin:${CODIQO_IN_VERSION}'
    }
${freshness}
}

rootProject {
    apply plugin: io.codiqo.gradle.CodiqoGradlePlugin
}
${jacoco_block}
${toolchain_block}
EOF

codiqo::export CODIQO_GRADLE_INIT "$init_script"
codiqo::log "wrote the Codiqo init script to $init_script"
