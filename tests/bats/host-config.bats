#!/usr/bin/env bats

# Make refreshes local.mk while reading the Makefile. Always use a clean
# temporary checkout and synthetic settings.
setup() {
    # Keep the caller's CLI overrides (e.g. XDG_CONFIG_HOME) out of the fixture.
    unset MAKEFLAGS MFLAGS MAKEOVERRIDES XDG_BUILDROOT ARGS BATS_DIR
    export HOME="$BATS_TEST_TMPDIR/home"
    export XDG_CONFIG_HOME="$BATS_TEST_TMPDIR/config"
    mkdir -p "$BATS_TEST_TMPDIR/work/asu"
    cd "$BATS_TEST_TMPDIR/work" || return
    cp "$BATS_TEST_DIRNAME/../../Makefile" .
    cp -R "$BATS_TEST_DIRNAME/../../versions" .
}

@test "checkout copies follow linked settings under the Buildroot XDG directory" {
    config="$XDG_CONFIG_HOME/openwrt-buildroot"
    private="$HOME/sync/openwrt/buildroot"
    mkdir -p "$config" "$private"
    echo 'SRC_TARGET := x86' > "$private/config.mk"
    echo 'enabled = true' > "$private/asu.toml"
    ln -s "$private/config.mk" "$private/asu.toml" "$config/"
    make asu/asu.toml
    cmp "$private/config.mk" local.mk
    cmp "$private/asu.toml" asu/asu.toml
    [ ! -L local.mk ]
    [ ! -L asu/asu.toml ]
}

@test "Make reads a copied configuration once and honors a newer local override" {
    config="$XDG_CONFIG_HOME/openwrt-buildroot"
    mkdir -p "$config"
    echo 'ARGS += --host' > "$config/config.mk"
    touch -t 202001011200 "$config/config.mk"
    for _ in 1 2; do
        run make -n test.bats
        [ "$status" -eq 0 ]
        [[ "$output" == *"bats --host tests/bats"* ]]
    done
    echo 'ARGS += --local' > local.mk
    run make -n test.bats
    [ "$status" -eq 0 ]
    [[ "$output" == *"bats --host --local tests/bats"* ]]
}

@test "a failed settings refresh stops before deploying a stale checkout" {
    config="$XDG_CONFIG_HOME/openwrt-buildroot"
    mkdir -p "$config" ../host
    echo 'SRC_TARGET := stale' > local.mk
    touch -t 202001011200 local.mk
    echo 'SRC_TARGET := fresh' > "$config/config.mk"
    printf '#!/bin/sh\nexit 1\n' > ./cp
    chmod +x cp
    run env PATH="$PWD:$PATH" make deploy DEPLOY_DEST="$BATS_TEST_TMPDIR/host"
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot refresh local.mk"* ]]
    [ ! -e ../host/local.mk ]
    grep -Fxq 'SRC_TARGET := stale' local.mk
}

@test "XDG_BUILDROOT selects both settings without reading the default directory" {
    config="$BATS_TEST_TMPDIR/host"
    mkdir -p "$config" "$XDG_CONFIG_HOME/openwrt-buildroot"
    echo 'OWRT_RELEASE := invalid-default' > "$XDG_CONFIG_HOME/openwrt-buildroot/config.mk"
    echo 'SRC_TARGET := x86' > "$config/config.mk"
    echo 'enabled = true' > "$config/asu.toml"
    run make XDG_BUILDROOT="$config" asu/asu.toml info
    [ "$status" -eq 0 ]
    [[ "$output" == *"SRC_TARGET: x86"* ]]
    cmp "$config/config.mk" local.mk
    cmp "$config/asu.toml" asu/asu.toml
}

@test "an empty or whitespace-containing override fails before it can read stale settings" {
    echo 'OWRT_RELEASE := stale' > local.mk
    run make XDG_BUILDROOT= help
    [ "$status" -ne 0 ]
    [[ "$output" == *"XDG_BUILDROOT must not be empty"* ]]
    run make XDG_BUILDROOT="$BATS_TEST_TMPDIR/config with spaces" help
    [ "$status" -ne 0 ]
    [[ "$output" == *"XDG_BUILDROOT must not contain whitespace"* ]]
}

@test "whitespace in the XDG directory fails before reading or copying settings" {
    xdg="$BATS_TEST_TMPDIR/config with spaces"
    config="$xdg/openwrt-buildroot"
    mkdir -p "$config"
    echo 'SRC_TARGET := x86' > "$config/config.mk"
    echo '# keep' > local.mk
    run env XDG_CONFIG_HOME="$xdg" make help
    [ "$status" -ne 0 ]
    [[ "$output" == *"XDG_BUILDROOT must not contain whitespace"* ]]
    [ "$(cat local.mk)" = '# keep' ]
    run env -u XDG_CONFIG_HOME HOME="$BATS_TEST_TMPDIR/home with spaces" make help
    [ "$status" -ne 0 ]
    [[ "$output" == *"XDG_BUILDROOT must not contain whitespace"* ]]
}

@test "an empty XDG_CONFIG_HOME selects the default directory before reading local.mk" {
    config="$HOME/.config/openwrt-buildroot"
    mkdir -p "$config"
    echo 'SRC_TARGET := stale' > local.mk
    touch -t 202001011200 local.mk
    echo 'SRC_TARGET := x86' > "$config/config.mk"
    echo 'enabled = true' > "$config/asu.toml"
    run env XDG_CONFIG_HOME= make asu/asu.toml info
    [ "$status" -eq 0 ]
    [[ "$output" == *"SRC_TARGET: x86"* ]]
    cmp "$config/config.mk" local.mk
    cmp "$config/asu.toml" asu/asu.toml
}

@test "deploy preserves host settings when absent locally and updates both when supplied" {
    host="$BATS_TEST_TMPDIR/host"
    mkdir -p "$host/asu"
    echo 'SRC_TARGET := host' > "$host/local.mk"
    echo 'enabled = false' > "$host/asu/asu.toml"
    touch "$host/obsolete"
    run make deploy.diff DEPLOY_DEST="$host"
    [ "$status" -eq 0 ]
    [[ "$output" != *"deleting local.mk"* && "$output" != *"deleting asu/asu.toml"* ]]
    [ -f "$host/obsolete" ]
    make deploy DEPLOY_DEST="$host"
    [ ! -e "$host/obsolete" ]
    [ "$(cat "$host/local.mk")" = 'SRC_TARGET := host' ]
    [ "$(cat "$host/asu/asu.toml")" = 'enabled = false' ]

    config="$XDG_CONFIG_HOME/openwrt-buildroot"
    mkdir -p "$config"
    echo 'SRC_TARGET := x86' > "$config/config.mk"
    echo 'enabled = true' > "$config/asu.toml"
    make deploy DEPLOY_DEST="$host"
    cmp "$config/config.mk" "$host/local.mk"
    cmp "$config/asu.toml" "$host/asu/asu.toml"
}

@test "deploy updates settings with identical sizes and timestamps" {
    host="$BATS_TEST_TMPDIR/host"
    mkdir -p "$host/asu"
    echo 'SRC_TARGET := arm' > "$host/local.mk"
    echo 'SRC_TARGET := x86' > local.mk
    echo 'port = 80' > "$host/asu/asu.toml"
    echo 'port = 81' > asu/asu.toml
    touch -r local.mk "$host/local.mk"
    touch -r asu/asu.toml "$host/asu/asu.toml"
    run make deploy.diff DEPLOY_DEST="$host"
    [ "$status" -eq 0 ]
    [[ "$output" == *"local.mk"* && "$output" == *"asu/asu.toml"* ]]
    [ "$(cat "$host/local.mk")" = 'SRC_TARGET := arm' ]
    [ "$(cat "$host/asu/asu.toml")" = 'port = 80' ]
    make deploy DEPLOY_DEST="$host"
    cmp local.mk "$host/local.mk"
    cmp asu/asu.toml "$host/asu/asu.toml"
}
