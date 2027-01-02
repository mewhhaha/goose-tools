#!/usr/bin/env bash
# Resolve the same compiler pair as the build, without downloads, and run
# tools/reduce.py keeping caller paths relative to the caller's $PWD.
set -eEuo pipefail
trap 'exit 2' ERR
caller=$PWD
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
case "${1-}" in
    ""|-h|--help) exec python3 -B "$root/tools/reduce.py" "$@" ;;
esac
cd -- "$root"
if [[ ! -x build/goose-tools.elf ]]; then
    echo "Run ./build.sh first." >&2
    exit 2
fi

require_compilers=0
try_compilers=0
has_diff_compiler=0
has_run=0
for arg in "$@"; do
    case "$arg" in
        --crash|--diff-opt) require_compilers=1 ;;
        --diff-compiler) has_diff_compiler=1; try_compilers=1 ;;
        --run) has_run=1 ;;
        *GOOSEW*|*WTIME_AOT*) try_compilers=1 ;;
    esac
done
if [[ "$has_diff_compiler" == 1 && "$has_run" == 1 ]]; then
    require_compilers=1
fi

stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
source ./toolchain.sh
if [[ "$require_compilers" == 1 ]]; then
    goose_tools_compilers "$stage" cached >&2
    export GOOSEW="$goosew_bin" WTIME_AOT="$wtime_bin"
elif [[ "$try_compilers" == 1 && ( -z "${GOOSEW:-}" || -z "${WTIME_AOT:-}" ) ]]; then
    if goose_tools_compilers "$stage" cached >/dev/null 2>&1; then
        export GOOSEW="$goosew_bin" WTIME_AOT="$wtime_bin"
    fi
fi

export GOOSE_TOOLS_BIN="$root/bin/goose-tools"
trap - ERR
(cd -- "$caller" && python3 -B "$root/tools/reduce.py" "$@")
