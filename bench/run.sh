#!/usr/bin/env bash
# Resolve the same compiler pair as the build, without downloads.
# Keep benchmark and input paths relative to the caller.
set -eEuo pipefail
trap 'exit 2' ERR
caller=$PWD
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
case "${1-}" in
    ""|-h|--help) exec python3 -B "$root/bench/verify_gain.py" "$@" ;;
esac
cd -- "$root"
if [[ ! -x build/goose-tools.elf ]]; then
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
