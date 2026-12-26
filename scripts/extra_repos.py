"""Resolve host-specific feed names and URLs before building or publishing."""

import os
import re
import sys
from pathlib import Path
from urllib.parse import urlsplit

BASE = "@CUSTOM_FEED_BASE@"
PREFIX = "@CUSTOM_FEED_PREFIX@"
UPSTREAM = "@ASU_UPSTREAM_CUSTOM@"


def _resolve(text: str, upstream: str | None) -> str:
    """Leave the ASU self-reference intact when merging its own indexes."""
    enabled = os.environ.get("CUSTOM_FEEDS", "1")
    if enabled == "0":
        return "".join(
            line
            for line in text.splitlines(keepends=True)
            if BASE not in line and PREFIX not in line and UPSTREAM not in line
        )
    if enabled != "1":
        raise SystemExit("CUSTOM_FEEDS must be 0 or 1")

    if UPSTREAM in text and upstream is not None:
        if not upstream:
            raise SystemExit("Set ASU_UPSTREAM_CUSTOM to render the local core feed")
        text = text.replace(UPSTREAM, upstream.rstrip("/"))
    if BASE not in text and PREFIX not in text:
        return text

    base = os.environ.get("CUSTOM_FEED_BASE", "").rstrip("/")
    prefix = os.environ.get("CUSTOM_FEED_PREFIX", "")
    if not base or not prefix:
        raise SystemExit(
            "Set CUSTOM_FEED_BASE and CUSTOM_FEED_PREFIX in XDG_BUILDROOT/config.mk "
            "or local.mk, or use CUSTOM_FEEDS=0 for public builds"
        )
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", prefix):
        raise SystemExit("Invalid CUSTOM_FEED_PREFIX")
    try:
        url = urlsplit(base)
        valid = (
            url.scheme in ("http", "https")
            and url.hostname
            and url.port != 0
            and not re.search(r"[\s@?#]", base)
        )
    except ValueError:
        valid = False
    if not valid:
        raise SystemExit("CUSTOM_FEED_BASE must be an HTTP(S) URL without credentials")
    return text.replace(BASE, base).replace(PREFIX, prefix)


def render(text: str, upstream: str | None = None) -> str:
    """Check the final directory name, including any release and ABI suffix."""
    # A commented template needs no private settings. Keep ordinary comments.
    text = "".join(
        line
        for line in text.splitlines(keepends=True)
        if not (
            line.lstrip().startswith("#")
            and any(token in line for token in (BASE, PREFIX, UPSTREAM))
        )
    )
    rendered = _resolve(text, upstream)
    for line in rendered.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[0] == "src/gz" and len(fields[1].encode()) > 255:
            raise SystemExit("Rendered feed name exceeds 255 bytes")
    # Both imagebuilder recipes concatenate fragments from separate files.
    if rendered and not rendered.endswith("\n"):
        rendered += "\n"
    return rendered


if __name__ == "__main__":
    upstream = os.environ.get("ASU_UPSTREAM_CUSTOM", "")
    for filename in sys.argv[1:]:
        sys.stdout.write(render(Path(filename).read_text(), upstream))
