# Openwrt src and image builder

# Requirements

- make >= 4.4.x
- git, curl, jq, rsync, quilt
- tar, zstd, zip (artifact archiving)
- python3 >= 3.12 (imagebuilder repository templates and ASU index merging)
- docker with compose plugin and BuildKit (imagebuilder, sdk, asu targets)
- lint/test only: shellcheck, bats, uv (`uvx` runs ruff and pre-commit), go (gitleaks hook); `gh` for the ci.* targets

# Lint and test

```
make lint                # shellcheck, ruff, hadolint (docker), compose config, pre-commit hooks
make lint.ruff.fix       # apply ruff fixes/formatting to scripts/*.py
make test                # offline Bats tests for opkg/apk, ASU, host settings, CI matrix and artifact pruning
```

Config: `.editorconfig`, `ruff.toml`, `.hadolint.yaml`, `.pre-commit-config.yaml`
(generic hooks + gitleaks; quilt patches and router `files/` are excluded
from the whitespace fixers). Renovate (`renovate.json`) keeps the tooling
pins current: workflow actions, pre-commit hook revs, `PRE_COMMIT_VERSION` /
`HADOLINT_IMAGE` in the Makefile, the ubuntu base of srcbuilder and the asu
stack images in `asu/.env`; OpenWrt releases are bumped by hand. GitHub Actions (`.github/workflows/ci.yml`), on
push to master and pull requests: the same linters, `make test`, a Makefile
smoke test (`make info` per version, `make -n` of the image/asu/pkg pipelines), a quilt
check of `srcbuilder/<ver>/patches` against a shallow clone of the pinned tag
(`make src.patch`), and real image builds with the official imagebuilder
(rpi-4 24.10.8 for opkg, cudy_ap3000-v1 25.12.6 for apk; profiles with private
repositories stay local).

# CI full cycle (manual)

`.github/workflows/build.yml` (`workflow_dispatch` only) runs the src build of
every `srcbuilder/<ver>/targets/<t>/<s>` of the selected versions, one
GitHub-hosted job per target in parallel (4 vCPU, 6 h limit: a cold build is
expected to take a few hours, the first run measures it), then
`img.src.profile.<name>` for the profiles of that target in the same job.
CI builds profiles with `CUSTOM_FEEDS=0`. Build devices from
`imagebuilder/<ver>/devices/` locally with access to private package
servers. The matrix comes from
`scripts/ci-matrix.sh <versions> <targets>`. Custom branches share their base
configuration directories. For example, `master-almond3s` uses targets and
profiles from `master` but keeps its own name in the CI matrix and artifacts.
Select only one branch per configuration directory in a run. For example,
`master` and `master-almond3s` use the same local archive names. Finish using
one branch's ImageBuilder and SDK before downloading the other's artifacts.

```
make ci.run                                   # defaults: versions "24.10.8 25.12.6", all targets, images on
make ci.run ARGS="-f versions=25.12.6 -f targets=ramips/mt7621 -f images=false"
make ci.runs                                  # run ids
make ci.download RUN=<id>                     # artifacts -> artifacts/src/<ver>/, artifacts/img/<ver>/, failed builds' logs -> artifacts/logs/ci-<id>-*/
make artifacts.prune                          # drop the archives older than the newest of each name, logs and download leftovers (asks first)
make img.src.device.demo-lec-7233 OWRT_RELEASE=24.10.8      # local build from CI products
```

For ASU, prepare the matching source artifacts and ImageBuilder first,
configure `ASU_UPSTREAM_CUSTOM` and review the feed settings for the whole
release. Both [ASU cycles](asu/README.md) publish metadata, bring up ASU,
build an image and push it to the registry. Choose **one** of these x86/64
examples. They publish the same tag. The device target also applies the
device's settings on top of the profile.

```sh
make asu.cycle.device.demo-lec-7233 OWRT_RELEASE=24.10.8
# Profile only, as an alternative
# make asu.cycle.profile.generic OWRT_RELEASE=24.10.8
```

For the GL-MT6000 profile, use
`make asu.cycle.profile.glinet_gl-mt6000 OWRT_RELEASE=24.10.8`.

Artifacts per target: `src__<ver>__<t>-<s>` (imagebuilder, SDK, the full
`openwrt-<ver>-<t>-<s>-<date>.tar.zst` that `asu.meta.publish` reads, profile
zips; ~1 GB) and `img__<ver>__<t>-<s>` (image archives). Retention is an
input (default 7 days). Needs `gh` logged in. No caches in CI: the runs are
manual and rare, a GitHub cache expires after 7 days unused.

# Usage

Version is selected via `OWRT_RELEASE` (default `24.10.8`), one file per version
in `versions/`. Source target/subtarget via `SRC_TARGET`/`SRC_SUBTARGET`
(default `ramips/mt7621`):

```
make info OWRT_RELEASE=master
make info SRC_TARGET=mediatek SRC_SUBTARGET=filogic
make src.clone OWRT_RELEASE=master-almond3s
make src.all SRC_TARGET=mediatek SRC_SUBTARGET=filogic
make img.profile.rpi-4
make pkg.<package>              # build a package with the official openwrt/sdk image
make pkg.htop SRC_TARGET=mediatek SRC_SUBTARGET=filogic
make pkg.build PKGS="a b c"     # several packages in ONE container run (feeds cloned once)
make pkg.sdk.<package>          # build a package with the SDK from src build, results in artifacts/pkg/
make pkg.sdk.build PKGS="a b c" # several packages with the src-build SDK in one run
make deploy                     # rsync this repo to DEPLOY_DEST (~/.config/openwrt-buildroot/config.mk or local.mk); deploy.diff = dry run
make fetch                      # mirror artifacts/ back from DEPLOY_DEST; fetch.diff = dry run (--delete!)
```

Persistent selection: `export OWRT_RELEASE=... SRC_TARGET=... SRC_SUBTARGET=...`
(e.g. in `.envrc`).

## Host configuration

Make looks for `config.mk` and `asu.toml` under `$XDG_CONFIG_HOME/openwrt-buildroot`.
When `XDG_CONFIG_HOME` is unset or empty, Make uses
`~/.config/openwrt-buildroot`. Override the directory with
`XDG_BUILDROOT` in the environment or on the Make command line. Use a
nonempty path without whitespace. Both files are optional.

For a new setup, start from the examples and edit the copies. Add
`asu.toml` only if you run ASU. Review the release selection and
`repository_allow_list` on each upgrade.

```sh
config="${XDG_BUILDROOT:-${XDG_CONFIG_HOME:-$HOME/.config}/openwrt-buildroot}"
mkdir -p -m 700 "$config"
cp -i local.mk.example "$config/config.mk"
cp -i asu/asu.toml.example "$config/asu.toml"
```

If you already keep both files in a private synced directory, link them
instead of copying the examples. For example, with the same `config`
variable and an empty configuration directory, run

```sh
private="$HOME/sync/openwrt/buildroot"
ln -s "$private/config.mk" "$private/asu.toml" "$config/"
test -r "$config/config.mk" && test -r "$config/asu.toml"
```

Check the links and timestamps of existing checkout copies **before**
running Make. When an XDG `config.mk` exists, Make copies it to `local.mk`
unless the checkout copy is newer. This happens while reading the Makefile,
even for `make help` and `make -n`. Make reads an identical copy only once.
When a newer, different checkout copy exists, Make reads `config.mk` first
and `local.mk` second. A failed refresh stops Make before deployment.
Command-line variables take precedence over both.
Run `make info` to check the selected release, target and subtarget.

ASU startup, `make deploy.diff` and `make deploy` refresh `asu/asu.toml`
when its source is newer. The rsync preview in `make deploy.diff` can
therefore update local files without changing the build host. `make deploy`
sends the checkout copies to the build host. For each of `local.mk` and
`asu/asu.toml`, an existing checkout copy updates the host. A missing
checkout copy leaves the corresponding host file in place, even with
`rsync --delete`. Machines without XDG files can still use their own copies.

Before changing settings, save the checkout copies privately and note which
files were missing. Run `make -n deploy.diff` with the usual overrides in
the prepared checkout. Read the actual destination in the final rsync
command. The earlier guard prints an example in dry runs. A destination of
`/` means you must set `DEPLOY_DEST` before deploying.

## Cleanup

`make docker.clean.all` lists everything docker-side this repo created
(both compose projects with their volumes and images, incl. the asu
registry/redis/podman data, the `owrt-pkg-*` sdk state volumes, the
imagebuilder/sdk/srcbuilder images, then dangling images, anonymous volumes
and the default builder cache) and asks before removing it; `YES=1` skips the
prompt. Source trees and `artifacts/` stay: `src.clean.owrt`,
`src.clean.artifacts`, `img.clean.artifacts`, `pkg.clean.artifacts`.

`make artifacts.prune` lists and, after the same prompt, removes the dated
src/img archives (`...-<YYYY-MM-DD>.tar.zst`) older than the `KEEP=1` newest
of their name (profile, device and official-cycle images are separate
names), `artifacts/logs/` (build logs of failed CI jobs from `ci.download`)
and `artifacts/ci/` (leftovers of an interrupted download). Imagebuilder,
sdk and profile zips carry no date and are rewritten by every build, so they
stay. The list comes from `scripts/artifacts-prune.sh <artifacts dir> [keep]`.

## Targets and example devices

The table lists profiles and a sample device. List the actual device names
in your checkout before substituting one in a build command.

```sh
version=25.12.6
for device in imagebuilder/"$version"/devices/*/config.mk; do
    [ -f "$device" ] && basename "$(dirname "$device")"
done
```

| `SRC_TARGET/SRC_SUBTARGET` | srcbuilder configs | imagebuilder profiles / devices |
|----------------------------|--------------------|---------------------------------|
| `ramips/mt7621` (default)  | 24.10.8, 25.12.6, master | asus_rt-n56u-b1; securifi_almond-3s (24.10.8/25.12.6 via patch, master) |
| `mediatek/filogic`         | 24.10, 24.10.8, 25.12, 25.12.6, master | cudy_ap3000-v1, cudy_m3000-v1, cudy_m3000-v2-yt8821 (master), cudy_tr3000-256mb-v1, cudy_tr3000-v1-ubootmod, glinet_gl-mt6000, routerich_ax3000-v1 (25.12.6), xiaomi_mi-router-ax3000t-ubootmod |
| `bcm27xx/bcm2710`          | 24.10.8, 25.12.6   | rpi-3 |
| `bcm27xx/bcm2711`          | 24.10.8            | rpi-4 |
| `bcm47xx/mips74k`          | 24.10.8            | netgear_wnr3500l-v1-na (24.10.8), netgear_wnr3500l-v1na (25.12.6, renamed upstream) |
| `rockchip/armv8`           | 24.10.8            | friendlyarm_nanopi-r3s |
| `sunxi/cortexa53`          | 24.10.8            | xunlong_orangepi-zero3 |
| `x86/64`                   | 24.10.8, 25.12.6   | generic; device: demo-lec-7233 |

# Custom feeds / repositories

Profiles that use `@CUSTOM_FEED_BASE@` and `@CUSTOM_FEED_PREFIX@` require
two settings in `$XDG_BUILDROOT/config.mk` (see [Host configuration](#host-configuration))
or `local.mk`.
Set the URL up to (but excluding) `/releases/` and the feed name prefix
without the separating underscore. For example, a test mirror would use

```make
CUSTOM_FEED_BASE := https://packages.example.org/openwrt
CUSTOM_FEED_PREFIX := lab
```

The profiles expect three HTTP directories under `CUSTOM_FEED_BASE`.
Any package publisher can provide them.

- `releases/packages-<branch>/<arch>/packages` for shared userspace packages
- `releases/<release>/targets/<target>/<subtarget>/packages` for release-specific packages
- `releases/<release>/targets/<target>/<subtarget>/kmods/<kver>` for kernel
  modules matching the full kernel version and ABI hash

For ASU, publish `index.json` beside each APK `packages.adb`. For example,
`{"architecture":"aarch64_cortex-a53","packages":{"demo":"1.0-r1"}}`.
The merger can also read a plain opkg `Packages` index.

The public key in `imagebuilder/25.12.6/keys/repo-apk.pem` belongs to the
example private APK feed. Verify your publisher's key independently and
update the copy when rotating it. The SHA-256 digest of the shipped PEM
file is `131ac146b6d832f5658d3954beda4a2d8f567be96806a87f210f6a04502fae3d`.
The default `IMG_APK_ALLOW_UNTRUSTED=1` accepts unsigned repositories.

The same settings apply to regular builds, both Docker imagebuilder
variants and ASU index merging. ASU checks *all* profiles for the selected
release before publishing merged indexes. To intentionally omit the
private feed entries and the local ASU core feed, pass `CUSTOM_FEEDS=0`
to Make. Profiles with no private feeds need no extra settings for image
builds. Feed names including the release and kernel ABI suffix must fit
in 255 bytes. ASU skips its own `/releases/` and `/snapshots/` trees.
A separate mirror on the same host can use a path such as `/openwrt/`.

For direct use of the index merger on a release published by Make with
`ASU_MERGE_INDEXES=1`, export the same feed settings. Pass the ASU base URL
explicitly with `--self-url` and include **all** repository files for that
release. This Bash example checks the source marker without writing or
downloading anything. Replace the sample values with your build settings.

```bash
export CUSTOM_FEEDS=1 CUSTOM_FEED_PREFIX=lab
export CUSTOM_FEED_BASE=https://packages.example.org/openwrt
export ASU_UPSTREAM_CUSTOM=https://meta.example.org
version=25.12.6
ib="imagebuilder/$version"
python3 -B scripts/asu-merge-feed-indexes.py --check-sources \
    --self-url "$ASU_UPSTREAM_CUSTOM" "asu/metadata/releases/$version" \
    "https://downloads.openwrt.org/releases/$version" \
    "$ib"/repositories-extra.conf "$ib"/profiles/*/repositories-extra.conf \
    "$ib"/devices/*/repositories-extra.conf
```

For managed releases, use Make to publish. It writes `feeds.conf` with ASU
addresses from the first publication. To refresh existing indexes directly
while leaving the managed feed list intact, replace `--check-sources` with
`--no-feed-list`. An independent direct merge without either flag adds
the original repository addresses to its feed list. If the check reports a
mismatch, verify the arguments and exported settings before moving a release.

Keep credentials out of these variables. Built images, published feed
lists and download logs can include the resolved URLs.

Publish one target at a time per release. The source marker identifies
the inputs and does not lock the metadata tree during updates.
The filesystem holding ASU metadata must support hard links. The first
publisher writes and flushes the marker in a temporary directory on that
filesystem, then links the completed file into place. A failed write leaves
no empty marker. Free up space if needed and retry.

ASU checks the feed sources before fetching or publishing metadata.
For a new release, it writes `.asu-feed-sources` after validating the
local profile or staging the required official downloads. Both publication
paths require a single profile document with a valid architecture name.
An official cycle checks the requested profile in that same download.
Preparation stops if the target package index is invalid, the official
`feeds.conf` is empty or malformed, or any listed index is missing or invalid.
If preparation fails, you can retry with different sources on a new release.

When an official feed disappears from a valid upstream list, ASU stops
listing it in `feeds.conf` and comparing its packages during the merge.
Its files stay on disk. A returning feed gets the current official index.
This only applies to directories created by the official mirror. Source
builds, extra repositories and pre-existing directories keep their feeds.
Make saves the original source index as `.asu-source.json` for the target
and its feeds. The direct merger also saves original inputs before replacing
unmanaged indexes. A lower local version can reappear when a newer official
package disappears. For official targets, Make installs the validated core
index once and marks it with `.asu-official`. Later refreshes replace that
index with current upstream data so withdrawn packages stay out.

The merger keeps a separate `.asu-extra-<URL hash>.json` for each URL
contributing to a feed. Only metadata is retained this way. An explicit
empty JSON index for the matching architecture or `all` clears that mirror.
An empty opkg `Packages` response, entries only for another architecture
and failed downloads keep that URL's last successful index. To withdraw
all packages for one architecture, publish an explicit JSON index such as
`{"architecture":"mipsel_24kc","packages":{}}`.

The source publisher uses `rsync --checksum` to catch changed packages
and signatures with unchanged sizes and timestamps. It reads matching
files on both sides. A first publication seeds the served index with
validated local data. On subsequent merges, an upstream error preserves
the previously served index. A first source publication may omit the core
index. Once published, a missing input core index stops publication before
rsync runs. Empty feed directories stay out of `feeds.conf`.

The marker binds the entire release to one set of sources. Switching
`ASU_MERGE_INDEXES` between `1` (merge indexes) and `0` (local indexes
only) changes that set, as does changing a feed prefix, URL or selection.
Source publication rejects other values. Direct merging is disabled for
local-only trees, even if the command lists no extra repositories.
The official target sets `1` even if `config.mk` sets `0`. An explicit
`ASU_MERGE_INDEXES=0` on its command line aborts publication. A release
published with `0` cannot accept official targets in that mode. To use
both source and official builds for one release, set `ASU_MERGE_INDEXES=1`
for **all** its targets before the first publication.

In merged mode, the release includes the distinct rendered entries from
every `repositories-extra.conf`. A new profile or device with a new feed,
a removed repository or a changed kernel ABI in a kmods URL changes the
marker. Full-line comments, reordered lines and repeated identical entries
do not.

ASU refuses to mix sources in a published tree. To switch, move the
affected release directory outside the served tree and republish **all**
its targets with the same new settings. Follow the same procedure for an
older tree with published `packages/*/feeds.conf` files but no marker.
Earlier local-only trees and direct merges with neither a self URL nor
feed entries shared an ambiguous marker. Republish those trees as well.
The normal merged Make workflow retains its existing marker format.
Keep the old directory until you verify the new indexes. Removing the
marker alone does not clear the old feeds.

Before moving an existing release, record every target and subtarget,
including any that are missing from `.targets.json` after a failed publish.
Run the same read-only commands afterwards and compare both lists.

```sh
release=asu/metadata/releases/25.12.6
find "$release/targets" -mindepth 3 -maxdepth 3 -name profiles.json -print | sort
jq -r 'keys[]' "$release/.targets.json"
```

- src build: `srcbuilder/feeds-extra.conf` (or per-version
  `srcbuilder/<version>/feeds-extra.conf`) is appended to `feeds.conf.default`
  by `src.install.feeds`. See `feeds-extra.conf.example`.
- imagebuilder: `repositories-extra.conf` from `imagebuilder/<version>/`,
  `.../profiles/<name>/` and `.../devices/<name>/` are **concatenated** in
  that order (all that exist, not first-match) and added to the imagebuilder
  by `scripts/ib-add-repos.sh` (at run time for `img.*`, baked into the image
  for `img.src.*` / `img.official.*`). Lines are always opkg syntax
  (`src/gz <name> <url>`, the name keys the asu index merge).
  `@ASU_UPSTREAM_CUSTOM@` in a url is replaced with `ASU_UPSTREAM_CUSTOM`
  (the asu metadata server of the build host, e.g. `local_core` with the
  src-built core packages), so the files carry no host address; the index
  merge skips such repositories, they are served by the published tree itself:
  - opkg (up to 24.10): appended to `repositories.conf`, signature check
    disabled. Overlapping lines produce harmless "Duplicate src declaration"
    warnings — keep each repo in one file.
  - apk (25.12+): the urls go to `repositories` as `<url>/packages.adb`;
    `*.pem` keys from `imagebuilder/<version>/keys/`, `.../profiles/<name>/keys/`
    and `.../devices/<name>/keys/` are copied to the imagebuilder's `keys/`.
    apk refuses unsigned repositories, so by default (`IMG_APK_ALLOW_UNTRUSTED=1`)
    `--allow-untrusted` is forced — the opkg trust level; `0` requires a key
    for every extra repository (modemfeed publishes none). An unreachable
    extra repository only produces warnings; apk fetches its index with
    `wget -T 60`, so the script also limits wget to 2 tries (the default 20
    would stall every apk call for 20 minutes on a dead host, longer than
    the asu job timeout).
- sdk: `sdkbuilder/feeds-extra.conf` is appended to `feeds.conf.default`
  inside the SDK container.
- asu: `repository_allow_list` in `asu/asu.toml` whitelists external repo URL
  prefixes for client build requests.
- asu index merge (`asu.meta.publish*`): for each extra repository
  `index.json` is fetched first (apk repos and buildbot-style opkg repos ship
  it), `Packages` is the opkg fallback — owut needs a to-version for every
  installed package, so a third-party repo without either blocks `owut upgrade`.

SDK archive is produced by the src build (`CONFIG_SDK=y`) and stored next to the
imagebuilder archive in `artifacts/src/<version>/`. `pkg.sdk.%` builds the SDK
docker image from it, then compiles the package from feeds. Local package
sources placed in `sdkbuilder/packages/<name>/` are mounted into the SDK and
take precedence over feeds.

## Moving a profile from 24.10 to 25.12

OpenWrt 25.12 uses APK. Check the target architecture and the package list
against the new indexes before reusing a 24.10 profile. Replace opkg-only
repositories with APK sources and their signing keys. For example, the
25.12.6 configuration uses `Modem-extras-apk` for 4IceG packages and
`libstdcpp` replaces the opkg package `libstdcpp6`.

When checking the 24.10.8 → 25.12.6 migration on 2026-10-22, we found
`ethstatus` in modemfeed for 24.10. It was missing from the official,
modemfeed and custom 25.12 indexes we checked. Repeat the check for your
profile. These were the sources used during migration.

- 4IceG published [opkg packages](https://github.com/4IceG/Modem-extras/tree/main/myrepo)
  and [APK packages](https://github.com/4IceG/Modem-extras-apk/tree/main/myapk)
  separately. The APK feed included `luci-app-3ginfo-lite` and `luci-app-modemband`.
- [modemfeed](https://github.com/koshev-msk/modemfeed) supplied
  `luci-proto-openvpn`, `telegrambot`, `luci-app-atinout` and `luci-app-smstools3` at
  `https://openwrt.132lan.ru/packages/25.12/packages/<arch>/modemfeed`.
  That APK feed was unsigned at the time.
- The custom kernel module feed supplied `kmod-amneziawg` under
  `releases/25.12.6/targets/<target>/<subtarget>/kmods/<kver>`. Use the
  full kernel version and ABI hash for `<kver>`.
- The custom userspace feed at `releases/packages-25.12/<arch>/packages`
  supplied `luci-proto-amneziawg`, `internet-detector*`, `luci-app-ssclash`,
  `ssclash-mihomo`, `beszel-agent` and `luci-app-log-viewer`.

The custom feeds covered only `aarch64_cortex-a53` and `mipsel_24kc` during
that migration. For the `rpi-3` profile (`bcm27xx/bcm2710`), `beszel-agent`
was available in the `aarch64_cortex-a53` feed. The profile also configured
separate target package and kernel module feeds. The `x86/64` device needed
no custom packages and had no custom 25.12 feed.

Check each package in its source feed before publishing ASU metadata.
These examples show where to look for a 25.12 profile. Package availability
can change between builds. Userspace packages can share a branch-wide
feed when their ABI allows it.

| Package | First index to check | Match |
|---|---|---|
| `kmod-amneziawg` | Target's `kmods` feed | Exact release, target, subtarget and full kernel version including the ABI hash |
| `beszel-agent` | Architecture's userspace feed | Branch and compatible architecture, e.g. `aarch64_cortex-a53` |
| `luci-app-atinout` | Third-party `modemfeed` | Branch and architecture, e.g. `mipsel_24kc` |

For a downloaded `index.json`, check its architecture and look up the
package version. Each lookup exits nonzero if the package is missing from
that index. Repeat for each applicable feed.

```sh
jq -r '.architecture // "unspecified"' index.json
jq -er --arg pkg 'beszel-agent' '.packages[$pkg] // empty' index.json
jq -er --arg pkg 'ethstatus' '.packages[$pkg] // empty' index.json
```

## Additional build references

These are historical references from the 24.10 builds and development
notes. Check the release, architecture and signing keys before use.

- Fantastic Packages [sources](https://github.com/fantastic-packages/packages/tree/24.10)
  and [binary archive](https://github.com/fantastic-packages/releases/tree/archive/24.10)
- [Routerich 24.10.5 packages](https://github.com/routerich/packages.routerich/tree/24.10.5/routerich)
  and the kiddin9 URL pattern `https://dl.openwrt.ai/packages-24.10/<arch>/kiddin9/`
- [OpenWrt workflows](https://github.com/csharper2005/openwrt-actions/tree/main/.github/workflows)
  and package jobs for [SSClash](https://github.com/zerolabnet/SSClash/blob/main/.github/workflows/build.yml)
  and [Beszel Agent](https://github.com/vernette/beszel-agent-openwrt/blob/master/.github/workflows/build-package.yml)
- [MediaTek firmware replacement on GL-MT6000](https://forum.openwrt.org/t/retired-thread-gl-inet-flint-2-gl-mt6000-snapshot-experimental-bleeding-edge/197278/39)
- [Huasifei WH3000 fan control patch](https://github.com/padavanonly/immortalwrt-mt798x-6.6/pull/211)
  and [LuCI fan control](https://github.com/bigmalloy/luci-app-fancontrol)

One open idea is a `make img.ib.%` wrapper for `package_whatdepends`,
`package_depends` and `manifest`. It is not an implemented target.

# Package builds (pkg.* / SDK containers)

`pkg.<name>` and `pkg.build PKGS="a b c"` compile packages with the official
`openwrt/sdk` docker image; `pkg.sdk.<name>` / `pkg.sdk.build` do the same
with the SDK produced by the src build (for patched trees / custom vermagic).
Built `.ipk`/`.apk` files land in `artifacts/pkg/<version>/`
(`.../tmp` holds the raw output of the last run).
Use `make pkg.clean.tmp` to remove that output. Unknown `pkg.clean.*`
goals fail before starting a build or clearing its output.

- **Persistent SDK state**: the container's `/builder` lives in a named docker
  volume (`owrt-pkg-<builder>-<target>-<subtarget>-<tag>`) — feeds checkout,
  `dl/` and build/staging dirs survive between runs, so a warm rebuild only
  recompiles what changed. Docker seeds the volume from the image on first
  use; a re-pulled image under the same tag does NOT refresh it — reset with
  `pkg.clean.state` (current target/release) or `pkg.clean.state.all`.
  Disable per run with `SDK_STATE=0`.
- **ccache**: `CONFIG_CCACHE=y` is injected before `defconfig` (disable with
  `SDK_CCACHE=0`); the cache lives inside the state volume, so recompiles
  after version bumps or `pkg.clean.state`-less config changes hit it.
- **feeds update tolerance**: with a persisted workdir the tag-pinned feeds
  (e.g. `base;vX.Y.Z`) sit on a detached HEAD where `git pull` fails; the
  update is tolerated with a warning — the checkout is already correct, and a
  genuinely missing feed still fails the install/compile step.
- **Ownership**: the SDK compiles as its buildbot uid; after each build a root
  run of the same image chowns the output back to the host user, and
  `pkg.clean.tmp` falls back to a root container when an interrupted build
  left container-owned files behind.
- **Extra feeds**: `pkg.build` and `pkg.sdk.build` accept
  `SDK_FEEDS_EXTRA=<file>` relative to the checkout. Collect the output from
  `artifacts/pkg/<version>/tmp` before the next build recreates that directory.

## Export an SDK as a Docker image

Use `make sdk.build` to prepare a patched SDK for another tool without
compiling packages. Start with the matching SDK archive from `src.all` or
CI and the local srcbuilder base image. For example, with the default
Docker builder and image names, run

```sh
make src.docker.build  # if the srcbuilder base image is missing
make sdk.build OWRT_RELEASE=24.10.8 SRC_TARGET=ramips SRC_SUBTARGET=mt7621
docker image inspect varch/openwrt-sdkbuilder:ramips-mt7621-v24.10.8
```

The image name is `<SDK_BUILDER_IMAGE>:<target>-<subtarget>-<IMG_BUILDER_IMAGE_TAG>`.
Use `make info` with the same settings to check the tag for a branch or
snapshot. The image contains the SDK in `/builder` and runs as `buildbot`.
Consumers can use the image directly without this checkout. Rebuild the
image after changing the SDK archive.

# ASU server

Self-hosted [attended sysupgrade server](https://github.com/openwrt/asu) for
`owut` / `luci-app-attendedsysupgrade`, API on `http://<host>:8000`. Services,
make targets, custom-device cycle, tag mapping — see [asu/README.md](asu/README.md).

## Inspect a firmware image

For an image containing SquashFS, install `binwalk` and `squashfs-tools`.
Work with a trusted copy in a fresh directory as an unprivileged user.
For a gzip archive, decompress it first, for example with
`gzip -dk image.img.gz`, then use `image.img` in place of `image.bin` below.
Use the [manual commands](#manual-extraction-by-image-format) below, or
if you already have the optional `unpack-firmware.sh` helper and its
adjacent `lib.sh`, set `unpack` to the helper's path and preview extraction.

```sh
unpack="$HOME/bin/unpack-firmware.sh"
"$unpack" -n image.bin
```

Check the first SquashFS offset and output path reported by the dry run.
Offsets vary between builds. If the result matches the image, extract it
to the new `image-root/` directory and check the release.

```sh
"$unpack" image.bin
cat image-root/etc/openwrt_release
```

For an opkg image, inspect the installed packages with
`ls -l image-root/usr/lib/opkg/info/`.

### Manual extraction by image format

Use a fresh directory for each example. For a sysupgrade **TAR**, list the
members with `tar -tf image.bin`. Replace the sample path below with the
exact `root` member from that listing. Check that it contains SquashFS
before extracting it.

```sh
member='sysupgrade-demo/root'
tar -xOf image.bin "$member" > root.squashfs &&
    unsquashfs -s root.squashfs &&
    unsquashfs -d image-root root.squashfs
```

A standalone **SquashFS root filesystem** starts at byte zero. If the
image is compressed with gzip, decompress it before checking the superblock.

```sh
gzip -dk rootfs.img.gz &&
    unsquashfs -s rootfs.img &&
    unsquashfs -d image-root rootfs.img
```

For a disk or firmware image with **embedded SquashFS**, use `binwalk image.bin`
to locate the intended filesystem. Set `offset` to its decimal byte offset
in this image. Verify the superblock at that offset before extraction.

```sh
unsquashfs -s -o "${offset:?set the SquashFS byte offset}" image.bin &&
    unsquashfs -o "$offset" -d image-root image.bin
```

### Historical image layouts

These are decimal byte offsets recorded for individual builds. Locate the
filesystem in your own image and verify its superblock as shown above.
For gzip images, measure from the start of the decompressed file.

| Target | Image | SquashFS location in that build |
|---|---|---|
| `bcm47xx/mips74k` | CHK | 2506810 inferred from the original extraction notes (58-byte CHK header + 28-byte TRX header + 2506724 bytes) |
| `ramips/mt7621` | Sysupgrade BIN | 3183208 |
| `mediatek/filogic` | Sysupgrade TAR | Extract the `root` member first |
| `mediatek/filogic` | Sysupgrade ITB | 5668864 |
| `bcm27xx/bcm2710` | Sysupgrade IMG.GZ | 75497472 |
| `x86/64` | SquashFS rootfs IMG.GZ | 0 |

# Standalone ImageBuilder with a patched kernel module

For a standalone build, append these lines after the existing assignments
in the target's source builder configuration to keep the device selections.

```make
CONFIG_LINE_ADD += CONFIG_BUILDBOT=n CONFIG_IB_STANDALONE=y
CONFIG_SED_LINE_DELETE += CONFIG_BUILDBOT=y CONFIG_IB_STANDALONE=n
```
