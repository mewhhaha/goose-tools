#!/usr/bin/env bash
# Called by ./build.sh --debug with its private stage and verified bootstrap.
set -euo pipefail
stage=$1
compiler=ec8a43882434991e9ab712bbdcedae3c44c1c191
runtime=a9a060d1ac264e8402381f0d0f8c84742daa1bf4

checkout() {
    local repo=$1 commit=$2
    shift 2
    git init -q "$stage/$repo"
    git -C "$stage/$repo" remote add origin "https://github.com/mewhhaha/$repo.git"
    git -C "$stage/$repo" fetch -q --no-tags --filter=blob:none --depth=1 origin "$commit"
    # Sparse checkout batches missing blobs and skips large benchmark archives.
    git -C "$stage/$repo" sparse-checkout set --no-cone "$@"
    git -C "$stage/$repo" checkout -q --detach "$commit"
}
echo 'Preparing debugger dependencies'
if [[ -z ${GOOSE_TO_WASM:-} ]]; then
    checkout goose-to-wasm "$compiler" /selfhost/ '!/selfhost/results/' /stdlib/ /native/ /LICENSE
    export GOOSE_TO_WASM="$stage/goose-to-wasm"
fi
if [[ -z ${WTIME_SRC:-} ]]; then
    checkout wtime "$runtime" /src/ /LICENSE-APACHE /LICENSE-MIT
    export WTIME_SRC="$stage/wtime/src"
fi

# Keep bootstrap diagnostics available when a build fails. The compiler
# otherwise prints hundreds of dependency warnings on a clean install.
build_stage() {
    local label=$1
    shift
    echo "$label"
    if ! "$@" >"$stage/build.log" 2>&1; then
        cat "$stage/build.log" >&2
        exit 1
    fi
}
build_stage 'Building the debugger with wtime' ./build-debug.sh
gw=$(realpath "$GOOSE_TO_WASM")
build_stage 'Building goosew with source maps' "$GOOSEW" "$gw/selfhost/main.goose" --stdlib "$gw/stdlib" \
    --target wasm-direct --wasm-sparse-stacks --wasm-bundled-host -O2 -o "$stage/compiler.wasm"
build_stage 'Compiling the sandboxed compiler' "$WTIME_AOT" "$stage/compiler.wasm" --backend x64 -o "$stage/compiler.elf"
DEBUG_COMPILER="$stage/compiler.elf" build_stage 'Building fixtures and checking runtime replay' tests/debug/build.sh
cp -R "$gw/stdlib" "$stage/debug-stdlib"
rm -rf build/debug-stdlib
mv "$stage/debug-stdlib" build/debug-stdlib
mv "$stage/compiler.elf" build/debug-goosew.elf
echo 'Try bin/goose-tools debug tests/debug/queue.goose --input 7'
