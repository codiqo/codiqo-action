#!/usr/bin/env python3
"""Scrub secret values out of the step logs before they are uploaded as an artifact.

GitHub masks registered secrets in the *live* log only. Artifact bytes are uploaded exactly
as written, so anything a Maven plugin echoed to stdout — a settings.xml dump, a wagon
authentication trace — would leave the runner in the clear.

Secret names come from CODIQO_REDACT_ENV_NAMES (newline or comma separated). The passwords,
passphrases and HTTP header values inside the settings.xml are secrets of their own: a build prints
one of them, hardly ever the whole file. Values are replaced byte-wise, longest first, so a secret that contains another is not partly revealed.
Base64 forms are covered because HTTP Basic auth traces carry the credential encoded, and JSON
forms because the review trace is JSON, which escapes quotes and backslashes.

With --filter it scrubs standard input to standard output instead, for lines echoed to a live log.

Best-effort by design: the caller ignores a non-zero exit and warns instead, because losing
the log artifact would cost more than it saves.
"""

import base64
import html
import json
import os
import re
import sys
from pathlib import Path
from urllib.parse import quote
from xml.sax.saxutils import escape

ALWAYS = ("CODIQO_API_KEY", "CODIQO_SETTINGS_XML")
MIN_LENGTH = 8
PLACEHOLDER = b"***"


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


def settings_values(raw: bytes) -> list[bytes]:
    """An element's text as the file spells it, and as Maven reads it: unwrapped, unescaped and with
    every ${env.NAME} filled in. A placeholder with no value here is no secret and yields nothing."""
    raw = raw.strip()
    cdata = re.fullmatch(rb"<!\[CDATA\[(.*)\]\]>", raw, re.S)
    text = cdata[1] if cdata else os.fsencode(html.unescape(os.fsdecode(raw)))
    read = re.sub(rb"\$\{env\.([^}]+)\}", lambda match: os.environb.get(match[1], match[0]), text)
    if re.fullmatch(rb"\$\{[^}]*\}", read):
        return []
    return [read] if read != text else [read, raw]


def basic_auth_users() -> list[bytes]:
    """Usernames that could precede a secret in a Basic-auth header.

    Taken from the <username> elements of the settings.xml we were given, rather than a
    hardcoded list: that covers whatever registry the caller actually uses, and keeps this
    script free of any one provider's conventions.
    """
    found = re.findall(rb"<username>(.*?)</username>", settings_xml(), re.S)
    return [name for name in dict.fromkeys(value for raw in found for value in settings_values(raw)) if name]


def settings_secrets() -> list[bytes]:
    """The credentials the settings.xml holds."""
    out = []
    for match in re.findall(rb"<(password|passphrase)>(.*?)</\1>", settings_xml(), re.S):
        out += settings_values(match[1])
    for headers in re.findall(rb"<httpHeaders>(.*?)</httpHeaders>", settings_xml(), re.S):
        for raw in re.findall(rb"<value>(.*?)</value>", headers, re.S):
            for value in settings_values(raw):
                out.append(value)
                # "Bearer <token>": a tool may print the token without its scheme
                scheme = re.fullmatch(rb"[A-Za-z][A-Za-z0-9_-]*\s+(\S+)", value)
                if scheme:
                    out.append(scheme[1])
    return out


def json_escaped(value: bytes) -> list[bytes]:
    text = os.fsdecode(value)
    return [os.fsencode(json.dumps(text, ensure_ascii=ascii_only)[1:-1]) for ascii_only in (False, True)]


def variants(value: bytes, users: list[bytes]) -> list[bytes]:
    """Every encoding of the secret that could plausibly appear in a log."""
    out = [value]
    if b"\n" in value:
        out.append(value.replace(b"\n", b"\r\n"))
    # as inject-plugin-repository.py writes it to settings.xml, and as a URL carries it
    out.append(os.fsencode(escape(os.fsdecode(value))))
    out.append(quote(value, safe="").encode())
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
    users = basic_auth_users()
    for raw in [os.environb.get(name.encode(), b"") for name in secret_names()] + settings_secrets():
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

    logs_dir = Path(os.environ.get("CODIQO_LOGS_DIR", ""))
    if not logs_dir.is_dir():
        print(f"no log directory at {logs_dir}; nothing to redact")
        return 0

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
