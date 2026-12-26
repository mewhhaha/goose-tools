#!/usr/bin/env bash
# Only this launcher handles paths. The sandboxed debugger receives the
# chosen files as length-delimited stdin, never file or environment grants.
set -euo pipefail
host=$1
shift
fail() { printf 'goose-tools debug: %s\n' "$1" >&2; exit 2; }
mode=--module
input=0
if [[ $1 == --open ]]; then
    (( $# >= 2 )) || fail 'expected recording path'
    mode=--trace
    primary=$2
    shift 2
else
    [[ $# -ge 3 && $2 == --input ]] || fail 'expected PROGRAM --input N'
    primary=$1
    input=$3
    shift 3
fi
save=
compare=
while (( $# )); do
    case $1 in
        --save)
            [[ $mode == --module && -z $save && -n ${2-} ]] || fail 'expected one new recording path'
            save=$2
            shift 2 ;;
        --compare)
            [[ -z $compare && -n ${2-} ]] || fail 'expected one comparison module'
            compare=$2
            shift 2 ;;
        *) break ;;
    esac
done
if (( $# > 0 )) && [[ $1 == --* ]]; then
    case $1 in
        --normal|--bench)
            [[ $# -eq 2 && $mode == --module && -z $save && -z $compare ]] ||
                fail 'benchmark requires PROGRAM --input N (--normal | --bench) ITERATIONS'
            ;;
        *) fail 'unrecognized option. See debug --help' ;;
    esac
fi
tmp=
work=
relay=
cleanup() {
    if [[ -n $relay ]]; then
        kill "$relay" 2>/dev/null || true
        wait "$relay" 2>/dev/null || true
    fi
    if [[ -n $work ]]; then rm -rf -- "$work"; fi
    if [[ -n $tmp ]]; then rm -f -- "$tmp"; fi
}
trap cleanup EXIT

# A single source file can be compiled without exposing the source tree to
# goosew. Only a private copy and the bundled standard library are visible.
compile_source() {
    local src=$1 name=${1##*/} dir="${host%/*}" stage
    [[ -f $src ]] || fail 'expected a regular Goose source'
    [[ -x $dir/debug-goosew.elf && -d $dir/debug-stdlib ]] || fail 'run ./build.sh --debug for source support'
    [[ -n $work ]] || work=$(mktemp -d)
    stage=$(mktemp -d "$work/guest.XXXXXXXX")
    head -c 1048577 -- "$src" > "$stage/$name"
    (( $(stat -c %s -- "$stage/$name") <= 1048576 )) || fail 'source exceeds 1 MiB'
    cp -R "$dir/debug-stdlib" "$stage/stdlib"
    (
        cd "$stage"
        "$dir/debug-goosew.elf" --allow-files "$PWD" -- "./$name" --stdlib "$PWD/stdlib" \
            --target wasm-direct -O0 --no-daemon -j 1 --wasm-debug-map -o guest.wasm </dev/null
    )
    module="$stage/guest.wasm"
}
if [[ $mode == --module && $primary == *.goose ]]; then
    compile_source "$primary"
    primary=$module
fi
if [[ $compare == *.goose ]]; then
    compile_source "$compare"
    compare=$module
fi
[[ -f $primary ]] || fail 'expected regular file'
exec 4<"$primary"
size=$(stat -Lc %s /proc/self/fd/4)
if [[ $mode == --module ]]; then
    (( size <= 1048576 )) || fail 'module exceeds 1 MiB'
else
    (( size <= 1085520 )) || fail 'recording exceeds limit'
fi
other=0
exec 5</dev/null
if [[ -n $compare ]]; then
    [[ -s $compare && -f $compare ]] || fail 'expected nonempty comparison module'
    exec 5<"$compare"
    other=$(stat -Lc %s /proc/self/fd/5)
    (( other > 0 && other <= 1048576 )) || fail 'invalid comparison module size'
fi
if [[ -n $save ]]; then
    # Export once. Reopen this exact recording for the interactive session,
    # including when clock and random would differ on a second live run.
    [[ ! -e $save && ! -L $save ]] || fail 'recording already exists'
    umask 077
    tmp=$(mktemp -- "$save.XXXXXXXX")
    "$host" -- --export "$size" "$input" 0 <&4 4<&- 5<&- >"$tmp"
    exec 4<"$tmp"
    size=$(stat -Lc %s /proc/self/fd/4)
    ln -T -- "$tmp" "$save" || fail 'could not create new recording'
    rm -f -- "$tmp"
    tmp=
    mode=--trace
    echo 'Verified recording saved. Keep it private.' >&2
fi
# Do not leave a reader stealing terminal input after quit or an early error.
exec 3< <(
    head -c "$size" <&4
    if (( other )); then head -c "$other" <&5; fi
    if (( $# == 0 )); then exec cat 4<&- 5<&-; fi
)
relay=$!
"$host" -- "$mode" "$size" "$input" "$other" "$@" <&3 3<&- 4<&- 5<&-
