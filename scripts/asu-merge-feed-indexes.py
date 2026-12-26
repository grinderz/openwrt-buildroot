#!/usr/bin/env python3
"""Merge official OpenWrt feed indexes into locally published asu metadata.

The src build only produces packages selected in its config, but routers
also install packages from the official feeds via opkg. owut/asu compare
installed packages against the indexes served by the metadata server, so
sparse local indexes make every officially-installed package look missing.

For each packages/<arch>/<feed>/ under the metadata version dir, download
the official index.json and merge it with the local one. On a name
collision the highest version wins (dpkg/opkg comparison) — the same rule
opkg applies across repositories, so the served indexes always show what
the imagebuilder actually installs.

Third-party repositories from repositories-extra.conf files (the ones baked
into the imagebuilder image) are mirrored the same way: their index.json
(apk repositories, 25.12+) or Packages file (opkg) is converted to an
index.json feed and registered in feeds.conf, so owut's version checks see
them too.

Usage: asu-merge-feed-indexes.py [--self-url <public metadata url>] \
           <meta_version_dir> <official_version_url> [repositories-extra.conf ...]
For a tree managed by Make, pass the same --self-url and all the release's
repository files. See the README for a read-only --check-sources example.
"""

import argparse
import hashlib
import http.client
import json
import os
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

from extra_repos import UPSTREAM, render

# the publish log is usually a redirected file: with block buffering the
# retry/timeout lines show up only at exit, minutes after they happened
sys.stdout.reconfigure(line_buffering=True)

FETCH_TRIES = 3
FETCH_RETRY_DELAY = 2

# url -> body; every arch dir sees every repositories-extra.conf line, so
# without the cache each extra Packages file is downloaded once per arch.
# failures are cached too (None): a dead url is not retried per arch
_fetch_cache: dict[str, bytes | None] = {}
# urls that stayed unreachable after all tries. Official feed indexes: a
# merge that silently kept a sparse local index would make owut report
# every official package as missing, so main() turns these into a non-zero
# exit. Third-party repositories: a warning only — a flaky host must not
# block publishing every target, the previously mirrored index (if any)
# stays in place
fetch_failures: list[str] = []
extra_failures: list[str] = []
# (repositories-extra.conf, line) already warned about as malformed
_bad_lines: set[tuple[str, str]] = set()


def fetch(
    url: str, quiet_404: bool = False, failures: list[str] | None = None
) -> bytes | None:
    if failures is None:
        failures = fetch_failures
    if url in _fetch_cache:
        # A URL can be both an optional mirror and a required official
        # index. A cached timeout is still an error for the second caller.
        if url in extra_failures and url not in failures:
            failures.append(url)
        return _fetch_cache[url]
    body = None
    for attempt in range(1, FETCH_TRIES + 1):
        try:
            with urllib.request.urlopen(url, timeout=30) as res:
                body = res.read()
            break
        except urllib.error.HTTPError as e:
            # 404 is a definite answer (feed absent upstream), no retry;
            # silent for probes that have a fallback (index.json before
            # Packages)
            if e.code == 404:
                if not quiet_404:
                    print(f"   ! {url}: {e}")
                break
            print(f"   ! {url}: {e}")
        except (http.client.HTTPException, OSError) as e:
            print(f"   ! {url}: {e}")
        if attempt < FETCH_TRIES:
            time.sleep(FETCH_RETRY_DELAY)
    else:
        failures.append(url)
    _fetch_cache[url] = body
    return body


def write_atomic(path: Path, text: str) -> None:
    """nginx serves the metadata tree live: never expose a half-written file."""
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text)
    os.replace(tmp, path)


def fetch_index(
    url: str, quiet_404: bool = False, failures: list[str] | None = None
) -> dict | None:
    raw = fetch(url, quiet_404, failures)
    if raw is None:
        return None
    try:
        index = json.loads(raw)
        packages = index.get("packages") if isinstance(index, dict) else None
        if not isinstance(packages, dict) or not all(
            isinstance(v, str) and v for v in packages.values()
        ):
            raise ValueError("invalid package index")
    except ValueError as e:
        print(f"   ! {url}: {e}")
        if failures is None:
            fetch_failures.append(url)
        return None
    return index


def dpkg_vercmp(a: str, b: str) -> int:
    """dpkg/opkg version comparison: <0 if a<b, 0 if equal, >0 if a>b.

    opkg picks the highest version across repositories, so index merging
    must do the same or the served versions diverge from what the
    imagebuilder actually installs. [epoch:]upstream[-revision] are compared
    part by part like dpkg (1.2a-1 > 1.2-1, "-" is a separator, not a char).
    """

    def split(v: str) -> tuple[str, str, str]:
        epoch, sep, rest = v.partition(":")
        if not sep:
            epoch, rest = "0", v
        upstream, sep, revision = rest.rpartition("-")
        if not sep:
            upstream, revision = rest, ""
        return epoch, upstream, revision

    for pa, pb in zip(split(a), split(b), strict=True):
        if r := _vercmp_fragment(pa, pb):
            return r
    return 0


def _vercmp_fragment(a: str, b: str) -> int:
    """dpkg comparison of one version part (digit runs numeric, ~ lowest)."""

    def order(c: str) -> int:
        if c == "~":
            return -1
        if c.isdigit():
            return 0
        if c.isalpha():
            return ord(c)
        return ord(c) + 256

    ia = ib = 0
    while ia < len(a) or ib < len(b):
        while (ia < len(a) and not a[ia].isdigit()) or (
            ib < len(b) and not b[ib].isdigit()
        ):
            ac = order(a[ia]) if ia < len(a) else 0
            bc = order(b[ib]) if ib < len(b) else 0
            if ac != bc:
                return ac - bc
            ia += 1
            ib += 1
        while ia < len(a) and a[ia] == "0":
            ia += 1
        while ib < len(b) and b[ib] == "0":
            ib += 1
        sa = ia
        while ia < len(a) and a[ia].isdigit():
            ia += 1
        sb = ib
        while ib < len(b) and b[ib].isdigit():
            ib += 1
        da, db = a[sa:ia], b[sb:ib]
        if len(da) != len(db):
            return len(da) - len(db)
        if da != db:
            return 1 if da > db else -1
    return 0


def merge_packages(official: dict[str, str], local: dict[str, str]) -> dict[str, str]:
    """Union of both, highest version wins (matching opkg repo behavior)."""
    merged = dict(official)
    for name, version in local.items():
        if name not in merged or dpkg_vercmp(version, merged[name]) > 0:
            merged[name] = version
    return merged


def parse_packages(raw: str, arch: str | None = None) -> dict[str, str]:
    """opkg Packages file -> {name: version}, optionally filtered by arch.

    Mixed feeds carry entries for several architectures ('all' plus a
    native one), so filtering has to happen per entry, not per feed.
    """
    packages: dict[str, str] = {}
    entry: dict[str, str] = {}

    def flush() -> None:
        name, version = entry.get("Package"), entry.get("Version")
        pkg_arch = entry.get("Architecture")
        if (
            name
            and version
            and (arch is None or pkg_arch is None or pkg_arch in (arch, "all"))
            and (name not in packages or dpkg_vercmp(version, packages[name]) > 0)
        ):
            packages[name] = version

    for line in raw.splitlines():
        if not line.strip():
            flush()
            entry = {}
        elif not line.startswith(" ") and ": " in line:
            key, value = line.split(": ", 1)
            entry[key] = value.strip()
    flush()
    return packages


def fetch_extra_packages(url: str, arch: str) -> dict[str, str] | None:
    """{name: version} of an extra repository, filtered to one architecture.

    index.json first: apk repositories (25.12+) ship it next to the binary
    packages.adb, and buildbot-style opkg repositories next to Packages.
    Plain opkg repositories only have Packages, parsed as a fallback.
    None when neither could be fetched or the index is for another arch.
    An empty matching JSON index is an explicit removal. Every arch sees every
    repositories-extra.conf line, so entries built for a different
    architecture are dropped.
    """
    index = fetch_index(f"{url}/index.json", quiet_404=True, failures=extra_failures)
    if index is not None:
        index_arch = index.get("architecture")
        if index_arch and index_arch not in (arch, "all"):
            return None
        return dict(index.get("packages", {}))
    raw = fetch(f"{url}/Packages", failures=extra_failures)
    if raw is None:
        return None
    try:
        text = raw.decode()
    except UnicodeDecodeError:
        print("   ! Invalid UTF-8 in extra Packages index")
        return None
    return parse_packages(text, arch) or None


def mirror_extra_repos(
    arch_dir: Path,
    repo_files: dict[str, list[str]],
    self_urls: list[str],
    *,
    write_feeds: bool,
) -> None:
    feeds_conf = arch_dir / "feeds.conf"
    feeds_text = feeds_conf.read_text() if write_feeds and feeds_conf.is_file() else ""
    seen: set[tuple[str, str]] = set()

    for repo_file, lines in repo_files.items():
        for line in lines:
            fields = line.split()
            if not fields or fields[0].startswith("#"):
                continue
            if len(fields) != 3 or fields[0] != "src/gz":
                # a bare apk url (.../packages.adb) has no feed name to key
                # the index by; every arch dir sees the line, warn once
                if (repo_file, line) not in _bad_lines:
                    _bad_lines.add((repo_file, line))
                    print(
                        f" - WARNING {repo_file}: not 'src/gz <name> <url>', "
                        f"skipped: {line}"
                    )
                continue
            _, feed, url = fields
            # the imagebuilder side (ib-add-repos.sh) accepts an apk style
            # url naming the index file; the indexes here sit next to it
            url = url.rstrip("/").removesuffix("/packages.adb")

            # repositories served by this very metadata tree (local_core on
            # the asu metadata server, written as @ASU_UPSTREAM_CUSTOM@): their
            # packages are published here directly, and the server is not up
            # yet while publishing
            # nginx-cors.conf routes only these paths to the metadata server.
            # A separate mirror may share its origin under e.g. /openwrt/.
            if url.startswith(UPSTREAM) or any(
                url.startswith((s + "releases/", s + "snapshots/")) for s in self_urls
            ):
                print(f" - extra {feed}: served by this metadata tree, skipped")
                continue

            # Multiple URLs can contribute to one feed (e.g. modemfeed).
            # Refresh each independently so a failure preserves only that
            # URL's last good packages. Keep private URLs out of filenames.
            if (feed, url) in seen:
                continue
            seen.add((feed, url))
            feed_dir = arch_dir / feed
            key = hashlib.sha256(url.encode()).hexdigest()
            index_file = feed_dir / f".asu-extra-{key}.json"
            packages = fetch_extra_packages(url, arch_dir.name)
            if packages is None:
                kept = index_file.is_file()
                print(
                    f" - extra {feed}: no usable index for {arch_dir.name}, "
                    + ("previous index kept" if kept else "skipped")
                )
                continue
            if not packages and not index_file.is_file():
                print(f" - extra {feed}: no {arch_dir.name} packages, skipped")
                continue
            feed_dir.mkdir(exist_ok=True)
            text = json.dumps({"architecture": arch_dir.name, "packages": packages})
            write_atomic(index_file, text)
            served = feed_dir / "index.json"
            if not served.is_file() or (feed_dir / ".asu-retired").is_file():
                write_atomic(served, text)
            # A mirrored extra repository can also use an official feed name.
            (feed_dir / ".asu-official").unlink(missing_ok=True)
            (feed_dir / ".asu-retired").unlink(missing_ok=True)
            if write_feeds and f"src/gz {feed} " not in feeds_text:
                if feeds_text and not feeds_text.endswith("\n"):
                    feeds_text += "\n"
                feeds_text += f"src/gz {feed} {url}\n"
            print(f" - extra {arch_dir.name}/{feed}: {len(packages)} packages")

    if write_feeds:
        write_atomic(feeds_conf, feeds_text)


def save_direct_source(directory: Path) -> None:
    """Keep an unmanaged input before the first merge rewrites its index."""
    source = directory / ".asu-source.json"
    index = directory / "index.json"
    if (
        index.is_file()
        and not source.exists()
        and not (directory / ".asu-official").exists()
        and not (directory / ".asu-retired").exists()
        and not any(directory.glob(".asu-extra-*.json"))
    ):
        write_atomic(source, index.read_text())


def local_index(feed_dir: Path) -> dict | None:
    """Rebuild from the inputs, before official overrides and deduplication."""
    data = None
    # The release marker binds this directory to a fixed set of URLs.
    extras = sorted(feed_dir.glob(".asu-extra-*.json"))
    for source in (feed_dir / ".asu-source.json", *extras):
        if source.is_file():
            index = json.loads(source.read_text())
            if data is None:
                data = index
            else:
                data["packages"] = merge_packages(data["packages"], index["packages"])
    return data


def dedupe_feed_indexes(arch_dir: Path) -> None:
    """Keep only the highest version of a package across all feed indexes.

    The asu server builds its merged arch index by updating a dict feed by
    feed, so for duplicate names the last feed wins regardless of version.
    opkg in the imagebuilder picks the highest version instead — drop the
    lower-version duplicates so the served index matches what gets built.
    """
    indexes: dict[Path, dict] = {}
    best: dict[str, str] = {}
    for index_file in sorted(arch_dir.glob("*/index.json")):
        if (index_file.parent / ".asu-retired").is_file():
            continue
        data = json.loads(index_file.read_text())
        indexes[index_file] = data
        for name, version in data.get("packages", {}).items():
            if name not in best or dpkg_vercmp(version, best[name]) > 0:
                best[name] = version

    removed = 0
    for index_file, data in indexes.items():
        packages = data.get("packages", {})
        drop = [n for n, v in packages.items() if v != best[n]]
        if not drop:
            continue
        for name in drop:
            del packages[name]
        removed += len(drop)
        write_atomic(index_file, json.dumps(data))
    if removed:
        print(f" - {arch_dir.name}: dropped {removed} lower-version duplicates")


def install_marker(marker: Path, expected: str) -> None:
    """Expose a complete marker without replacing a competing publisher's."""
    try:
        with tempfile.TemporaryDirectory(dir=marker.parent, prefix=".bind-") as tmp:
            staged = Path(tmp) / marker.name
            with staged.open("w") as stream:
                stream.write(expected)
                stream.flush()
                os.fsync(stream.fileno())
            try:
                os.link(staged, marker)
            except FileExistsError:
                raise SystemExit(
                    f"ASU source marker already exists at {marker}. "
                    "Wait for any active publication to finish and recheck the sources."
                ) from None
            except OSError as error:
                raise SystemExit(
                    f"Cannot create hard link for {marker}: {error.strerror}. "
                    "The ASU metadata filesystem must support hard links."
                ) from None
    except OSError as err:
        raise SystemExit(f"Cannot prepare ASU source marker {marker}: {err}") from None


def bind_sources(
    meta_dir: Path,
    official_url: str,
    repo_files: dict[str, list[str]],
    self_urls: list[str],
    *,
    check_only: bool,
    source_only: bool,
) -> None:
    """Check release identity, binding a fresh tree only when ready to publish."""
    entries = sorted(
        {
            tuple(line.split())
            for lines in repo_files.values()
            for line in lines
            if line.strip() and not line.lstrip().startswith("#")
        }
    )
    # The release is served by nginx. Keep the resolved URLs out of this file.
    identity = [official_url, sorted(self_urls), entries]
    # Older markers with no self URL or feeds could mean either a pure
    # source build or a direct merge. Never guess which files they contain.
    if not self_urls and not entries:
        identity.append("source-only" if source_only else "merge")
    sources = json.dumps(identity)
    expected = hashlib.sha256(sources.encode()).hexdigest() + "\n"
    marker = meta_dir / ".asu-feed-sources"
    if marker.is_file():
        if marker.read_text() == expected:
            return
    elif not any((meta_dir / "packages").glob("*/feeds.conf")):
        # A fresh src tree can contain local indexes but no published feed list.
        if check_only:
            return
        meta_dir.mkdir(parents=True, exist_ok=True)
        install_marker(marker, expected)
        return
    raise SystemExit(
        f"ASU feed sources changed or unknown in {meta_dir}. "
        "Check ASU_MERGE_INDEXES (use 1 for both source and official targets), "
        "--self-url and the repository entries of every profile and device. "
        "For an intentional switch or a missing marker, move the release "
        "directory outside the served tree and republish all its targets. "
        "Existing feeds were not removed."
    )


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Merge official OpenWrt feed indexes into asu metadata"
    )
    sources = parser.add_mutually_exclusive_group()
    sources.add_argument(
        "--check-sources",
        action="store_true",
        help="reject incompatible sources without creating a release or marker",
    )
    sources.add_argument(
        "--prepare-sources",
        action="store_true",
        help="check or initialize the source marker before publishing any metadata",
    )
    parser.add_argument(
        "--source-only",
        action="store_true",
        help="check or prepare a local-only tree that must never be merged",
    )
    parser.add_argument("meta_dir", type=Path)
    parser.add_argument("official_url")
    parser.add_argument("extra_repo_files", nargs="*")
    parser.add_argument(
        "--no-feed-list",
        action="store_true",
        help="leave feeds.conf to the publisher so it can use its own mirror URLs",
    )
    parser.add_argument(
        "--staged-arch",
        type=Path,
        help="directory of official indexes already validated by the publisher",
    )
    parser.add_argument(
        "--staged-target",
        help="target/subtarget whose validated official core was just installed",
    )
    parser.add_argument(
        "--self-url",
        action="append",
        default=[],
        metavar="URL",
        help="public base URL of the metadata server (skip its releases/ and "
        "snapshots/ trees, but allow other paths on the same host)",
    )
    args = parser.parse_args()
    bind_only = args.check_sources or args.prepare_sources
    if args.source_only and (not bind_only or args.self_url or args.extra_repo_files):
        parser.error("--source-only requires a source check without extra inputs")
    self_urls = [u.rstrip("/") + "/" for u in args.self_url if u]

    meta_dir = args.meta_dir
    official_url = args.official_url.rstrip("/")
    extra_repo_files = {
        f: render(Path(f).read_text()).splitlines()
        for f in args.extra_repo_files
        if Path(f).is_file()
    }

    packages_dir = meta_dir / "packages"
    if not bind_only and not packages_dir.is_dir():
        print(f"no packages dir: {packages_dir}")
        return 1

    bind_sources(
        meta_dir,
        official_url,
        extra_repo_files,
        self_urls,
        check_only=args.check_sources,
        source_only=args.source_only,
    )
    if bind_only:
        return 0

    # Reuse the exact bytes that passed validation, without a second request.
    if args.staged_arch:
        for path in args.staged_arch.iterdir():
            feed = f"{args.staged_arch.name}/{path.name}"
            url = f"{official_url}/packages/{feed}/index.json"
            _fetch_cache[url] = path.read_bytes()

    # target packages (openwrt_core): toolchain runtime libs like libatomic
    # exist upstream but are absent from a src build unless selected
    for core in sorted((meta_dir / "targets").glob("*/*/packages")):
        target = "/".join(core.parts[-3:-1])
        target_index = core / "index.json"
        source = core / ".asu-source.json"
        official_only = (core / ".asu-official").is_file()
        if official_only and target == args.staged_target:
            continue
        if not source.is_file() and not target_index.is_file():
            continue
        save_direct_source(core)
        url = f"{official_url}/targets/{target}/packages/index.json"
        official = fetch_index(url)
        if official is None:
            if url not in fetch_failures and source.is_file():
                # Custom targets can legitimately have no official counterpart.
                write_atomic(target_index, source.read_text())
            print(f" - targets/{target}: no official index, skipping merge")
            continue
        if official_only:
            # Merging a past mirror back in would resurrect withdrawn packages.
            write_atomic(target_index, json.dumps(official))
            continue
        local = json.loads(source.read_text())
        local_packages = local.get("packages", {})
        merged = merge_packages(official.get("packages", {}), local_packages)
        local["packages"] = merged
        write_atomic(target_index, json.dumps(local))
        print(
            f" - targets/{target}: local {len(local_packages)}"
            f" + official {len(official.get('packages', {}))} -> {len(merged)}"
        )

    for arch_dir in sorted(p for p in packages_dir.iterdir() if p.is_dir()):
        # A mirror may use the very same feed name as a local build.
        for index in arch_dir.glob("*/index.json"):
            save_direct_source(index.parent)
        if extra_repo_files:
            mirror_extra_repos(
                arch_dir, extra_repo_files, self_urls, write_feeds=not args.no_feed_list
            )
        manifest = arch_dir / ".asu-official-feeds"
        listed = set(manifest.read_text().splitlines()) if manifest.is_file() else None
        for feed_dir in sorted(p for p in arch_dir.iterdir() if p.is_dir()):
            if (feed_dir / ".asu-retired").is_file():
                continue
            data = local_index(feed_dir)
            if data is None and not (feed_dir / "index.json").is_file():
                # An empty build directory does not declare a feed.
                continue
            feed = f"{arch_dir.name}/{feed_dir.name}"
            # Source-only trees have no manifest, so probe each feed as before.
            # A removed official name can still have an outdated URL returning 200.
            official = None
            if listed is None or feed_dir.name in listed:
                url = f"{official_url}/packages/{feed}/index.json"
                official = fetch_index(url, quiet_404=listed is None)
                if official is None and (listed is not None or url in fetch_failures):
                    if url not in fetch_failures:
                        fetch_failures.append(url)
                    continue
            local_count = len(data["packages"]) if data else 0
            official_count = len(official["packages"]) if official else 0
            if data is None:
                data = official
            elif official is not None:
                data["packages"] = merge_packages(
                    official["packages"], data["packages"]
                )
            if data is not None:
                write_atomic(feed_dir / "index.json", json.dumps(data))
                print(
                    f" - {feed}: local {local_count} + official {official_count}"
                    f" -> {len(data['packages'])}"
                )

        dedupe_feed_indexes(arch_dir)

    if extra_failures:
        print(
            f"warning: {len(extra_failures)} third-party url(s) unreachable"
            f" after {FETCH_TRIES} tries (previous indexes kept where present):"
        )
        for url in extra_failures:
            print(f"   ! {url}")
    if fetch_failures:
        print(f"{len(fetch_failures)} official index(es) unreachable or invalid:")
        for url in fetch_failures:
            print(f"   ! {url}")
        print("published indexes may be incomplete, re-run the publish")
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
