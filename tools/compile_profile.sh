#!/usr/bin/env bash
# Resolve the pinned goosew compiler from toolchain.sh without downloads,
# keeping paths relative to the caller's working directory.
set -eEuo pipefail
trap 'exit 2' ERR
caller=$PWD
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
case "${1-}" in
    ""|-h|--help) exec python3 -B "$root/tools/compile_profile.py" "$@" ;;
esac
cd -- "$root"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
source ./toolchain.sh
# Keep toolchain verification noise off stdout so --json stays clean.
goose_tools_compilers "$stage" cached >&2
export GOOSEW="$goosew_bin"
export GOOSEW_DAEMON=0
if [[ -d "$root/build/stdlib" ]]; then
    export GOOSE_TOOLS_STDLIB="$root/build/stdlib"
fi
trap - ERR
(cd -- "$caller" && python3 -B "$root/tools/compile_profile.py" "$@")
