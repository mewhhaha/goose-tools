#!/usr/bin/env bash
# Resolve the same compiler pair as the build, without downloads.
# Keep program, profile, and input paths relative to the caller.
set -eEuo pipefail
trap 'exit 2' ERR
caller=$PWD
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
if [[ "$#" -eq 0 ]]; then
    exec python3 -B "$root/tools/regions.py" --help
fi
skip_next=0
for arg in "$@"; do
    if [[ "$skip_next" -eq 1 ]]; then
        skip_next=0
        continue
    fi
    case "$arg" in
        --) break ;;
        --input|--args|--opt|--headroom|--write-profile) skip_next=1 ;;
        -h|--help) exec python3 -B "$root/tools/regions.py" "$@" ;;
    esac
done
cd -- "$root"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
source ./toolchain.sh
# Keep compiler resolution chatter off stdout so --json stays clean.
goose_tools_compilers "$stage" cached >&2
export GOOSEW="$goosew_bin" WTIME_AOT="$wtime_bin"
trap - ERR
(cd -- "$caller" && python3 -B "$root/tools/regions.py" "$@")
