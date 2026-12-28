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

source ./toolchain.sh
goose_tools_compilers "$stage" download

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
