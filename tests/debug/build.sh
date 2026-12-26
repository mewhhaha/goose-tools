#!/usr/bin/env bash
# Build the sample with the review compiler, then run the wtime replay test.
set -euo pipefail
cd "$(dirname "$0")/../.."
gw=$(realpath "${GOOSE_TO_WASM:-../goose-to-wasm}")
rt=$(realpath "${WTIME_SRC:-../wtime/src}")
mkdir -p build
stage=$(mktemp -d build/worker.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT

compiler=${DEBUG_COMPILER:-}
if [[ -z $compiler ]]; then
    "${GOOSEW:-goosew}" "$gw/selfhost/main.goose" --stdlib "$gw/stdlib" \
        --target wasm-direct --wasm-sparse-stacks --wasm-bundled-host -O2 -o "$stage/compiler.wasm"
    compiler="$stage/compiler.elf"
    "${WTIME_AOT:-wtime-aot}" "$stage/compiler.wasm" --backend x64 -o "$compiler"
fi
compile() {
    local source=$1
    shift
    "$compiler" --allow-files "$PWD/tests/debug" --allow-files "$PWD/$stage" \
        --allow-files "$gw/stdlib" -- "$source" --stdlib "$gw/stdlib" \
        --target wasm-direct --no-daemon -j 1 "$@"
}
compile tests/debug/worker.goose -O0 -o "$stage/plain.wasm"
compile tests/debug/worker.goose -O0 --wasm-debug-map -o "$stage/worker.wasm"
# The control changes only the decision, leaving the faulty source intact.
sed 's/east > west/east < west/' tests/debug/worker.goose > "$stage/fixed.goose"
compile "$stage/fixed.goose" -O0 --wasm-debug-map -o "$stage/fixed.wasm"
compile tests/debug/claim.goose -O0 -o "$stage/claim-plain.wasm"
for name in queue frames scalars state claim claim-fixed locks messages; do
    compile "tests/debug/$name.goose" -O0 --wasm-debug-map -o "$stage/$name.wasm"
done
# Keep each edit on one line so that the comparison can align the visits.
sed 's/let charge = if i == 1 .*;/let charge = candidate;/' tests/debug/queue.goose > "$stage/correct.goose"
sed 's/let chosen = if load .*;/let chosen = 64 \/ (32 - load);/' tests/debug/queue.goose > "$stage/trap.goose"
sed 's/for i in 3 {/for i in 2500 {/' tests/debug/queue.goose > "$stage/long.goose"
sed 's/for i in 3 {/for i in 17000 {/' tests/debug/queue.goose > "$stage/overflow.goose"
echo 'fn main() { print(7); }' > "$stage/output.goose"
echo 'fn main() { let n = 7; }' > "$stage/pure.goose"
# Use stable source names in the maps, independent of the temporary directory.
compiler=$(realpath "$compiler")
(
    cd "$stage"
    variant() {
        "$compiler" --allow-files "$PWD" --allow-files "$gw/stdlib" -- \
            "$1.goose" --stdlib "$gw/stdlib" --target wasm-direct --no-daemon -j 1 -O0 "${@:2}"
    }
    for name in correct trap long overflow output pure; do
        variant "$name" --wasm-debug-map -o "$name.wasm"
    done
    variant long -o long-plain.wasm
)
if compile tests/debug/worker.goose -O2 --wasm-debug-map -o "$stage/bad.wasm" 2>"$stage/error"; then
    echo "expected optimized debug build to fail" >&2
    exit 1
fi
grep -q 'requires a checked -O0' "$stage/error"
"${GOOSEW:-goosew}" "$rt/test_replay.goose" --target wasm-direct --wasm-memory64 \
    --wasm-fixed-regions --wasm-max-pages 262144 "${GOOSE_OPT:--O2}" -o "$stage/test.wasm"
"${WTIME_AOT:-wtime-aot}" "$stage/test.wasm" --backend x64 -o "$stage/test.elf"
"$stage/test.elf" -- < "$stage/worker.wasm"
mv "$stage"/{fixed,worker,plain,queue,frames,scalars,state,correct,trap,long,long-plain,overflow,output,pure,claim,claim-plain,claim-fixed,locks,messages}.wasm build/
