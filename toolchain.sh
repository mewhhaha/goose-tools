# Shared by build.sh and the opt-in benchmark runner. Run from the
# repository root with a private temporary directory. Only a build
# may download missing archives. Both paths verify them before use.
goose_tools_unpack() {
    local stage="$1" mode="$2" url="$3" sha="$4" archive="build/${4}.tar.gz"
    if [[ ! -f "$archive" ]]; then
        if [[ "$mode" != download ]]; then
            echo "Missing cached compiler. Run ./build.sh or set GOOSEW and WTIME_AOT." >&2
            return 2
        fi
        curl -fsSL --retry 3 "$url" -o "$stage/download"
        echo "$sha  $stage/download" | sha256sum --check --status
        mv "$stage/download" "$archive"
    fi
    echo "$sha  $archive" | sha256sum --check --quiet
    tar -xzf "$archive" -C "$stage"
}

# Return the resolved goosew path in goosew_bin.
goose_tools_goosew() {
    local stage="$1" mode="$2" pkg
    pkg=goose-to-wasm-v2026.6-40-linux-x64
    if [[ -n "${GOOSEW:-}" ]]; then
        goosew_bin="$GOOSEW"
    elif [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
        goosew_bin="$HOME/.local/opt/$pkg/bin/goosew"
    else
        goose_tools_unpack "$stage" "$mode" "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-40/$pkg.tar.gz" \
            a403f6e2a02e4fdeb5cc3b96187b6ff8bf26b0457ecd24e3dfb529a75a01b5d0
        goosew_bin="$stage/$pkg/bin/goosew"
    fi
}

# Return the resolved wtime-aot path in wtime_bin.
goose_tools_wtime() {
    local stage="$1" mode="$2" wtime_bin_sha wtime_home
    wtime_bin_sha=01cd465f896350a71a0c5c5b2fa2ee850a28995f9fbd3bcea050f37c84e1b941
    wtime_home="$HOME/.local/opt/wtime-v0.18.64/wtime-aot"
    if [[ -n "${WTIME_AOT:-}" ]]; then
        wtime_bin="$WTIME_AOT"
    elif [[ -x "$wtime_home" ]] && echo "$wtime_bin_sha  $wtime_home" | sha256sum --check --status; then
        wtime_bin="$wtime_home"
    else
        goose_tools_unpack "$stage" "$mode" "https://github.com/mewhhaha/wtime/releases/download/v0.18.64/wtime-aot-v0.18.64-x86_64-unknown-linux-gnu.tar.gz" \
            f6e4558d54bc3c5685dcefefd57b246b3f464a2d158b866e3129b80c4e23aa08
        wtime_bin="$stage/wtime-aot"
        echo "$wtime_bin_sha  $wtime_bin" | sha256sum --check --status
    fi
}

# Return the resolved paths in goosew_bin and wtime_bin.
goose_tools_compilers() {
    goose_tools_goosew "$1" "$2"
    goose_tools_wtime "$1" "$2"
}
