#!/usr/bin/env python3
"""Scrub secret values out of the step logs before they are uploaded as an artifact.

GitHub masks registered secrets in the *live* log only. Artifact bytes are uploaded exactly
as written, so anything a Maven plugin echoed to stdout — a settings.xml dump, a wagon
authentication trace — would leave the runner in the clear.

Secret names come from CODIQO_REDACT_ENV_NAMES (newline or comma separated). The passwords,
passphrases, tokens and HTTP header values inside the settings.xml are secrets of their own: a build prints
one of them, hardly ever the whole file. Values are replaced byte-wise, longest first, so a secret that contains another is not partly revealed.
Base64 forms are covered because HTTP Basic auth traces carry the credential encoded, and JSON
forms because the review trace is JSON, which escapes quotes and backslashes.

With --filter it scrubs standard input to standard output instead, for lines echoed to a live log.
With --masks it prints a GitHub ::add-mask:: command for each credential in the settings.xml.

Best-effort by design: the caller ignores a non-zero exit and warns instead, because losing
the log artifact would cost more than it saves.
"""

import base64
import json
import os
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path
from urllib.parse import quote, quote_plus
from xml.sax.saxutils import escape

ALWAYS = ("CODIQO_API_KEY", "CODIQO_SETTINGS_XML")
MIN_LENGTH = 8
PLACEHOLDER = b"***"
ENV_PLACEHOLDER = re.compile(r"\$\{env\.([^}]+)\}")
CREDENTIAL_NAME = re.compile(r"password|passphrase|token|secret")


def warn(message: str) -> None:
    """A warning in the CI's own form: a GitHub annotation, or a highlighted line in a GitLab log."""
    if os.environ.get("GITLAB_CI") == "true":
        print(f"\033[33mWARNING: {message}\033[0m")
    else:
        print(f"::warning::{message}")


def secret_names() -> list[str]:
    raw = os.environ.get("CODIQO_REDACT_ENV_NAMES", "")
    names = [part.strip() for chunk in raw.split("\n") for part in chunk.split(",")]
    names = [name for name in names if name]
    for name in ALWAYS:
        if name not in names:
            names.append(name)
    return names


def settings_xml() -> bytes:
    return os.environb.get(b"CODIQO_SETTINGS_XML", b"")


def filled_in(text: str) -> str:
    """The text as Maven reads it, with every ${env.NAME} that has a value here replaced."""
    return ENV_PLACEHOLDER.sub(lambda match: os.environ.get(match[1], match[0]), text)


def settings_texts() -> tuple[list[str], list[str]]:
    """The user names and the credentials the settings.xml holds, as Maven reads them.

    A credential is the text of any element named like one, a profile's <gpg.passphrase> or
    <sonar.token> included, and the value of an HTTP header, in either form Maven's transports take.
    """
    users: list[str] = []
    secrets: list[str] = []
    try:
        root = ET.fromstring(settings_xml())
    except ET.ParseError:
        # Maven cannot read such a file either, but it still holds what it holds
        text = os.fsdecode(settings_xml())
        users = re.findall(r"<username>(.*?)</username>", text, re.S)
        secrets = [match[1] for match in re.findall(r"<([\w.-]*(?:password|passphrase)|value)>(.*?)</\1>", text, re.S)]
        return users, secrets
    for element in root.iter():
        name = element.tag.rsplit("}", 1)[-1].lower()
        if name == "username":
            users.append(element.text or "")
        elif CREDENTIAL_NAME.search(name):
            secrets.append(element.text or "")
        elif name.endswith("headers"):
            secrets += [child.text or "" for child in element.iter() if child.tag.rsplit("}", 1)[-1] == "value"]
    return users, secrets


def basic_auth_users() -> list[bytes]:
    """Usernames that could precede a secret in a Basic-auth header.

    Taken from the <username> elements of the settings.xml we were given, rather than a
    hardcoded list: that covers whatever registry the caller actually uses, and keeps this
    script free of any one provider's conventions.
    """
    names = [filled_in(text).strip() for text in settings_texts()[0]]
    return [os.fsencode(name) for name in dict.fromkeys(names) if name]


def settings_secrets() -> list[bytes]:
    out = []
    for text in settings_texts()[1]:
        value = filled_in(text).strip()
        if re.fullmatch(r"\$\{[^}]*\}", value):
            continue
        out.append(value)
        # "Bearer <token>": a tool may print the token without its scheme
        scheme = re.fullmatch(r"[A-Za-z][A-Za-z0-9_-]*\s+(\S+)", value)
        if scheme:
            out.append(scheme[1])
    return [os.fsencode(value) for value in dict.fromkeys(out) if len(os.fsencode(value)) >= MIN_LENGTH]


def unset_names() -> list[str]:
    """Variables a secret is expected in that have no value here, so it cannot be looked for."""
    names = [name for name in secret_names() if name not in ALWAYS]
    for text in settings_texts()[1] if settings_xml() else []:
        names += ENV_PLACEHOLDER.findall(text)
    return [name for name in dict.fromkeys(names) if not os.environ.get(name)]


def url_escaped(value: bytes) -> list[bytes]:
    """Percent-encoded as strictly as possible, as Java's URI does it, and as a form does it."""
    forms = [quote(value, safe=""), quote(value, safe="!$&'()*+,;="), quote_plus(value)]
    lower = [re.sub(r"%[0-9A-F]{2}", lambda match: match[0].lower(), form) for form in forms]
    return [form.encode() for form in forms + lower]


def json_escaped(value: bytes) -> list[bytes]:
    text = os.fsdecode(value)
    return [os.fsencode(json.dumps(text, ensure_ascii=ascii_only)[1:-1]) for ascii_only in (False, True)]


def variants(value: bytes, users: list[bytes]) -> list[bytes]:
    """Every encoding of the secret that could plausibly appear in a log."""
    out = [value]
    if b"\n" in value:
        out.append(value.replace(b"\n", b"\r\n"))
    # as inject-plugin-repository.py writes it to settings.xml, and as a URL carries it
    text = os.fsdecode(value)
    out += [os.fsencode(escape(text)), os.fsencode(escape(text, {'"': "&quot;", "'": "&apos;"}))]
    out += url_escaped(value)
    # twice for JSON that a tool printed and the trace, itself JSON, quotes
    for once in json_escaped(value):
        out += [once, *json_escaped(once)]
    out.append(base64.b64encode(value))
    # Maven and wagon log Basic auth as base64("user:secret"), so the raw value alone is not
    # enough to catch a leaked credential.
    for user in users:
        out.append(base64.b64encode(user + b":" + value))
    return out


def collect() -> list[bytes]:
    needles: list[bytes] = []
    users = basic_auth_users() if settings_xml() else []
    values = [os.environb.get(name.encode(), b"") for name in secret_names()]
    # a secret created from a file often ends in a newline, which no tool prints with it
    values += [value.strip() for value in values]
    values += settings_secrets() if settings_xml() else []
    for raw in values:
        if len(raw) < MIN_LENGTH:
            continue
        for candidate in variants(raw, users):
            if len(candidate) >= MIN_LENGTH and candidate not in needles:
                needles.append(candidate)
    # Longest first: otherwise a shorter secret that is a prefix of a longer one would be
    # replaced inside it and leave the remainder exposed.
    needles.sort(key=len, reverse=True)
    return needles


def scrub(data: bytes, needles: list[bytes]) -> bytes:
    for needle in needles:
        data = data.replace(needle, PLACEHOLDER)
    return data


def main() -> int:
    if sys.argv[1:] == ["--filter"]:
        sys.stdout.buffer.write(scrub(sys.stdin.buffer.read(), collect()))
        return 0
    if sys.argv[1:] == ["--masks"]:
        for value in settings_secrets():
            text = os.fsdecode(value).replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
            print(f"::add-mask::{text}")
        return 0

    logs_dir = Path(os.environ.get("CODIQO_LOGS_DIR", ""))
    if not logs_dir.is_dir():
        print(f"no log directory at {logs_dir}; nothing to redact")
        return 0

    missing = unset_names()
    if missing:
        warn(f"no value here for {', '.join(missing)}: if a build printed it, the logs still hold it")

    needles = collect()
    if not needles:
        print("no secret values available to redact")
        return 0

    scrubbed = 0
    scanned = 0
    for path in sorted(logs_dir.rglob("*")):
        # Never follow a symlink: it could point outside the log directory.
        if path.is_symlink() or not path.is_file():
            continue
        scanned += 1
        try:
            data = path.read_bytes()
        except OSError as err:
            warn(f"could not read {path.name}: {err}")
            continue
        clean = scrub(data, needles)
        if clean != data:
            try:
                path.write_bytes(clean)
                scrubbed += 1
            except OSError as err:
                warn(f"could not rewrite {path.name}: {err}")

    print(f"redaction scanned {scanned} file(s), rewrote {scrubbed}, using {len(needles)} pattern(s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
