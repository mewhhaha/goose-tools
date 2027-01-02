#!/usr/bin/env bash
# Resolve the same pinned compiler pair as the build, without downloads.
# Preserves caller's $PWD so relative source paths work as expected.
set -eEuo pipefail
trap 'exit 2' ERR

sub=${1-}
case "$sub" in
    inspect|bloat) shift ;;
    *) echo "goose-tools: unknown tool '${sub}'" >&2; exit 2 ;;
esac

caller=$PWD
root=$(cd -- "$(dirname -- "$0")/.." && pwd)
script="$root/tools/${sub}.py"

if [[ $# -eq 0 ]]; then
    exec python3 -B "$script"
fi
for arg in "$@"; do
    case "$arg" in
        --) break ;;
        -h|--help) exec python3 -B "$script" "$@" ;;
    esac
done

# Resolve caller-provided relative compiler overrides before changing directory.
if [[ -n "${GOOSEW:-}" && "$GOOSEW" != /* && "$GOOSEW" == */* ]]; then
    GOOSEW=$(readlink -f -- "$GOOSEW")
fi
if [[ -n "${WTIME_AOT:-}" && "$WTIME_AOT" != /* && "$WTIME_AOT" == */* ]]; then
    WTIME_AOT=$(readlink -f -- "$WTIME_AOT")
fi

cd -- "$root"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
source ./toolchain.sh
# Keep compiler diagnostics (including failed checksums) off stdout.
goose_tools_compilers "$stage" cached >&2
export GOOSEW="$(readlink -f -- "$goosew_bin")"
export WTIME_AOT="$(readlink -f -- "$wtime_bin")"
trap - ERR
(cd -- "$caller" && python3 -B "$script" "$@")
