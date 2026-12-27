#!/usr/bin/env bash
# Builds build/goose-tools.elf, which bin/goose-tools runs, with pinned tools.
# GOOSEW and WTIME_AOT name other ones; GOOSE_OPT is -O2 or -O0.
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -sm) != "Linux x86_64" ]]; then
    echo "The pinned build tools require Linux x86-64" >&2
    exit 1
fi

opt=${GOOSE_OPT:--O2}
case "$opt" in -O0|-O2) ;; *) echo "GOOSE_OPT must be -O0 or -O2" >&2; exit 2 ;; esac
mkdir -p build
stage=$(mktemp -d build/tools.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT

unpack() {
    local url="$1" sha="$2" archive="build/${2}.tar.gz"
    if [[ ! -f "$archive" ]]; then
        curl -fsSL --retry 3 "$url" -o "$stage/download"
        echo "$sha  $stage/download" | sha256sum --check --status
        mv "$stage/download" "$archive"
    fi
    echo "$sha  $archive" | sha256sum --check --status
    tar -xzf "$archive" -C "$stage"
}

pkg=goose-to-wasm-v2026.6-35-linux-x64
if [[ -n "${GOOSEW:-}" ]]; then
    goosew_bin="$GOOSEW"
elif [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
    goosew_bin="$HOME/.local/opt/$pkg/bin/goosew"
else
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-35/$pkg.tar.gz" \
        3031d5fd6b13976c18bf4c27ea1fca973a9f5c173fd15617305a548939081695
    goosew_bin="$stage/$pkg/bin/goosew"
fi
wtime_bin_sha=717322b5263079a99b70220665b1c3c9ab478a17f5be992c0f1e738521657932
wtime_home="$HOME/.local/opt/wtime-v0.18.59/wtime-aot"
if [[ -n "${WTIME_AOT:-}" ]]; then
    wtime_bin="$WTIME_AOT"
elif [[ -x "$wtime_home" ]] && echo "$wtime_bin_sha  $wtime_home" | sha256sum --check --status; then
    wtime_bin="$wtime_home"
else
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.59/wtime-aot-v0.18.59-x86_64-unknown-linux-gnu.tar.gz" \
        c3d6761af1bf893e35b3472561c90de052fa955bb7d544d31615cef5c7e2bdec
    wtime_bin="$stage/wtime-aot"
    echo "$wtime_bin_sha  $wtime_bin" | sha256sum --check --status
fi

if [[ ${1-} == --debug ]]; then
    GOOSEW="$goosew_bin" WTIME_AOT="$wtime_bin" bash debug/bootstrap.sh "$stage"
    exit 0
fi

./frontend.sh

# Performance contracts are specific to this std.goose. Embed the exact
# reference bytes so a --stdlib override cannot inherit them by name.
stdlib="$(dirname "$(readlink -f "$goosew_bin")")/stdlib"
if echo "3681a0a87091843dd275ba72d368cc54db2926075b57c52fbd8ac9c0fc27fb87  $stdlib/std.goose" | sha256sum --check --status; then
    cp "$stdlib/std.goose" build/lint-std.txt
else
    : >build/lint-std.txt
fi

if echo "fb39f896731faf3799e81727f7261849a62bdfbdc92d5fdbc36405a85830f322  $stdlib/dictionary.goose" | sha256sum --check --status; then
    cp "$stdlib/dictionary.goose" build/lint-dictionary.txt
else
    : >build/lint-dictionary.txt
fi

# The front end's tables outgrow the default 64 MiB a stack on programs of
# about 100,000 lines. This is address space, not memory.
"$goosew_bin" src/main.goose --target wasm-direct --wasm-bundled-host \
    --wasm-sparse-stacks --wasm-stack-reserve 256M "$opt" -o "$stage/goose-tools.wasm"
"$wtime_bin" "$stage/goose-tools.wasm" --backend x64 -o "$stage/goose-tools.elf"

# The language server checks programs with the library of the same release.
cp -r "$stdlib" "$stage/stdlib"
rm -rf build/stdlib
mv "$stage/stdlib" build/stdlib
mv "$stage/goose-tools.elf" build/goose-tools.elf

# Exercise both direct-Wasm profiles with the same verified release
# executables before the temporary toolchain directory goes away.
if [[ ${GOOSE_TEST_PERFORMANCE:-0} == 1 ]]; then
    export GOOSEW="$(readlink -f "$goosew_bin")"
    export WTIME_AOT="$(readlink -f "$wtime_bin")"
    python3 -B tests/performance/check_edits.py
    python3 -B tests/performance/differential.py
fi
