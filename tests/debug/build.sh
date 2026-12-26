#!/usr/bin/env bash
# Build the sample with the review compiler, then run the wtime replay test.
set -euo pipefail
cd "$(dirname "$0")/../.."
gw=$(realpath "${GOOSE_TO_WASM:-../goose-to-wasm}")
rt=$(realpath "${WTIME_SRC:-../wtime/src}")
mkdir -p build
stage=$(mktemp -d build/worker.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT

"${GOOSEW:-goosew}" "$gw/selfhost/main.goose" --stdlib "$gw/stdlib" \
    --target wasm-direct --wasm-sparse-stacks --wasm-bundled-host -O2 -o "$stage/compiler.wasm"
"${WTIME_AOT:-wtime-aot}" "$stage/compiler.wasm" --backend x64 -o "$stage/compiler.elf"
compile() {
    local source=$1
    shift
    "$stage/compiler.elf" --allow-files "$PWD/tests/debug" --allow-files "$PWD/$stage" \
        --allow-files "$gw/stdlib" -- "$source" --stdlib "$gw/stdlib" \
        --target wasm-direct --no-daemon -j 1 "$@"
}
compile tests/debug/worker.goose -O0 -o "$stage/plain.wasm"
compile tests/debug/worker.goose -O0 --wasm-debug-map -o "$stage/worker.wasm"
# The control changes only the decision, leaving the faulty source intact.
sed 's/east > west/east < west/' tests/debug/worker.goose > "$stage/fixed.goose"
compile "$stage/fixed.goose" -O0 --wasm-debug-map -o "$stage/fixed.wasm"
if compile tests/debug/worker.goose -O2 --wasm-debug-map -o "$stage/bad.wasm" 2>"$stage/error"; then
    echo "expected optimized debug build to fail" >&2
    exit 1
fi
grep -q 'requires a checked -O0' "$stage/error"
"${GOOSEW:-goosew}" "$rt/test_replay.goose" --target wasm-direct --wasm-memory64 \
    --wasm-fixed-regions --wasm-max-pages 262144 "${GOOSE_OPT:--O2}" -o "$stage/test.wasm"
"${WTIME_AOT:-wtime-aot}" "$stage/test.wasm" --backend x64 -o "$stage/test.elf"
"$stage/test.elf" -- < "$stage/worker.wasm"
mv "$stage/fixed.wasm" "$stage/worker.wasm" "$stage/plain.wasm" build/
