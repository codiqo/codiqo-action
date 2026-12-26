#!/usr/bin/env python3
"""Merge a snapshot repository into an existing Maven settings.xml.

A text-level insert would corrupt a caller's file, so this does a real XML merge: it keeps
the default namespace, preserves any profiles already present, and is a no-op when the URL
is already reachable. Exits non-zero on a parse failure so the caller can print the manual
recipe instead of silently continuing.

Each <id>=<url> after the first URL is a snapshot repository of one of codiqo's own dependencies. Those go
under <pluginRepositories> alone, where codiqo looks them up, so the project's dependencies never come from them.

Usage: inject-plugin-repository.py <settings.xml> <repository-url> [<id>=<url> ...]
"""

from __future__ import annotations

import sys
import xml.etree.ElementTree as ET

PROFILE_ID = "codiqo-managed-repos"
REPO_ID = "central-snapshots"
MAVEN_NS = "http://maven.apache.org/SETTINGS/1.0.0"


def qname(tag: str, ns: str) -> str:
    return f"{{{ns}}}{tag}" if ns else tag


def find(parent, tag: str, ns: str):
    return parent.find(qname(tag, ns))


def findall(parent, tag: str, ns: str):
    return parent.findall(qname(tag, ns))


def sub(parent, tag: str, ns: str, text: str | None = None):
    element = ET.SubElement(parent, qname(tag, ns))
    if text is not None:
        element.text = text
    return element


def managed_profile(root, ns: str):
    for profile in root.iter(qname("profile", ns)):
        pid = find(profile, "id", ns)
        if pid is not None and (pid.text or "").strip() == PROFILE_ID:
            return profile
    return None


def offers(root, ns: str, url: str) -> bool:
    """True when some profile already offers this URL."""
    return any((element.text or "").strip().rstrip("/") == url.rstrip("/") for element in root.iter(qname("url", ns)))


def build_repository_block(parent, ns: str, tag: str, repo_id: str, url: str) -> None:
    repository = sub(parent, tag, ns)
    sub(repository, "id", ns, repo_id)
    sub(repository, "url", ns, url)
    sub(sub(repository, "releases", ns), "enabled", ns, "false")
    snapshots = sub(repository, "snapshots", ns)
    sub(snapshots, "enabled", ns, "true")
    sub(snapshots, "updatePolicy", ns, "always")


def child(parent, tag: str, ns: str):
    found = find(parent, tag, ns)
    return sub(parent, tag, ns) if found is None else found


def main() -> int:
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        return 2
    path, url = sys.argv[1], sys.argv[2]
    extras = [extra.split("=", 1) for extra in sys.argv[3:]]

    try:
        tree = ET.parse(path)
    except ET.ParseError as err:
        print(f"settings.xml is not parseable XML: {err}", file=sys.stderr)
        return 1

    root = tree.getroot()
    ns = ""
    if root.tag.startswith("{"):
        ns = root.tag[1:].split("}", 1)[0]
    #
    # Register the namespace as the default so the output has no ns0: prefixes, which Maven
    # tolerates but which would make the file unrecognisable to a human reviewing a diff.
    #
    if ns:
        ET.register_namespace("", ns)

    profile = managed_profile(root, ns)
    serves_plugin = profile is not None or offers(root, ns, url)
    missing = [(repo_id, extra) for repo_id, extra in extras if not offers(root, ns, extra)]
    if serves_plugin and not missing:
        print(f"a repository for {url} (or profile {PROFILE_ID}) is already present; leaving settings.xml unchanged")
        return 0

    if profile is None:
        profile = sub(child(root, "profiles", ns), "profile", ns)
        sub(profile, "id", ns, PROFILE_ID)
    if not serves_plugin:
        build_repository_block(child(profile, "repositories", ns), ns, "repository", REPO_ID, url)
        build_repository_block(child(profile, "pluginRepositories", ns), ns, "pluginRepository", REPO_ID, url)
    for repo_id, extra in missing:
        build_repository_block(child(profile, "pluginRepositories", ns), ns, "pluginRepository", repo_id, extra)

    active = child(root, "activeProfiles", ns)
    if not any((element.text or "").strip() == PROFILE_ID for element in findall(active, "activeProfile", ns)):
        sub(active, "activeProfile", ns, PROFILE_ID)

    if hasattr(ET, "indent"):
        ET.indent(tree, space="  ")
    tree.write(path, encoding="UTF-8", xml_declaration=True)
    added = ([] if serves_plugin else [url]) + [extra for _, extra in missing]
    print(f"merged profile {PROFILE_ID} ({', '.join(added)}) into {path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
