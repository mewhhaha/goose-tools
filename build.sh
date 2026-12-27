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

pkg=goose-to-wasm-v2026.6-33-linux-x64
if [[ -n "${GOOSEW:-}" ]]; then
    goosew_bin="$GOOSEW"
elif [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
    goosew_bin="$HOME/.local/opt/$pkg/bin/goosew"
else
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-33/$pkg.tar.gz" \
        8bcda537278794b9d133512889b7272eed0ae649f2f3053108d88e77cc606919
    goosew_bin="$stage/$pkg/bin/goosew"
fi
wtime_bin_sha=68c5f3fdcb01477c87a5e1bacd6bdd59c0909bebd94201a5b20abf205a0f14b5
wtime_home="$HOME/.local/opt/wtime-v0.18.58/wtime-aot"
if [[ -n "${WTIME_AOT:-}" ]]; then
    wtime_bin="$WTIME_AOT"
elif [[ -x "$wtime_home" ]] && echo "$wtime_bin_sha  $wtime_home" | sha256sum --check --status; then
    wtime_bin="$wtime_home"
else
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.58/wtime-aot-v0.18.58-x86_64-unknown-linux-gnu.tar.gz" \
        71a7e16b3b56f48be626870247d0a4ecaf9cfe71d38976313beba6fc23e976ac
    wtime_bin="$stage/wtime-aot"
    echo "$wtime_bin_sha  $wtime_bin" | sha256sum --check --status
fi

if [[ ${1-} == --debug ]]; then
    GOOSEW="$goosew_bin" WTIME_AOT="$wtime_bin" bash debug/bootstrap.sh "$stage"
    exit 0
fi

./frontend.sh

# The front end's tables outgrow the default 64 MiB a stack on programs of
# about 100,000 lines. This is address space, not memory.
"$goosew_bin" src/main.goose --target wasm-direct --wasm-bundled-host \
    --wasm-sparse-stacks --wasm-stack-reserve 256M "$opt" -o "$stage/goose-tools.wasm"
"$wtime_bin" "$stage/goose-tools.wasm" --backend x64 -o "$stage/goose-tools.elf"

# The language server checks programs with the library of the same release.
cp -r "$(dirname "$(readlink -f "$goosew_bin")")/stdlib" "$stage/stdlib"
rm -rf build/stdlib
mv "$stage/stdlib" build/stdlib
mv "$stage/goose-tools.elf" build/goose-tools.elf
