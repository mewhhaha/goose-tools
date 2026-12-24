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

pkg=goose-to-wasm-v2026.6-24-linux-x64
if [[ -n "${GOOSEW:-}" ]]; then
    goosew_bin="$GOOSEW"
elif [[ -x "$HOME/.local/opt/$pkg/bin/goosew" ]]; then
    goosew_bin="$HOME/.local/opt/$pkg/bin/goosew"
else
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-24/$pkg.tar.gz" \
        f7b77b426273f05e1e5e1770f23d1cf6910ba47cdbbda015a4072328cbe762d3
    goosew_bin="$stage/$pkg/bin/goosew"
fi
wtime_bin_sha=4089f5919cd096a35c647f94e8d31339f0231a29fe80304fafbe1f76d0552a0a
wtime_home="$HOME/.local/opt/wtime-v0.18.48/wtime-aot"
if [[ -n "${WTIME_AOT:-}" ]]; then
    wtime_bin="$WTIME_AOT"
elif [[ -x "$wtime_home" ]] && echo "$wtime_bin_sha  $wtime_home" | sha256sum --check --status; then
    wtime_bin="$wtime_home"
else
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.48/wtime-aot-v0.18.48-x86_64-unknown-linux-gnu.tar.gz" \
        b04d8a053ab6a18cbed4049c69792f535a6c6da3633d1044148a8b2d0275e9df
    wtime_bin="$stage/wtime-aot"
    echo "$wtime_bin_sha  $wtime_bin" | sha256sum --check --status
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
