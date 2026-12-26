#!/usr/bin/env bash
# Keep the debug host unprivileged. Send a size-delimited module followed
# by terminal commands on the same pipe. The relay never interprets input.
set -eu
host=$1
exec 4<"$2"
size=$(stat -Lc %s /proc/self/fd/4)
if (( size > 1048576 )); then
    echo 'goose-tools debug: module exceeds 1 MiB' >&2
    exit 2
fi
shift 2
exec 3< <(head -c "$size" <&4 && exec cat 4<&-)
relay=$!
# quit or an early error must not leave a reader stealing terminal input.
trap 'kill "$relay" 2>/dev/null || true; wait "$relay" 2>/dev/null || true' EXIT
"$host" -- --interactive "$size" "$@" <&3 3<&- 4<&-
