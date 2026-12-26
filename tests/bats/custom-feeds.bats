#!/usr/bin/env bats

# Exercise real Make recipes with synthetic host settings. Replace Docker
# with a recorder so neither images nor containers are created.
setup() {
    # The outer make passes its CLI overrides to every nested make via MAKEFLAGS.
    unset MAKEFLAGS MFLAGS MAKEOVERRIDES XDG_BUILDROOT
    unset CUSTOM_FEEDS CUSTOM_FEED_BASE CUSTOM_FEED_PREFIX ASU_UPSTREAM_CUSTOM ASU_MERGE_INDEXES
    export HOME="$BATS_TEST_TMPDIR/home" XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/config"
    mkdir -p "$BATS_TEST_TMPDIR/work" "$XDG_CONFIG_HOME/openwrt-buildroot"
    cd "$BATS_TEST_TMPDIR/work" || return
    root="$BATS_TEST_DIRNAME/../.."
    cp -R "$root"/{Makefile,versions,scripts,imagebuilder} .
    export PATH="$PWD:$PATH"
    cat > docker <<'SH'
#!/bin/sh
echo "$1" >> calls
exit 9
SH
    chmod +x docker
    export OWRT_RELEASE=25.12.6 SRC_TARGET=ramips SRC_SUBTARGET=mt7621
    tmp="artifacts/img/$OWRT_RELEASE/tmp"
    release="asu/metadata/releases/$OWRT_RELEASE"
    src_profile="openwrt-$OWRT_RELEASE/bin/targets/ramips/mt7621/profiles.json"
}

# A fresh src target without package indexes exercises publication offline.
publish_src_profile() {
    mkdir -p "${src_profile%/*}"
    echo '{"arch_packages":"test"}' > "$src_profile"
    run make asu.meta.publish ASU_COMPOSE=true SRC_TARGET=ramips SRC_SUBTARGET=mt7621
    [ "$status" -eq 0 ]
    cmp "$src_profile" "$release/targets/ramips/mt7621/profiles.json"
    [ -s "$release/.asu-feed-sources" ]
}

@test "official, src and runtime imagebuilders resolve the same private feeds" {
    cat > "$XDG_CONFIG_HOME/openwrt-buildroot/config.mk" <<'MK'
CUSTOM_FEED_BASE := https://packages.example.org/openwrt/
CUSTOM_FEED_PREFIX := lab
ASU_UPSTREAM_CUSTOM := https://meta.example.org
MK
    for target in img.src img.official img; do
        run make "$target.profile.securifi_almond-3s"
        [ "$status" -ne 0 ]
        file="$tmp/ib-repositories-extra.conf"
        if [ "$target" = img ]; then file="$tmp/repositories-extra.conf"; fi
        [ "$(grep -c '^src/gz lab_.* https://packages.example.org/openwrt/releases/' "$file")" -eq 3 ]
        grep -q '^src/gz local_core https://meta.example.org/releases/' "$file"
        run grep -q '@CUSTOM_FEED_' "$file"
        [ "$status" -eq 1 ]
    done
    [ "$(cat calls)" = $'buildx\nbuildx\nrun' ]
}

@test "incomplete settings stop the build and ASU publication before side effects" {
    for target in img.src.profile.rpi-3 asu.meta.publish asu.meta.publish.official; do
        run make "$target" CURL=false CUSTOM_FEED_PREFIX=lab
        [ "$status" -ne 0 ]
        [[ "$output" == *CUSTOM_FEED_BASE* ]]
    done
    [ ! -e calls ]
    [ ! -e asu/metadata ]
    run make img.profile.rpi-3 CUSTOM_FEED_BASE=https://packages.example.org CUSTOM_FEED_PREFIX=../bad
    [ "$status" -ne 0 ]
    [[ "$output" == *'Invalid CUSTOM_FEED_PREFIX'* ]]
    [ ! -e calls ]
}

@test "bad values and raw templates never reach the package manager" {
    repos=imagebuilder/24.10.8/profiles/securifi_almond-3s/repositories-extra.conf
    export ASU_UPSTREAM_CUSTOM=https://meta.example.org
    export CUSTOM_FEED_PREFIX=lab
    for bad in 'bad-feed' 'https://user@example.org' 'https://example.org/path?query' 'https://example.org:bad'; do
        run env CUSTOM_FEED_BASE="$bad" python3 -B scripts/extra_repos.py "$repos"
        [ "$status" -ne 0 ]
        [[ "$output" == *'CUSTOM_FEED_BASE'* && "$output" != *"$bad"* ]]
    done
    echo untouched > repositories.conf
    run scripts/ib-add-repos.sh "$repos"
    [ "$status" -ne 0 ]
    [ "$(cat repositories.conf)" = untouched ]
}

@test "all private opkg and apk profiles have three configurable feed entries" {
    export ASU_UPSTREAM_CUSTOM=https://meta.example.org
    export CUSTOM_FEED_PREFIX=local CUSTOM_FEED_BASE=https://packages.example.org/openwrt
    private=0
    for f in imagebuilder/*/profiles/*/repositories-extra.conf; do
        grep -q '@CUSTOM_FEED_BASE@' "$f" || continue
        run python3 -B scripts/extra_repos.py "$f"
        [ "$status" -eq 0 ]
        [ "$(grep -c '^src/gz local_.* https://packages.example.org/openwrt/releases/' <<< "$output")" -eq 3 ]
        [[ "$output" != *'@CUSTOM_FEED_'* ]]
        private=$((private + 1))
    done
    [ "$private" -gt 0 ]
}

@test "public opkg and apk images omit local core as well as private feeds" {
    for version in 24.10.8 25.12.6; do
        run make img.src.profile.securifi_almond-3s OWRT_RELEASE="$version" CUSTOM_FEEDS=0
        [ "$status" -ne 0 ]
        file="artifacts/img/$version/tmp/ib-repositories-extra.conf"
        grep -q '^src/gz ' "$file"
        run grep -Eq 'local_core|@ASU_|@CUSTOM_FEED_' "$file"
        [ "$status" -eq 1 ]
    done
    [ "$(cat calls)" = $'buildx\nbuildx' ]
    echo 'src/gz local_core @ASU_UPSTREAM_CUSTOM@/local' > core-only
    run env CUSTOM_FEEDS=0 python3 -B scripts/extra_repos.py core-only
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "public builds and unrelated profiles work without host settings" {
    run make img.profile.rpi-3 CUSTOM_FEEDS=0
    [ "$status" -ne 0 ]
    run grep -q '@CUSTOM_FEED_' "$tmp/repositories-extra.conf"
    [ "$status" -eq 1 ]
    run make img.profile.rpi-4 OWRT_RELEASE=24.10.8
    [ "$status" -ne 0 ]
    [ "$(cat calls)" = $'run\nrun' ]
}

@test "separate repository files stay on separate lines and disabled entries need no settings" {
    printf 'src/gz first https://example.org/1' > first
    printf 'src/gz second https://example.org/2' > second
    python3 -B scripts/extra_repos.py first second > rendered
    printf 'src/gz first https://example.org/1\nsrc/gz second https://example.org/2\n' > expected
    cmp expected rendered

    echo '  #src/gz @CUSTOM_FEED_PREFIX@_test @CUSTOM_FEED_BASE@/test' > third
    echo '#src/gz core @ASU_UPSTREAM_CUSTOM@/local' >> third
    cat second >> third
    python3 -B scripts/extra_repos.py third | grep -Fxq 'src/gz second https://example.org/2'
    python3 -B scripts/asu-merge-feed-indexes.py --check-sources metadata https://example.org third
}

@test "direct ASU merges render private entries and skip the local metadata server" {
    mkdir -p metadata/packages/test
    cat > repos <<'CONF'
src/gz local_core @ASU_UPSTREAM_CUSTOM@/local
src/gz own https://packages.example.org/releases/test/packages
src/gz snapshot https://packages.example.org/snapshots/targets/test
src/gz @CUSTOM_FEED_PREFIX@_test @CUSTOM_FEED_BASE@/releases/test
CONF
    export CUSTOM_FEED_BASE=https://packages.example.org/openwrt CUSTOM_FEED_PREFIX=mirror
    python3 -B - <<'PY'
import io
import runpy
import sys
import urllib.request

def fetch(url, timeout):
    if url == "https://packages.example.org/openwrt/releases/test/index.json":
        return io.BytesIO(b'{"packages":{"demo":"1"}}')
    assert url == "https://official.example.org/packages/test/mirror_test/index.json", url
    return io.BytesIO(b'{"packages":{}}')

urllib.request.urlopen = fetch
sys.path.insert(0, "scripts")
sys.argv = ["asu-merge-feed-indexes.py", "--self-url", "https://packages.example.org/",
            "metadata", "https://official.example.org", "repos"]
runpy.run_path("scripts/asu-merge-feed-indexes.py", run_name="__main__")
PY
    grep -q 'demo' metadata/packages/test/mirror_test/index.json
    grep -q '^src/gz mirror_test https://packages.example.org/openwrt/releases/test$' metadata/packages/test/feeds.conf
}

@test "ASU can change feeds after a missing or malformed first src profile" {
    run make asu.meta.publish CUSTOM_FEEDS=0
    [ "$status" -ne 0 ]
    [[ "$output" == *"profiles.json not found"* ]]
    [ ! -e "$release/.asu-feed-sources" ]

    mkdir -p "${src_profile%/*}"
    echo '{' > "$src_profile"
    run make asu.meta.publish CUSTOM_FEEDS=0 SRC_TARGET=ramips SRC_SUBTARGET=mt7621
    [ "$status" -ne 0 ]
    [ ! -e "$release/.asu-feed-sources" ]

    export CUSTOM_FEED_BASE=https://packages.example.org/openwrt CUSTOM_FEED_PREFIX=first
    publish_src_profile
}

mock_official_downloads() {
    echo '{"packages":{}}' > official-index
    echo '{"arch_packages":"test"}' > official-profile
    cat > fetch <<'SH'
#!/bin/sh
url=${3:-$1}
if [ "${url##*/}" = "$FAIL" ]; then
    echo "$FAIL" >> requests
    exit 9
fi
case "$url" in
    */profiles.json) echo profile >> profiles-fetched; cat official-profile > "$2" ;;
    */kmods/*/index.json) cat kmods.json > "$2" ;;
    */packages/*/*/index.json) cat "$(basename "$(dirname "$url")").json" > "$2" ;;
    */packages/index.json) cat official-index > "$2" ;;
    */feeds.conf) cat official-feeds ;;
    *) exit 8 ;;
esac
SH
    chmod +x fetch
}

@test "ASU can change feeds after a failed first official mirror" {
    mock_official_downloads
    for file in profiles.json index.json feeds.conf; do
        run make asu.meta.publish.official CUSTOM_FEEDS=0 CURL=./fetch FAIL="$file"
        [ "$status" -ne 0 ]
        [ "$(tail -1 requests)" = "$file" ]
        [ ! -e "$release/.asu-feed-sources" ]
        [ ! -e "$release/targets" ]
        [ -z "$(find asu/metadata -name '.publish.*' -print -quit)" ]
    done

    export CUSTOM_FEED_BASE=https://packages.example.org/openwrt CUSTOM_FEED_PREFIX=first
    publish_src_profile
}

publish_official() {
    run make asu.meta.publish.official ASU_COMPOSE=true CURL=./fetch CUSTOM_FEEDS=0 \
        SRC_TARGET=ramips SRC_SUBTARGET=mt7621 "$@"
}

@test "official publication refuses a disabled merge before fetching or binding" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{"demo":"1"}}' > base.json
    publish_official ASU_MERGE_INDEXES=0 FAIL=profiles.json
    [ "$status" -ne 0 ]
    [[ "$output" == *"requires ASU_MERGE_INDEXES=1"* ]]
    [ ! -e requests ]
    [ ! -e "$release" ]

    # The official target still overrides the host's default for source builds.
    echo 'ASU_MERGE_INDEXES := 0' > "$XDG_CONFIG_HOME/openwrt-buildroot/config.mk"
    publish_official
    [ "$status" -eq 0 ]
    grep -q '^src/gz base ' "$release/packages/test/feeds.conf"
    jq -e '.packages.demo == "1"' "$release/packages/test/base/index.json"
}

@test "ASU rejects invalid target indexes before binding or updating a release" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{}}' > base.json
    for data in '{}' '{"packages":null}' '{"packages":[]}' '{"packages":{"a":1}}' \
        '{"packages":{"a":""}}' '{"packages":{}} {"packages":{}}'; do
        echo "$data" > official-index
        publish_official
        [ "$status" -ne 0 ]
        [[ "$output" == *"Invalid package index"* ]]
        [ ! -e "$release" ]
    done
    echo '{"packages":{"valid":"1"}}' > official-index
    publish_official
    [ "$status" -eq 0 ]
    cp -R asu/metadata original
    echo '{"packages":null}' > official-index
    publish_official
    [ "$status" -ne 0 ]
    diff -r original asu/metadata

    mkdir -p "${src_profile%/*}/packages"
    echo '{"arch_packages":"test"}' > "$src_profile"
    cp official-index "${src_profile%/*}/packages/index.json"
    run make asu.meta.publish ASU_COMPOSE=true CUSTOM_FEEDS=0
    [ "$status" -ne 0 ]
    [[ "$output" == *"Invalid package index"* ]]
    diff -r original asu/metadata
}

@test "both publishers require one profile document and a single architecture directory" {
    mock_index_merges
    mkdir -p "${src_profile%/*}"
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{}}' > base.json
    publish_official
    [ "$status" -eq 0 ]
    cp -R asu/metadata before
    for data in '{"arch_packages":"a"} {"arch_packages":"b"}' '{"arch_packages":"arm/64"}' \
        '{"arch_packages":"test\n"}' '{"arch_packages":"."}' '{"arch_packages":0}'; do
        echo "$data" > official-profile
        cp official-profile "$src_profile"
        publish_official
        [ "$status" -ne 0 ]
        run make asu.meta.publish CUSTOM_FEEDS=0 ASU_COMPOSE=true
        [ "$status" -ne 0 ]
        diff -r before asu/metadata
    done
}

@test "official profile guard validates the staged download once before publishing" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{}}' > base.json
    guard=(make _asu.publish.official.profile.glinet_gl-mt6000 CUSTOM_FEEDS=0 ASU_COMPOSE=true CURL=./fetch)
    run "${guard[@]}"
    [ "$status" -ne 0 ]
    [[ "$output" == *"not in the official"* ]]
    [ ! -e "$release" ]
    echo '{"arch_packages":"test","profiles":{"glinet_gl-mt6000":{}}}' > official-profile
    run "${guard[@]}"
    [ "$status" -eq 0 ]
    [ "$(wc -l < profiles-fetched)" -eq 2 ]
    cmp official-profile "$release/targets/mediatek/filogic/profiles.json"
}

@test "the final feed name must fit on disk before rendering or binding ASU" {
    export CUSTOM_FEED_BASE=https://packages.example.org/openwrt
    CUSTOM_FEED_PREFIX=$(printf '%0180d' 0)
    export CUSTOM_FEED_PREFIX
    run python3 -B scripts/extra_repos.py imagebuilder/25.12.6/profiles/rpi-3/repositories-extra.conf
    [ "$status" -ne 0 ]
    [[ "$output" == *"exceeds 255 bytes"* ]]
    run make asu.meta.publish.official CURL=false
    [ "$status" -ne 0 ]
    [[ "$output" == *"exceeds 255 bytes"* ]]
    [ ! -e "$release" ]
    echo 'src/gz @CUSTOM_FEED_PREFIX@_ok @CUSTOM_FEED_BASE@/test' > repos
    run env CUSTOM_FEED_PREFIX="$(printf '%0252d' 0)" python3 -B scripts/extra_repos.py repos
    [ "$status" -eq 0 ]
}

@test "unusable optional kmods metadata preserves the previous index" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{}}' > base.json
    echo '{"arch_packages":"test","linux_kernel":{"version":"1","release":"2","vermagic":"abc"}}' > official-profile
    echo '{"packages":{"kmod-test":"1"}}' > kmods.json
    publish_official
    [ "$status" -eq 0 ]
    echo '{"packages":null}' > kmods.json
    publish_official
    [ "$status" -eq 0 ]
    [[ "$output" == *"kmods index unavailable or invalid"* ]]
    jq -e '.packages["kmod-test"] == "1"' "$release/targets/ramips/mt7621/kmods/1-2-abc/index.json"
}

@test "direct source checks match Make with the same ASU URL and release templates" {
    export CUSTOM_FEED_BASE=https://packages.example.org/openwrt CUSTOM_FEED_PREFIX=lab
    export ASU_UPSTREAM_CUSTOM=https://meta.example.org
    publish_src_profile
    ib="imagebuilder/$OWRT_RELEASE"
    run python3 -B scripts/asu-merge-feed-indexes.py --check-sources \
        --self-url "$ASU_UPSTREAM_CUSTOM" "$release" \
        "https://downloads.openwrt.org/releases/$OWRT_RELEASE" \
        "$ib"/repositories-extra.conf "$ib"/profiles/*/repositories-extra.conf \
        "$ib"/devices/*/repositories-extra.conf
    [ "$status" -eq 0 ]
}

@test "ASU rejects empty or malformed official feeds before binding a release" {
    mock_index_merges
    for data in '' $'  # no feeds\n\t' '<html> Sign in </html>' \
        'src-git base' 'src-git ../bad https://example.org/bad.git' \
        'src-git feeds.conf https://example.org/base.git' \
        'src-git feeds.conf.tmp https://example.org/base.git' \
        "src-git $(printf '%0256d' 0) https://example.org/base.git" \
        'src-git packages not-a-url'; do
        printf '%s' "$data" > official-feeds
        publish_official
        [ "$status" -ne 0 ]
        [[ "$output" == *'Invalid official feeds.conf'* ]]
        [ ! -e "$release" ]
        [ -z "$(find asu/metadata -name '.publish.*' -print -quit)" ]
    done
}

@test "ASU validates the entire official feed list before updating an existing tree" {
    mock_index_merges
    for feed in base mirror packages; do
        echo '{"packages":{}}' > "$feed.json"
    done
    printf '%s\n' ' # source feeds' '' 'src-git-full base https://example.org/base.git^abc' \
        'src/gz mirror https://example.org' > official-feeds
    printf '%s' 'src-git packages https://example.org/packages.git^def' >> official-feeds
    publish_official
    [ "$status" -eq 0 ]
    [ -s "$release/.asu-feed-sources" ]
    [ "$(awk '{print $2}' "$release/packages/test/feeds.conf")" = $'base\nmirror\npackages' ]

    echo '{"arch_packages":"test","previous":true}' > "$release/targets/ramips/mt7621/profiles.json"
    cp -R asu/metadata original
    printf '%s\n' 'src-git video https://example.org/video.git' '<html> Sign in </html>' > official-feeds
    publish_official
    [ "$status" -ne 0 ]
    [[ "$output" == *'Invalid official feeds.conf'* ]]
    diff -r original asu/metadata
}

# The Make recipe uses curl, then the index merger uses urllib. Stub both
# so these tests exercise the normal merge, including version selection.
mock_index_merges() {
    mock_official_downloads
    export PYTHONPATH="$PWD"
    cat > sitecustomize.py <<'PY'
import http.client
import io
import time
import urllib.error
import urllib.request
from pathlib import Path

def fetch(url, timeout):
    with open("requests", "a") as log:
        print(url, file=log)
    if "/targets/" in url and Path("core.json").exists():
        if not Path("core.json").stat().st_size:
            raise urllib.error.HTTPError(url, 404, "absent", {}, None)
        return io.BytesIO(Path("core.json").read_bytes())
    if "Modem-extras-apk" in url and Path("mirror.json").exists():
        return io.BytesIO(Path("mirror.json").read_bytes())
    if "/modemfeed/" in url and Path("common.json").exists():
        index = Path("common.json" if "aarch64_cortex-a53" in url else "native.json")
        if url.endswith("/Packages"):
            index = index.with_suffix(".Packages")
        elif index.name == "native.json" and Path("incomplete").exists():
            time.sleep = lambda seconds: None
            raise http.client.IncompleteRead(b'{"packages":', 50)
        if not index.is_file():
            raise urllib.error.HTTPError(url, 404, "absent", {}, None)
        return io.BytesIO(index.read_bytes())
    if "/packages/test/" in url:
        index = Path(url.split("/")[-2] + ".json")
        if index.is_file():
            return io.BytesIO(index.read_bytes())
    return io.BytesIO(b'{"packages":{}}')

urllib.request.urlopen = fetch
PY
}

@test "the official core uses the staged index without another download" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{}}' > base.json
    echo '{"packages":{"kernel":"3"}}' > official-index
    # A second request would fail after the publisher had changed the tree.
    echo '{"packages":null}' > core.json
    publish_official
    [ "$status" -eq 0 ]
    cmp official-index "$release/targets/ramips/mt7621/packages/index.json"
    [ -s asu/metadata/.versions.json ]
    run grep -F '/targets/ramips/mt7621/packages/index.json' requests
    [ "$status" -eq 1 ]
}

@test "refreshing another target drops removed official core packages and keeps local builds" {
    mock_index_merges
    export CUSTOM_FEEDS=0
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{}}' > base.json
    echo '{"packages":{"kernel":"3","removed":"9"}}' > official-index
    core="$release/targets/ramips/mt7621/packages"
    publish_official
    [ "$status" -eq 0 ]
    echo '{"packages":{"kernel":"4"}}' > core.json
    publish_official SRC_TARGET=x86 SRC_SUBTARGET=64
    [ "$status" -eq 0 ]
    jq -e '.packages == {"kernel":"4"}' "$core/index.json"

    mkdir -p "${src_profile%/*}/packages"
    echo '{"packages":{"local":"2"}}' > "${src_profile%/*}/packages/index.json"
    publish_src_profile
    jq -e '.packages == {"kernel":"4","local":"2"}' "$core/index.json"
    publish_official
    [ "$status" -eq 0 ]
    cmp official-index "$core/index.json"
    [ ! -e "$core/.asu-source.json" ]
}

@test "the first managed publication already uses the ASU address for extra feeds" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{}}' > base.json
    echo '{"packages":{"demo":"1"}}' > mirror.json
    export ASU_UPSTREAM_CUSTOM=https://meta.example.org
    echo 'src/gz lab https://mirror.example.org/Modem-extras-apk' > repos
    for _ in 1 2; do
        publish_official ASU_REPO_FILES=repos
        [ "$status" -eq 0 ]
        feeds="$release/packages/test/feeds.conf"
        grep -Fxq "src/gz lab $ASU_UPSTREAM_CUSTOM/releases/$OWRT_RELEASE/packages/test/lab" "$feeds"
        run grep -F 'mirror.example.org' "$feeds"
        [ "$status" -eq 1 ]
    done
}

@test "a partial outage keeps only the failed URL's previous packages in a shared feed" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{}}' > base.json
    echo '{"arch_packages":"mipsel_24kc"}' > official-profile
    echo '{"architecture":"all","packages":{"common":"7","shared":"1"}}' > common.json
    echo '{"architecture":"mipsel_24kc","packages":{"own":"2","shared":"5"}}' > native.json
    index="$release/packages/mipsel_24kc/modemfeed/index.json"
    publish_official
    [ "$status" -eq 0 ]
    jq -e '.packages == {"common":"7","own":"2","shared":"5"}' "$index"

    mv native.json unavailable
    echo '{"architecture":"all","packages":{"updated":"8","shared":"2"}}' > common.json
    publish_official
    [ "$status" -eq 0 ]
    jq -e '.packages == {"updated":"8","own":"2","shared":"5"}' "$index"

    # A truncated HTTP response retries the failing URL only.
    touch incomplete
    echo '{"architecture":"all","packages":{"common":"9"}}' > common.json
    publish_official
    [ "$status" -eq 0 ]
    [[ "$output" == *"IncompleteRead"* ]]
    jq -e '.packages == {"common":"9","own":"2","shared":"5"}' "$index"

    # A non-UTF-8 opkg fallback is also unusable, not an empty mirror.
    mv incomplete recovered
    printf '\xff\xfe' > native.Packages
    echo '{"architecture":"all","packages":{"updated":"8","shared":"2"}}' > common.json
    publish_official
    [ "$status" -eq 0 ]
    [[ "$output" == *"Invalid UTF-8"* ]]
    jq -e '.packages == {"updated":"8","own":"2","shared":"5"}' "$index"

    echo '{"architecture":"mipsel_24kc","packages":{}}' > native.json
    publish_official
    [ "$status" -eq 0 ]
    jq -e '.packages == {"updated":"8","shared":"2"}' "$index"
}

@test "retired official feeds keep their files and cannot supersede active packages" {
    mock_index_merges
    arch="$release/packages/test"
    echo 'src-git old https://example.org/old.git' > official-feeds
    echo '{"packages":{"demo":"9"}}' > old.json
    publish_official ASU_MERGE_INDEXES=1
    [ "$status" -eq 0 ]
    cp "$arch/old/index.json" old-index
    echo keep > "$arch/old/archive"
    mkdir "$arch/local"
    echo '{"packages":{"my-local":"2"}}' > "$arch/local/index.json"

    echo 'src-git current https://example.org/current.git' > official-feeds
    echo '{"packages":{"demo":"1"}}' > current.json
    : > requests
    for _ in 1 2; do
        publish_official ASU_MERGE_INDEXES=1
        [ "$status" -eq 0 ]
        [ "$(awk '{print $2}' "$arch/feeds.conf")" = $'current\nlocal' ]
        jq -e '.packages.demo == "1"' "$arch/current/index.json"
        cmp old-index "$arch/old/index.json"
        [ "$(cat "$arch/old/archive")" = keep ]
    done
    run grep -F '/packages/test/old/' requests
    [ "$status" -eq 1 ]

    echo 'src-git old https://example.org/old.git' >> official-feeds
    cp -R asu/metadata before-return
    mv old.json hidden.json
    publish_official ASU_MERGE_INDEXES=1
    [ "$status" -ne 0 ]
    diff -r before-return asu/metadata
    echo '{"packages":null}' > old.json
    publish_official ASU_MERGE_INDEXES=1
    [ "$status" -ne 0 ]
    diff -r before-return asu/metadata
    echo '{"packages":{"back":"3"}}' > old.json
    publish_official ASU_MERGE_INDEXES=1
    [ "$status" -eq 0 ]
    grep -q '^src/gz old ' "$arch/feeds.conf"
    jq -e '.packages == {"back":"3"}' "$arch/old/index.json"
}

@test "a source build can supply the same feed after its official copy disappears" {
    mock_index_merges
    echo '{"packages":{"own":"9"}}' > local.json
    echo '{"packages":{}}' > base.json
    echo 'src-git local https://example.org/local.git' > official-feeds
    publish_official
    [ "$status" -eq 0 ]
    echo 'src-git base https://example.org/base.git' > official-feeds
    publish_official
    [ "$status" -eq 0 ]
    local_dir="openwrt-$OWRT_RELEASE/bin/packages/test/local"
    mkdir -p "$local_dir"
    mkdir -p "${src_profile%/*}/packages"
    cp official-index "${src_profile%/*}/packages/index.json"
    export CUSTOM_FEEDS=0
    publish_src_profile
    [ "$(awk '{print $2}' "$release/packages/test/feeds.conf")" = base ]
    cp -R asu/metadata previous
    echo '{"packages":null}' > "$local_dir/index.json"
    run make asu.meta.publish ASU_COMPOSE=true
    [ "$status" -ne 0 ]
    diff -r previous asu/metadata
    echo '{"packages":{"own":"2"}}' > "$local_dir/index.json"
    # A previous mirror can have the same size and timestamp as a local build.
    echo '{"packages":{"own":"9"}}' > "$release/packages/test/local/index.json"
    touch -r "$local_dir/index.json" "$release/packages/test/local/index.json"
    publish_src_profile
    publish_official
    [ "$status" -eq 0 ]
    grep -q '^src/gz local ' "$release/packages/test/feeds.conf"
    cmp "$local_dir/index.json" "$release/packages/test/local/.asu-source.json"
    jq -e '.packages == {"own":"2"}' "$release/packages/test/local/index.json"
}

@test "an invalid official feed index fails the merge without replacing the last good one" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    publish_official ASU_MERGE_INDEXES=1
    [ "$status" -ne 0 ]
    [ ! -e "$release" ]
    echo '{"packages":{"demo":"1"}}' > base.json
    publish_official ASU_MERGE_INDEXES=1
    [ "$status" -eq 0 ]
    cp -R asu/metadata before
    run grep -F '/packages/test/base/' requests
    [ "$status" -eq 1 ]
    echo '{"packages":null}' > base.json
    publish_official ASU_MERGE_INDEXES=1
    [ "$status" -ne 0 ]
    [[ "$output" == *"Invalid package index"* ]]
    diff -r before asu/metadata
    jq -e '.packages.demo == "1"' "$release/packages/test/base/index.json"
}

@test "removing an official feed restores shadowed source packages without rebuilding" {
    mock_index_merges
    export CUSTOM_FEEDS=0
    arch="$release/packages/test"
    local_dir="openwrt-$OWRT_RELEASE/bin/packages/test/local"
    mkdir -p "$local_dir"
    echo '{"packages":{"shared":"2","own":"1"}}' > "$local_dir/index.json"
    publish_src_profile

    printf 'src-git %s https://example.org/feed.git\n' high local > official-feeds
    echo '{"packages":{"shared":"9"}}' > high.json
    echo '{"packages":{"own":"8","only":"2"}}' > local.json
    publish_official ASU_MERGE_INDEXES=1 SRC_TARGET=x86 SRC_SUBTARGET=64
    [ "$status" -eq 0 ]
    jq -e '.packages == {"own":"8","only":"2"}' "$arch/local/index.json"

    # Keep both HTTP responses available. Only the official list has changed.
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{"base":"2"}}' > base.json
    publish_official ASU_MERGE_INDEXES=1 SRC_TARGET=x86 SRC_SUBTARGET=64
    [ "$status" -eq 0 ]
    jq -e '.packages == {"shared":"2","own":"1"}' "$arch/local/index.json"
}

@test "a failed official lookup does not replace the last merged source index" {
    mock_index_merges
    export CUSTOM_FEEDS=0
    local_dir="openwrt-$OWRT_RELEASE/bin/packages/test/local"
    mkdir -p "$local_dir"
    echo '{"packages":{"own":"2"}}' > "$local_dir/index.json"
    mkdir -p "${src_profile%/*}"
    echo '{"arch_packages":"test"}' > "$src_profile"
    index="$release/packages/test/local/index.json"
    echo '{"packages":null}' > local.json
    run make asu.meta.publish ASU_COMPOSE=true
    [ "$status" -ne 0 ]
    grep -q '^src/gz local ' "$release/packages/test/feeds.conf"
    cmp "$local_dir/index.json" "$index"
    echo '{"packages":{"demo":"9"}}' > local.json
    publish_src_profile
    jq -e '.packages == {"own":"2","demo":"9"}' "$index"
    cp "$index" previous
    echo '{"packages":null}' > local.json
    echo '{"packages":{"own":"3"}}' > "$local_dir/index.json"
    run make asu.meta.publish ASU_COMPOSE=true
    [ "$status" -ne 0 ]
    cmp "$index" previous
    echo '{"packages":{"demo":"10"}}' > local.json
    publish_src_profile
    jq -e '.packages == {"own":"3","demo":"10"}' "$index"
}

@test "a malformed core response preserves the merged target index, a missing one uses the source" {
    mock_index_merges
    export CUSTOM_FEEDS=0
    source="openwrt-$OWRT_RELEASE/bin/targets/ramips/mt7621/packages"
    mkdir -p "$source"
    echo '{"packages":{"lib":"1","custom":"5"}}' > "$source/index.json"
    echo '{"arch_packages":"test"}' > "$src_profile"
    echo '{"packages":null}' > core.json
    index="$release/targets/ramips/mt7621/packages/index.json"
    run make asu.meta.publish ASU_COMPOSE=true
    [ "$status" -ne 0 ]
    cmp "$source/index.json" "$index"
    echo '{"packages":{"lib":"2","libatomic":"9"}}' > core.json
    publish_src_profile
    jq -e '.packages == {"lib":"2","custom":"5","libatomic":"9"}' "$index"
    cp "$index" previous
    echo '{"packages":{"lib":"3"}}' > "$source/index.json"
    echo '{"packages":null}' > core.json
    run make asu.meta.publish ASU_COMPOSE=true
    [ "$status" -ne 0 ]
    cmp previous "$index"
    : > core.json
    publish_src_profile
    cmp "$source/index.json" "$index"
}

@test "a missing source core must not erase a published index or advertise an empty feed" {
    mock_index_merges
    export CUSTOM_FEEDS=0
    core="${src_profile%/*}/packages"
    mkdir -p "$core" "openwrt-$OWRT_RELEASE/bin/packages/test/empty"
    echo '{"packages":{"keep":"7"}}' > "$core/index.json"
    publish_src_profile
    run grep -q '^src/gz empty ' "$release/packages/test/feeds.conf"
    [ "$status" -eq 1 ]
    cp -R asu/metadata before
    mv "$core/index.json" hidden
    run make asu.meta.publish ASU_COMPOSE=true
    [ "$status" -ne 0 ]
    [[ "$output" == *"Missing source core index"* ]]
    diff -r before asu/metadata
}

@test "an invalid merge mode cannot bind a release and direct merges cannot change local-only trees" {
    mock_index_merges
    mkdir -p "${src_profile%/*}"
    echo '{"arch_packages":"test"}' > "$src_profile"
    run make asu.meta.publish ASU_COMPOSE=true ASU_MERGE_INDEXES=oops
    [ "$status" -ne 0 ]
    [[ "$output" == *"ASU_MERGE_INDEXES must be 0 or 1"* ]]
    [ ! -e "$release" ]
    export ASU_MERGE_INDEXES=0
    publish_src_profile
    cp -R asu/metadata before
    run python3 -B scripts/asu-merge-feed-indexes.py "$release" "https://downloads.openwrt.org/releases/$OWRT_RELEASE"
    [ "$status" -ne 0 ]
    [[ "$output" == *"sources changed or unknown"* ]]
    diff -r before asu/metadata
    [ ! -e requests ]
}

@test "package files with identical size and timestamp follow the new local build" {
    export CUSTOM_FEEDS=0 ASU_MERGE_INDEXES=0
    source="openwrt-$OWRT_RELEASE/bin/packages/test/local"
    mkdir -p "$source"
    echo '{"packages":{"own":"2"}}' > "$source/index.json"
    echo old > "$source/packages.adb"
    publish_src_profile
    dest="$release/packages/test/local"
    echo '{"packages":{"own":"3"}}' > "$source/index.json"
    echo new > "$source/packages.adb"
    touch -r "$dest/index.json" "$source/index.json"
    touch -r "$dest/packages.adb" "$source/packages.adb"
    publish_src_profile
    cmp "$dest/index.json" "$source/index.json"
    cmp "$dest/packages.adb" "$source/packages.adb"
}

@test "a matching empty mirror clears stale versions while a different arch cannot" {
    mock_index_merges
    echo 'src-git base https://example.org/base.git' > official-feeds
    echo '{"packages":{"demo":"1"}}' > base.json
    for data in '{"architecture":"test","packages":{"demo":"9"}}' \
        '{"architecture":"other","packages":{}}'; do
        echo "$data" > mirror.json
        publish_official ASU_MERGE_INDEXES=1
        [ "$status" -eq 0 ]
        jq -e '.packages.demo == "9"' "$release/packages/test/modemextras/index.json"
    done
    echo '{"architecture":"test","packages":{}}' > mirror.json
    publish_official ASU_MERGE_INDEXES=1
    [ "$status" -eq 0 ]
    jq -e '.packages == {}' "$release/packages/test/modemextras/index.json"
    jq -e '.packages.demo == "1"' "$release/packages/test/base/index.json"
}

@test "a failed first marker write allows a retry with a different source" {
    cat > sitecustomize.py <<'PY'
import resource

resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))
PY
    run env PYTHONPATH="$PWD" python3 -B scripts/asu-merge-feed-indexes.py \
        --prepare-sources metadata https://first.example.org
    [ "$status" -ne 0 ]
    [[ "$output" == *"Cannot prepare ASU source marker"* && "$output" != *"Traceback"* ]]
    [ -z "$(find metadata -mindepth 1 -print -quit)" ]
    python3 -B scripts/asu-merge-feed-indexes.py --prepare-sources metadata https://second.example.org
    [ "$(wc -c < metadata/.asu-feed-sources)" -eq 65 ]
}

@test "a filesystem without hard links cannot leave a partial ASU publication" {
    cat > sitecustomize.py <<'PY'
import errno
import os

def no_links(src, dst):
    raise OSError(errno.EOPNOTSUPP, "Operation not supported")

os.link = no_links
PY
    mkdir -p "${src_profile%/*}"
    echo '{"arch_packages":"test"}' > "$src_profile"
    run env PYTHONPATH="$PWD" make asu.meta.publish ASU_COMPOSE=true ASU_MERGE_INDEXES=0
    [ "$status" -ne 0 ]
    [[ "$output" == *"must support hard links"* && "$output" != *"Traceback"* ]]
    [ -z "$(find "$release" -mindepth 1 -print -quit)" ]
}

@test "a competing first publisher keeps its marker and the second stops cleanly" {
    # Simulate another publisher winning after staging, before linking.
    cat > sitecustomize.py <<'PY'
import os
from pathlib import Path

original = os.link

def competing_link(src, dst):
    assert Path(src).stat().st_size == 65
    Path(dst).write_text("first publisher\n")
    return original(src, dst)

os.link = competing_link
PY
    run env PYTHONPATH="$PWD" python3 -B scripts/asu-merge-feed-indexes.py \
        --prepare-sources metadata https://example.org
    [ "$status" -ne 0 ]
    [[ "$output" == *"ASU source marker already exists"* && "$output" != *"Traceback"* ]]
    [ "$(cat metadata/.asu-feed-sources)" = "first publisher" ]
}

@test "ASU refuses a changed prefix, URL or disabled feed before fetching or publishing" {
    export CUSTOM_FEED_BASE=https://packages.example.org/openwrt CUSTOM_FEED_PREFIX=first
    printf '#!/bin/sh\necho fetch >> requests\nexit 9\n' > fetch
    chmod +x fetch
    publish_src_profile
    run make asu.meta.publish.official CURL=./fetch
    [ "$status" -ne 0 ]
    [ "$(cat requests)" = fetch ]
    run grep -Fq "$CUSTOM_FEED_BASE" "$release/.asu-feed-sources"
    [ "$status" -eq 1 ]

    arch="$release/packages/test"
    mkdir -p "$arch/first_test" "$arch/custom"
    echo 'src/gz first_test https://packages.example.org/openwrt/test' > "$arch/feeds.conf"
    echo '{"packages":{"demo":"7"}}' > "$arch/first_test/index.json"
    echo untouched > "$arch/custom/local"
    run make asu.meta.publish.official CURL=./fetch
    [ "$status" -ne 0 ]
    [ "$(wc -l < requests)" -eq 2 ]
    cp -R "$release" original
    for target in asu.meta.publish asu.meta.publish.official; do
        for change in CUSTOM_FEED_PREFIX=second CUSTOM_FEEDS=0 \
            CUSTOM_FEED_BASE=https://other.example.org ASU_MERGE_INDEXES=0; do
            run make "$target" CURL=./fetch "$change"
            [ "$status" -ne 0 ]
            if [ "$target" = asu.meta.publish.official ] && [ "$change" = ASU_MERGE_INDEXES=0 ]; then
                [[ "$output" == *"requires ASU_MERGE_INDEXES=1"* ]]
            else
                [[ "$output" == *"ASU feed sources changed or unknown"* ]]
            fi
        done
    done
    [ "$(wc -l < requests)" -eq 2 ]
    diff -r original "$release"
    [ ! -e calls ]
}

@test "direct ASU merges retain the old mirror without letting stale packages win" {
    mkdir -p metadata/packages/test
    echo 'src/gz @CUSTOM_FEED_PREFIX@_test @CUSTOM_FEED_BASE@/test' > repos
    export CUSTOM_FEED_BASE=https://packages.example.org CUSTOM_FEED_PREFIX=first
    python3 -B - <<'PY'
import io
import os
import runpy
import sys
import urllib.request
from pathlib import Path

def fetch(url, timeout):
    if url.startswith("https://packages.example.org/"):
        return io.BytesIO(b'{"packages":{"demo":"7"}}')
    return io.BytesIO(b'{"packages":{}}')

urllib.request.urlopen = fetch
sys.path.insert(0, "scripts")
sys.argv = ["scripts/asu-merge-feed-indexes.py", "metadata", "https://official.example.org", "repos"]

def merge():
    try:
        runpy.run_path(sys.argv[0], run_name="__main__")
    except SystemExit as exc:
        return exc.code

assert merge() == 0
assert merge() == 0
root = Path("metadata/packages/test")
feeds = (root / "feeds.conf").read_bytes()
index = (root / "first_test/index.json").read_bytes()
assert b'"demo": "7"' in index

def unexpected_fetch(url, timeout):
    raise AssertionError("an incompatible tree must be rejected before fetching")

urllib.request.urlopen = unexpected_fetch
os.environ["CUSTOM_FEED_PREFIX"] = "second"
assert "sources changed" in str(merge())
os.environ["CUSTOM_FEEDS"] = "0"
assert "sources changed" in str(merge())
Path("metadata/.asu-feed-sources").unlink()  # simulate an older published tree
assert "sources changed" in str(merge())
assert not (root / "second_test").exists()
assert (root / "feeds.conf").read_bytes() == feeds
assert (root / "first_test/index.json").read_bytes() == index
PY
}

@test "a repeated direct merge restores original core and local packages after withdrawals" {
    mock_index_merges
    core=metadata/targets/ramips/mt7621/packages
    local_dir=metadata/packages/test/local
    mkdir -p "$core" "$local_dir"
    echo '{"packages":{"a":"1","b":"2"}}' > original
    cp original "$local_dir/index.json"
    cp original "$core/index.json"
    echo 'src/gz local https://example.org/Modem-extras-apk' > repos
    echo '{"packages":{"a":"8"}}' > mirror.json
    echo '{"packages":{"b":"9"}}' > local.json
    cp local.json core.json
    merger=(python3 -B scripts/asu-merge-feed-indexes.py metadata https://example.org repos)
    "${merger[@]}"
    jq -e '.packages == {"a":"8","b":"9"}' "$local_dir/index.json"
    jq -e '.packages == {"a":"1","b":"9"}' "$core/index.json"
    for f in mirror.json core.json local.json; do echo '{"packages":{}}' > "$f"; done
    "${merger[@]}"
    for index in "$core" "$local_dir"; do
        jq -e '.packages == {"a":"1","b":"2"}' "$index/index.json"
        cmp original "$index/.asu-source.json"
    done
}

@test "opkg fallback selects the highest matching version regardless of entry order" {
    mock_index_merges
    mkdir -p metadata/packages/test
    echo 'src/gz mirror https://example.org/modemfeed/native' > repos
    echo '{"packages":{}}' > common.json
    printf 'Package: demo\nVersion: %s\nArchitecture: all\n\n' 2 1 > native.Packages
    printf 'Package: demo\nVersion: 3\nArchitecture: other\n' >> native.Packages
    python3 -B scripts/asu-merge-feed-indexes.py metadata https://example.org repos
    jq -e '.packages == {"demo":"2"}' metadata/packages/test/mirror/index.json
    # Neither a different architecture nor an empty opkg response proves removal.
    for body in 'Package: demo\nVersion: 3\nArchitecture: other\n' ''; do
        printf '%b' "$body" > native.Packages
        python3 -B scripts/asu-merge-feed-indexes.py metadata https://example.org repos
        jq -e '.packages == {"demo":"2"}' metadata/packages/test/mirror/index.json
    done
}

@test "a cached download error for a mirror is still fatal for an official feed" {
    mock_index_merges
    dir=metadata/packages/test/modemfeed
    mkdir -p "$dir"
    echo '{"packages":{"demo":"1"}}' > "$dir/.asu-source.json"
    echo '{"packages":{"demo":"1","upstream":"7"}}' > "$dir/index.json"
    cp "$dir/index.json" before
    echo 'src/gz extra https://example.org/packages/test/modemfeed' > repos
    echo '{"packages":{}}' > common.json
    touch incomplete
    run python3 -B scripts/asu-merge-feed-indexes.py metadata https://example.org repos
    [ "$status" -ne 0 ]
    [[ "$output" == *"official index(es) unreachable"* ]]
    cmp before "$dir/index.json"
}
