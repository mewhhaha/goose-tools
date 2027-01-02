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
if [[ "$sub" == inspect ]]; then
    script="$root/tools/inspect_tool.py"
else
    script="$root/tools/bloat.py"
fi

if [[ $# -eq 0 ]]; then
    exec python3 -B "$script"
fi

need_aot=1
for arg in "$@"; do
    case "$arg" in
        --) break ;;
        -h|--help) exec python3 -B "$script" "$@" ;;
        --wasm-only)
            if [[ "$sub" == bloat ]]; then
                need_aot=0
            fi
            ;;
    esac
done

# Resolve caller-provided compiler overrides (relative paths or bare PATH commands)
# before changing directory to the repository root.
resolve_override() {
    local val="$1" found
    if [[ "$val" == /* || "$val" == */* ]]; then
        readlink -f -- "$val"
    else
        found=$(command -v -- "$val") || {
            echo "goose-tools: compiler not found on PATH: $val" >&2
            return 2
        }
        readlink -f -- "$found"
    fi
}

if [[ -n "${GOOSEW:-}" ]]; then
    GOOSEW=$(resolve_override "$GOOSEW")
fi
if [[ "$need_aot" -eq 1 && -n "${WTIME_AOT:-}" ]]; then
    WTIME_AOT=$(resolve_override "$WTIME_AOT")
fi

cd -- "$root"
stage=$(mktemp -d)
trap 'rm -rf -- "$stage"' EXIT
source ./toolchain.sh
# Keep compiler diagnostics (including failed checksums) off stdout.
goose_tools_goosew "$stage" cached >&2
export GOOSEW="$(readlink -f -- "$goosew_bin")"
if [[ "$need_aot" -eq 1 ]]; then
    goose_tools_wtime "$stage" cached >&2
    export WTIME_AOT="$(readlink -f -- "$wtime_bin")"
fi
trap - ERR
(cd -- "$caller" && python3 -B "$script" "$@")
