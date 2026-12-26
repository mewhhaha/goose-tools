#!/usr/bin/env bash
# Build the optional command without changing the formatter/LSP bootstrap.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
stage=$(mktemp -d build/debug.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
cp debug/main.goose "$stage"
for dir in types decode validate runtime goose_host; do
    cp -R "${WTIME_SRC:-../wtime/src}/$dir" "$stage/"
done
"${GOOSEW:-goosew}" "$stage/main.goose" --target wasm-direct --wasm-memory64 \
    --wasm-fixed-regions --wasm-max-pages 262144 "${GOOSE_OPT:--O2}" -o "$stage/debug.wasm"
"${WTIME_AOT:-wtime-aot}" "$stage/debug.wasm" --backend x64 -o "$stage/debug.elf"
mv "$stage/debug.elf" build/debug.elf
