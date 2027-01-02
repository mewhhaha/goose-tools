#!/usr/bin/env bash
# Resolve the same compiler pair as the build, without downloads.
# Keep benchmark, patch, compiler and input paths relative to the caller.
set -eEuo pipefail
trap 'exit 2' ERR
caller=$PWD
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
case "${1-}" in
    ""|-h|--help) exec python3 -B "$root/bench/verify_gain.py" "$@" ;;
esac
needs_tool=1
skip_next=0
for arg in "$@"; do
    if [[ $skip_next -eq 1 ]]; then
        skip_next=0
        continue
    fi
    case "$arg" in
        --) break ;;
        --args|--input|--rounds|--profiles|--project-dir|--head-ref|--goosew-flags)
            skip_next=1 ;;
        --compare-file|--patch|--compare-git|--compare-flags|--compare-goosew)
            needs_tool=0 ;;
    esac
done
cd -- "$root"
if [[ $needs_tool -eq 1 && ! -x build/goose-tools.elf ]]; then
    echo "Run ./build.sh first." >&2
    exit 2
fi
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
source ./toolchain.sh
# Keep compiler diagnostics (including failed checksums) out of a patch.
goose_tools_compilers "$stage" cached >&2
export GOOSEW="$goosew_bin" WTIME_AOT="$wtime_bin"
trap - ERR
(cd -- "$caller" && python3 -B "$root/bench/verify_gain.py" "$@")
