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

# Return the resolved paths in goosew_bin and wtime_bin.
goose_tools_compilers() {
    local stage="$1" mode="$2" pkg wtime_bin_sha wtime_home
    pkg=goose-to-wasm-v2026.6-37-linux-x64
    if [[ -n "${GOOSEW:-}" ]]; then
        goosew_bin="$GOOSEW"
    elif [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
        goosew_bin="$HOME/.local/opt/$pkg/bin/goosew"
    else
        goose_tools_unpack "$stage" "$mode" "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-37/$pkg.tar.gz" \
            20c57ea9def5ac68da7521bdf53628f5366e8768d2f73b4cd551da5e12e79f41
        goosew_bin="$stage/$pkg/bin/goosew"
    fi
    wtime_bin_sha=6c968c3150dc7c48d3ad692ddf937f86ef3f10da6dc699c9b8b80a29d9d9f8c8
    wtime_home="$HOME/.local/opt/wtime-v0.18.61/wtime-aot"
    if [[ -n "${WTIME_AOT:-}" ]]; then
        wtime_bin="$WTIME_AOT"
    elif [[ -x "$wtime_home" ]] && echo "$wtime_bin_sha  $wtime_home" | sha256sum --check --status; then
        wtime_bin="$wtime_home"
    else
        goose_tools_unpack "$stage" "$mode" "https://github.com/mewhhaha/wtime/releases/download/v0.18.61/wtime-aot-v0.18.61-x86_64-unknown-linux-gnu.tar.gz" \
            c4983f7d27e3e46e32c82a49d00dee771cc86b3a91c55205e881f4ebd6b85ae9
        wtime_bin="$stage/wtime-aot"
        echo "$wtime_bin_sha  $wtime_bin" | sha256sum --check --status
    fi
}
