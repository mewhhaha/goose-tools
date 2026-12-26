#!/usr/bin/env bash
# Puts the compiler front end the language server checks programs with in
# src/frontend: goosew's own, from a pinned goose-to-wasm commit, with its file
# reads going through the editor's open documents. `git fetch` of a commit ID
# verifies the content. GOOSE_TO_WASM may name a local clone to fetch from.
set -euo pipefail
cd "$(dirname "$0")"
commit=b0e6b357c0112e6e356904abab2295bc59dfce98    # v2026.6-29
modules=(model lexer parser expansion_bind sources parallel watch thread_plan cache checker
         checker_validation checker_operations checker_lifetimes checker_rendering)
stamp="$commit $(sha256sum frontend.sh | cut -d' ' -f1)"
if [[ -f src/frontend/STAMP && "$(cat src/frontend/STAMP)" == "$stamp" ]]; then exit 0; fi

mkdir -p build
work=$(mktemp -d build/frontend.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
git init -q "$work"
git -C "$work" remote add origin "${GOOSE_TO_WASM:-https://github.com/mewhhaha/goose-to-wasm}"
# The pinned tree includes large compiler fixtures. Only the files below
# participate in checking, so let Git fetch their blobs on demand.
git -C "$work" fetch -q --depth 1 --filter=blob:none origin "$commit"
files=(/LICENSE)
for m in "${modules[@]}"; do files+=("/selfhost/$m.goose"); done
git -C "$work" sparse-checkout set --no-cone "${files[@]}"
git -C "$work" checkout -q --detach "$commit"

imports=""
for m in "${modules[@]}"; do imports+="s/^import $m;/import frontend.$m;/;"; done
mkdir "$work/out"
for m in "${modules[@]}"; do sed "$imports" "$work/selfhost/$m.goose" >"$work/out/$m.goose"; done

# Where it looks at the file system. (The rest of its file reads are for a
# parallel parse or its build cache, which the server leaves off.)
edit() {
    if [[ $(grep -cF "$2" "$1") != 1 ]]; then echo "frontend.sh: $1 has changed: $2" >&2; exit 1; fi
    python3 - "$@" <<'PY'
import sys
path, old, new = sys.argv[1:]
text = open(path, encoding="utf-8").read()
open(path, "w", encoding="utf-8").write(text.replace(old, new))
PY
}
edit "$work/out/watch.goose" "let ok = read_file(path, bytes);" "let ok = overlay_read(path, bytes);"
edit "$work/out/watch.goose" "let ok = if directory { is_dir(path) } else { file_exists(path) };" "let ok = if directory { overlay_is_dir(path) } else { overlay_exists(path) };"
edit "$work/out/sources.goose" "else { source_directory(root, package_root); }" "else { overlay_package_root(root, package_root); }"
# With two programs in one process the lifetime checker no longer sees that
# these two calls leave the table on the left alone, so they go first.
edit "$work/out/checker_rendering.goose" "p.nodes[destination].type_id = render_output_type(p) as i32;" \
    "let output_type = render_output_type(p) as i32; p.nodes[destination].type_id = output_type;"
edit "$work/out/checker_rendering.goose" "p.nodes[descriptor].right = operation_type(p, render_reference(p, type_id), token) as i32;" \
    "let described = operation_type(p, render_reference(p, type_id), token) as i32; p.nodes[descriptor].right = described;"
# A reference to something with an error has no type. As a reference to no type
# it ends the checker where a loop or an assignment looks through it.
edit "$work/out/checker.goose" "result = check_type(p, TY_REF, base_ty, 0, -1, rflags);" \
    "result = if base_ty < 0 { -1 } else { check_type(p, TY_REF, base_ty, 0, -1, rflags) };"
# Resolving a qualified name can fail while a user edits a signature.
# Propagate that error before interning a reference with an invalid pointee.
edit "$work/out/checker.goose" "        check_defer_pointee(p, c, element, n_tok);" \
    "        if element < 0 { return -1; } check_defer_pointee(p, c, element, n_tok);"
# Do not synthesize equality on an unresolved record. The helper looks up
# the type of every field to decide between value and reference equality.
edit "$work/out/checker.goose" 'return check_lower_operation(p, c, node, left, right, op_result, T_EQ);' \
    'if p.diagnostics.len > 0 && p.types[op_result].kind == TY_STRUCT {
                var field = p.types[op_result].first;
                while field >= 0 {
                    if p.nodes[field].type_id < 0 && (p.nodes[field].flags & F_PAD) == 0 { return -1; }
                    field = p.nodes[field].next;
                }
            }
            return check_lower_operation(p, c, node, left, right, op_result, T_EQ);'
cp "$work/LICENSE" "$work/out/LICENSE"
echo "$stamp" >"$work/out/STAMP"
rm -rf src/frontend
mv "$work/out" src/frontend
