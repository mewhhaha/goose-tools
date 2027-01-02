// Opt-in advice for bounds-check elimination, checkfree blockers,
// fixed-size value parameters, struct alignment padding, and variable-layout elements.
import performance.flow;

// Mirror checker_validation's size classification without mutating Program.
// 0 = fixed-size, 1 = variable-size (class 1), 2 = growable (class 2).
recursive fn perf_size_class(
    p: const Program&,
    type_id: i64,
    depth: i64 = 0
) -> i64 {
    if type_id < 0 || type_id >= p.types.len || depth > 64 { return 0; }
    let t: const Type& = p.types[type_id];
    if t.kind == TY_ENUM && (t.flags & F_VARIABLE_MODE) == 0 { return 0; }
    if t.storage == 1 || t.kind == TY_REF && t.length_storage == 0 { return 1; }
    if t.kind == TY_ARRAY {
        if t.array_kind == A_GROW || t.array_kind == A_GROWSHRINK { return 2; }
        if t.array_kind == A_VAR || t.array_kind == A_LIMITED && t.count < 0 { return 1; }
        return perf_size_class(p, t.element, depth + 1);
    }
    var result = 0;
    if t.kind == TY_ENUM { result = 1; }
    if t.kind == TY_STRUCT || t.kind == TY_ENUM {
        var field = t.first;
        while field >= 0 {
            let fn_node: const Node& = p.nodes[field];
            if (fn_node.flags & F_PAD) == 0 {
                let sc = perf_size_class(p, fn_node.type_id, depth + 1);
                if sc > result { result = sc; }
            }
            field = fn_node.next;
        }
    }
    return result;
}

fn perf_align_up(value: i64, align: i64) -> i64 {
    if align <= 1 { return value; }
    return (value + align - 1) / align * align;
}

// Match check_layout_fields's natural alignment rule (checker.goose:2661-2664),
// extended recursively for fixed arrays and nested fixed structs.
recursive fn perf_field_align(
    p: const Program&,
    type_id: i64,
    depth: i64 = 0
) -> i64 {
    if type_id < 0 || type_id >= p.types.len || depth > 32 { return 1; }
    let t: const Type& = p.types[type_id];
    if t.kind == TY_BOOL { return 1; }
    if (t.kind == TY_INT || t.kind == TY_FLOAT) && t.storage == 0 {
        if t.size > 8 { return 8; }
        if t.size < 1 { return 1; }
        return t.size;
    }
    if t.kind == TY_REF {
        if t.length_storage > 0 { return t.length_storage; }
        return p.pointer_bytes;
    }
    if t.kind == TY_SLICE || t.kind == TY_FN { return p.pointer_bytes; }
    if t.kind == TY_ARRAY && t.array_kind == A_FIXED {
        return perf_field_align(p, t.element, depth + 1);
    }
    if t.kind == TY_STRUCT {
        var best = 1;
        var field = t.first;
        while field >= 0 {
            let f: const Node& = p.nodes[field];
            if (f.flags & F_PAD) == 0 {
                let a = perf_field_align(p, f.type_id, depth + 1);
                if a > best { best = a; }
            }
            field = f.next;
        }
        return best;
    }
    return 1;
}

// Scope test: true when sym is declared inside loop_id (header bindings or body).
fn perf_is_declared_inside(
    p: const Program&,
    scopes: const Scopes&,
    loop_id: i64,
    sym: i64
) -> bool {
    if sym < 0 || sym >= p.symbols.len || loop_id < 0 { return false; }
    let s: const Symbol& = p.symbols[sym];
    if (s.flags & (S_PARAMETER | S_GLOBAL)) != 0 { return false; }
    let loop_node: const Node& = p.nodes[loop_id];
    if loop_node.kind == N_FOR {
        var b = loop_node.first;
        while b >= 0 {
            if p.nodes[b].symbol == sym { return true; }
            b = p.nodes[b].next;
        }
    }
    let body_scope = if loop_node.right >= 0 { p.nodes[loop_node.right].scope } else { -1 };
    let for_scope = if loop_node.kind == N_FOR &&
        loop_node.first >= 0 &&
        p.nodes[loop_node.first].symbol >= 0 {
        p.symbols[p.nodes[loop_node.first].symbol].scope
    } else { -1 };
    var sc: i64 = s.scope;
    for step in 128 {
        if sc < 0 || sc >= scopes.parents.len { break; }
        if body_scope >= 0 && sc == body_scope { return true; }
        if for_scope >= 0 && sc == for_scope { return true; }
        sc = scopes.parents[sc];
    }
    return false;
}

fn perf_root_symbol(p: const Program&, id: i64) -> i64 {
    var at = id;
    for step in 32 {
        if at < 0 { return -1; }
        let n: const Node& = p.nodes[at];
        if n.kind == N_NAME { return n.symbol; }
        if n.kind == N_MEMBER ||
            n.kind == N_INDEX ||
            n.kind == N_SLICE ||
            n.kind == N_UNARY &&
            (n.integer == T_MUL || n.integer == T_BITAND) {
            at = n.left;
            continue;
        }
        return -1;
    }
    return -1;
}

fn perf_push_all_children(p: const Program&, id: i64, stack: i64[>..]&) {
    let n: const Node& = p.nodes[id];
    if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE { return; }
    if n.left >= 0 { stack.push(n.left); }
    if n.right >= 0 { stack.push(n.right); }
    if n.third >= 0 { stack.push(n.third); }
    var child = n.first;
    while child >= 0 {
        stack.push(child);
        child = p.nodes[child].next;
    }
}

// Conservative scan: true if sym can be modified directly inside root_id.
fn perf_mutated_in(p: const Program&, root_id: i64, sym: i64) -> bool {
    if root_id < 0 || sym < 0 { return false; }
    var stack: i64[>..] = [root_id];
    var steps = 0;
    while stack.len > 0 && steps < 4096 {
        steps++;
        let id = stack.pop();
        if id < 0 { continue; }
        let n: const Node& = p.nodes[id];
        if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE {
            var cap = node_captures(p, id);
            while cap >= 0 {
                if p.nodes[cap].symbol == sym { return true; }
                cap = p.nodes[cap].next;
            }
            continue;
        }
        if n.kind == N_ASSIGN {
            if perf_root_symbol(p, n.left) == sym { return true; }
        } else if n.kind == N_MULTI_ASSIGN {
            var a = n.left;
            while a >= 0 {
                if perf_root_symbol(p, a) == sym { return true; }
                a = p.nodes[a].next;
            }
        } else if n.kind == N_UNARY {
            if (n.integer == T_INC || n.integer == T_DEC) &&
                perf_root_symbol(p, n.left) == sym { return true; }
            if n.integer == T_BITAND &&
                n.type_id >= 0 &&
                p.types[n.type_id].kind == TY_REF &&
                (p.types[n.type_id].flags & TF_CONST) == 0 &&
                perf_root_symbol(p, n.left) == sym { return true; }
        } else if n.kind == N_CALL && n.symbol >= 0 {
            let callee: const Symbol& = p.symbols[n.symbol];
            if (callee.flags & S_BUILTIN) != 0 {
                let bi = callee.index;
                if (bi == 2 ||
                    bi == 24 ||
                    bi == 25 ||
                    bi == 26 ||
                    bi == 27 ||
                    bi == 28 ||
                    bi == 29 ||
                    bi == 40 ||
                    bi == 41 ||
                    bi == 42) &&
                    perf_root_symbol(p, n.first) == sym { return true; }
            } else if (callee.flags & S_FUNCTION) != 0 && callee.node >= 0 {
                var arg = n.first;
                var formal = p.nodes[callee.node].first;
                while arg >= 0 && formal >= 0 {
                    let ft = p.nodes[formal].type_id;
                    if ft >= 0 {
                        let fty: const Type& = p.types[ft];
                        if (fty.kind == TY_REF || fty.kind == TY_SLICE) &&
                            (fty.flags & TF_CONST) == 0 &&
                            perf_root_symbol(p, arg) == sym { return true; }
                    }
                    arg = p.nodes[arg].next;
                    formal = p.nodes[formal].next;
                }
            }
        }
        perf_push_all_children(p, id, stack);
    }
    return steps >= 4096;
}

// True if sym is a mutable global, a non-const ref/slice, or has any mutable
// reference/slice alias created in owner (e.g. `let a .= sym;` or `&sym`).
fn perf_sym_exposed_in_fn(p: const Program&, owner: i64, sym: i64) -> bool {
    if sym < 0 || sym >= p.symbols.len { return true; }
    let s: const Symbol& = p.symbols[sym];
    if (s.flags & (S_GLOBAL | S_MUTABLE)) == (S_GLOBAL | S_MUTABLE) { return true; }
    if s.type_id >= 0 {
        let st: const Type& = p.types[s.type_id];
        if (st.kind == TY_REF || st.kind == TY_SLICE) && (st.flags & TF_CONST) == 0 {
            return true;
        }
    }
    if owner < 0 || p.nodes[owner].right < 0 { return false; }
    var stack: i64[>..] = [p.nodes[owner].right];
    var steps = 0;
    while stack.len > 0 && steps < 4096 {
        steps++;
        let id = stack.pop();
        if id < 0 { continue; }
        let n: const Node& = p.nodes[id];
        if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE {
            var cap = node_captures(p, id);
            while cap >= 0 {
                if p.nodes[cap].symbol == sym { return true; }
                cap = p.nodes[cap].next;
            }
            continue;
        }
        if n.kind == N_VARIABLE && n.right >= 0 {
            let is_mut_ref = n.type_id >= 0 &&
                (p.types[n.type_id].kind == TY_REF || p.types[n.type_id].kind == TY_SLICE) &&
                (p.types[n.type_id].flags & TF_CONST) == 0;
            if (is_mut_ref || (n.flags & F_REFERENCE) != 0) &&
                perf_root_symbol(p, n.right) == sym { return true; }
        } else if n.kind == N_ASSIGN && n.integer == T_DOTASSIGN {
            if perf_root_symbol(p, n.right) == sym { return true; }
        } else if n.kind == N_UNARY && n.integer == T_BITAND {
            let is_mut_ref = n.type_id < 0 ||
                p.types[n.type_id].kind == TY_REF &&
                (p.types[n.type_id].flags & TF_CONST) == 0;
            if is_mut_ref && perf_root_symbol(p, n.left) == sym { return true; }
        }
        perf_push_all_children(p, id, stack);
    }
    return steps >= 4096;
}

// Conservative check: true if root_id performs any write through a reference/slice,
// mutates a global (including via array builtins like pop/clear/resize), or calls
// any function that may do so.
fn perf_has_indirect_write(
    p: const Program&,
    scopes: const Scopes&,
    root_id: i64
) -> bool {
    if root_id < 0 { return false; }
    var stack: i64[>..] = [root_id];
    var steps = 0;
    while stack.len > 0 && steps < 4096 {
        steps++;
        let id = stack.pop();
        if id < 0 { continue; }
        let n: const Node& = p.nodes[id];
        if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE { continue; }
        if n.kind == N_ASSIGN && n.left >= 0 {
            let root = perf_root_symbol(p, n.left);
            if root >= 0 {
                let s: const Symbol& = p.symbols[root];
                if (s.flags & S_GLOBAL) != 0 { return true; }
                if s.type_id >= 0 {
                    let rt: const Type& = p.types[s.type_id];
                    if rt.kind == TY_REF || rt.kind == TY_SLICE { return true; }
                }
            } else {
                return true;
            }
        } else if n.kind == N_MULTI_ASSIGN {
            var a = n.left;
            while a >= 0 {
                let root = perf_root_symbol(p, a);
                if root < 0 { return true; }
                let s: const Symbol& = p.symbols[root];
                if (s.flags & S_GLOBAL) != 0 { return true; }
                if s.type_id >= 0 {
                    let rt: const Type& = p.types[s.type_id];
                    if rt.kind == TY_REF || rt.kind == TY_SLICE { return true; }
                }
                a = p.nodes[a].next;
            }
        } else if n.kind == N_UNARY && (n.integer == T_INC || n.integer == T_DEC) {
            let root = perf_root_symbol(p, n.left);
            if root >= 0 {
                let s: const Symbol& = p.symbols[root];
                if (s.flags & S_GLOBAL) != 0 { return true; }
                if s.type_id >= 0 && p.types[s.type_id].kind == TY_REF { return true; }
            } else {
                return true;
            }
        } else if n.kind == N_CALL {
            if n.symbol < 0 { return true; }
            let callee: const Symbol& = p.symbols[n.symbol];
            if (callee.flags & S_BUILTIN) != 0 {
                let bi = callee.index;
                if bi == 2 ||
                    bi == 24 ||
                    bi == 25 ||
                    bi == 26 ||
                    bi == 27 ||
                    bi == 28 ||
                    bi == 29 ||
                    bi == 40 ||
                    bi == 41 ||
                    bi == 42 {
                    let root = perf_root_symbol(p, n.first);
                    if root < 0 { return true; }
                    let s: const Symbol& = p.symbols[root];
                    if (s.flags & S_GLOBAL) != 0 { return true; }
                    if s.type_id >= 0 {
                        let rt: const Type& = p.types[s.type_id];
                        if rt.kind == TY_REF || rt.kind == TY_SLICE { return true; }
                    }
                } else if bi != 21 &&
                    bi != 22 &&
                    bi != 36 &&
                    bi != 37 &&
                    bi != 0 &&
                    bi != 1 {
                    return true;
                }
            } else if (callee.flags & S_FUNCTION) != 0 && callee.node >= 0 {
                if callee.node >= scopes.effects.len || scopes.effects[callee.node] {
                    return true;
                }
                let fn_node: const Node& = p.nodes[callee.node];
                if (fn_node.flags & F_EXTERN) != 0 || fn_node.right < 0 { return true; }
                // checker.effects does not record array builtin mutations (pop/clear/resize)
                // on globals or refs, so inspect the callee body inline within our step budget.
                stack.push(fn_node.right);
            } else {
                return true;
            }
        }
        perf_push_all_children(p, id, stack);
    }
    return steps >= 4096;
}

fn perf_sym_invariant_in_loop(
    p: const Program&,
    scopes: const Scopes&,
    owner: i64,
    loop_id: i64,
    sym: i64
) -> bool {
    if sym < 0 || sym >= p.symbols.len { return false; }
    if perf_is_declared_inside(p, scopes, loop_id, sym) { return false; }
    let ln: const Node& = p.nodes[loop_id];
    if perf_mutated_in(p, ln.right, sym) { return false; }
    if ln.kind == N_WHILE && perf_mutated_in(p, ln.left, sym) { return false; }
    if perf_sym_exposed_in_fn(p, owner, sym) {
        if perf_has_indirect_write(p, scopes, ln.right) { return false; }
        if ln.kind == N_WHILE && perf_has_indirect_write(p, scopes, ln.left) {
            return false;
        }
    }
    return true;
}

recursive fn perf_loop_invariant_scalar(
    p: const Program&,
    scopes: const Scopes&,
    owner: i64,
    loop_id: i64,
    expr_id: i64,
    depth: i64 = 0
) -> bool {
    if expr_id < 0 || depth > 16 { return false; }
    let n: const Node& = p.nodes[expr_id];
    if (n.flags & F_DISPATCH) != 0 { return false; }
    if (n.flags & F_SYNTHETIC) != 0 {
        if n.kind == N_UNARY && n.integer == T_MUL {
            return perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.left, depth + 1);
        }
        return false;
    }
    if n.kind == N_INTEGER || n.kind == N_BOOL || n.kind == N_FLOAT { return true; }
    if n.kind == N_NAME {
        return perf_sym_invariant_in_loop(p, scopes, owner, loop_id, n.symbol);
    }
    if n.kind == N_MEMBER {
        return perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.left, depth + 1);
    }
    if n.kind == N_CALL && perf_builtin(p, expr_id, 21) {
        return perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.first, depth + 1);
    }
    if n.kind == N_UNARY &&
        (n.integer == T_MINUS ||
            n.integer == T_BITNOT ||
            n.integer == T_NOT ||
            n.integer == T_MUL) {
        return perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.left, depth + 1);
    }
    if n.kind == N_CAST {
        return perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.left, depth + 1);
    }
    if n.kind == N_BINARY {
        return perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.left, depth + 1) &&
            perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.right, depth + 1);
    }
    return false;
}

recursive fn perf_loop_invariant_slice(
    p: const Program&,
    scopes: const Scopes&,
    owner: i64,
    loop_id: i64,
    expr_id: i64,
    depth: i64 = 0
) -> bool {
    if expr_id < 0 || depth > 8 { return false; }
    let n: const Node& = p.nodes[expr_id];
    if (n.flags & F_DISPATCH) != 0 { return false; }
    if (n.flags & F_SYNTHETIC) != 0 {
        if n.kind == N_UNARY && (n.integer == T_MUL || n.integer == T_BITAND) {
            return perf_loop_invariant_slice(p, scopes, owner, loop_id, n.left, depth + 1);
        }
        return false;
    }
    if n.kind == N_STRING { return true; }
    if n.kind == N_NAME {
        return perf_sym_invariant_in_loop(p, scopes, owner, loop_id, n.symbol);
    }
    if n.kind == N_MEMBER {
        return perf_loop_invariant_slice(p, scopes, owner, loop_id, n.left, depth + 1);
    }
    if n.kind == N_SLICE {
        if !perf_loop_invariant_slice(p, scopes, owner, loop_id, n.left, depth + 1) {
            return false;
        }
        if n.right >= 0 &&
            !perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.right, depth + 1) {
            return false;
        }
        if n.third >= 0 &&
            !perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.third, depth + 1) {
            return false;
        }
        return true;
    }
    return false;
}

// --- Category 2: Layout & copies ---

fn perf_mark_abi_types(p: const Program&, abi_types: bool[>..]&) {
    abi_types.resize(p.types.len, false);
    var work: i64[>..] = [];
    for &n in p.nodes {
        if n.kind != N_FUNCTION ||
            (n.flags & (F_EXTERN | F_EXPORT)) == 0 { continue; }
        var param = n.first;
        while param >= 0 {
            let tid = p.nodes[param].type_id;
            if tid >= 0 && tid < abi_types.len && !abi_types[tid] {
                abi_types[tid] = true;
                work.push(tid);
            }
            param = p.nodes[param].next;
        }
        var res = n.left;
        while res >= 0 {
            let tid = p.nodes[res].type_id;
            if tid >= 0 && tid < abi_types.len && !abi_types[tid] {
                abi_types[tid] = true;
                work.push(tid);
            }
            res = p.nodes[res].next;
        }
    }
    while work.len > 0 {
        let tid = work.pop();
        let t: const Type& = p.types[tid];
        if (t.kind == TY_REF || t.kind == TY_SLICE || t.kind == TY_ARRAY) &&
            t.element >= 0 &&
            t.element < abi_types.len &&
            !abi_types[t.element] {
            abi_types[t.element] = true;
            work.push(t.element);
        } else if t.kind == TY_STRUCT || t.kind == TY_ENUM {
            var field = t.first;
            while field >= 0 {
                let ft = p.nodes[field].type_id;
                if ft >= 0 && ft < abi_types.len && !abi_types[ft] {
                    abi_types[ft] = true;
                    work.push(ft);
                }
                field = p.nodes[field].next;
            }
        }
    }
}

fn perf_collect_live_types(
    p: const Program&,
    walked: const bool[:],
    live_types: bool[>..]&,
    elem_types: bool[>..]&
) {
    live_types.resize(p.types.len, false);
    elem_types.resize(p.types.len, false);
    var work: i64[>..] = [];
    for &n, id in p.nodes {
        if (n.flags & F_CHECKED) == 0 || n.type_id < 0 { continue; }
        let live = p.entry < 0 ||
            walked[id] ||
            n.kind == N_VARIABLE &&
            n.symbol >= 0 &&
            (p.symbols[n.symbol].flags & S_GLOBAL) != 0;
        if !live { continue; }
        if n.token >= 0 && p.sources[p.tokens[n.token].source].library { continue; }
        let tid = n.type_id;
        if tid < live_types.len && !live_types[tid] {
            live_types[tid] = true;
            work.push(tid);
        }
    }
    while work.len > 0 {
        let tid = work.pop();
        let t: const Type& = p.types[tid];
        if t.kind == TY_ARRAY || t.kind == TY_SLICE {
            if t.element >= 0 && t.element < elem_types.len {
                elem_types[t.element] = true;
            }
        }
        if (t.kind == TY_REF || t.kind == TY_SLICE || t.kind == TY_ARRAY) &&
            t.element >= 0 &&
            t.element < live_types.len &&
            !live_types[t.element] {
            live_types[t.element] = true;
            work.push(t.element);
        } else if t.kind == TY_STRUCT || t.kind == TY_ENUM {
            var field = t.first;
            while field >= 0 {
                let ft = p.nodes[field].type_id;
                if ft >= 0 && ft < live_types.len && !live_types[ft] {
                    live_types[ft] = true;
                    work.push(ft);
                }
                field = p.nodes[field].next;
            }
        }
    }
}

fn perf_struct_layout_checks(
    p: const Program&,
    walked: const bool[:],
    rows: LintRow[>..]&
) {
    var abi_types: bool[>..] = [];
    perf_mark_abi_types(p, abi_types);
    var live_types: bool[>..] = [];
    var elem_types: bool[>..] = [];
    perf_collect_live_types(p, walked, live_types, elem_types);
    var seen_pad: bool[>..] = [];
    seen_pad.resize(p.tokens.len, false);
    var seen_var: bool[>..] = [];
    seen_var.resize(p.tokens.len, false);

    for &t, tid in p.types {
        if t.kind != TY_STRUCT || !live_types[tid] { continue; }
        let decl = t.declaration;
        if decl < 0 || decl >= p.nodes.len { continue; }
        let dn: const Node& = p.nodes[decl];
        if dn.kind != N_STRUCT ||
            dn.token < 0 ||
            dn.third >= 0 ||
            node_origin(p, decl) >= 0 ||
            (dn.flags & (F_CHECKED | F_ROOT | F_CORO | F_SYNTHETIC)) != F_CHECKED ||
            p.sources[p.tokens[dn.token].source].library { continue; }

        let sc = perf_size_class(p, tid);
        // Rule: variable-layout-field
        if sc > 0 && elem_types[tid] && !seen_var[dn.token] {
            var offender = -1;
            var fld = dn.first;
            while fld >= 0 {
                let fn_node: const Node& = p.nodes[fld];
                if (fn_node.flags & F_PAD) == 0 && perf_size_class(p, fn_node.type_id) > 0 {
                    offender = fld;
                    break;
                }
                fld = fn_node.next;
            }
            if offender >= 0 && p.nodes[offender].token >= 0 {
                seen_var[dn.token] = true;
                perf_note(
                    p,
                    rows,
                    dn.token,
                    "variable-layout-field",
                    "This struct has a variable-size field and is stored as an array or slice element, preventing constant-time indexing and pop. Consider a fixed-size representation or moving variable data to a flat buffer."
                );
                rows[rows.len - 1].evidence = PerfEvidence {
                    token: p.nodes[offender].token,
                    fact: "variable-size field makes array or slice elements non-indexable"
                };
            }
            continue;
        }

        // Rule: struct-padding-hole
        // Goose structs are packed: padding only enters layout through explicit
        // `pad` / `pad N` fields (F_PAD). Only flag structs where alignment
        // padding actually increases p.types[tid].size and reordering fields by
        // descending natural alignment strictly reduces the real Goose size.
        if sc != 0 || abi_types[tid] || seen_pad[dn.token] || t.size <= 0 { continue; }
        var aligns: i64[>..] = [];
        var sizes: i64[>..] = [];
        var invalid = false;
        var max_align = 1;
        var pad_bytes = 0;
        var non_pad_sum = 0;
        var first_pad = -1;
        var last_is_pad = false;
        var fld = dn.first;
        while fld >= 0 {
            let fn_node: const Node& = p.nodes[fld];
            if (fn_node.flags & F_PAD) != 0 {
                let pb = node_layout_aux(p, fld, fn_node.aux);
                if pb > 0 {
                    pad_bytes += pb;
                    if first_pad < 0 { first_pad = fld; }
                }
                last_is_pad = true;
            } else {
                if fn_node.type_id < 0 || p.types[fn_node.type_id].size <= 0 {
                    invalid = true;
                    break;
                }
                let fa = perf_field_align(p, fn_node.type_id);
                let fs = p.types[fn_node.type_id].size;
                if fa > max_align { max_align = fa; }
                non_pad_sum += fs;
                aligns.push(fa);
                sizes.push(fs);
                last_is_pad = false;
            }
            fld = fn_node.next;
        }
        if invalid ||
            pad_bytes <= 0 ||
            t.size <= non_pad_sum ||
            aligns.len < 2 ||
            first_pad < 0 {
            continue;
        }
        // Verify every positive pad field is alignment padding (auto `pad` or exact
        // alignment gap to the following field / trailing max_align), skipping
        // opaque fixed wire-format spacers.
        var all_align_pad = true;
        var off = 0;
        fld = dn.first;
        while fld >= 0 {
            let fn_node: const Node& = p.nodes[fld];
            if (fn_node.flags & F_PAD) != 0 {
                let pb = node_layout_aux(p, fld, fn_node.aux);
                if pb > 0 && (fn_node.flags & F_DEFAULT) == 0 {
                    var nxt = fn_node.next;
                    while nxt >= 0 && (p.nodes[nxt].flags & F_PAD) != 0 {
                        nxt = p.nodes[nxt].next;
                    }
                    let target_align = if nxt >= 0 {
                        perf_field_align(p, p.nodes[nxt].type_id)
                    } else { max_align };
                    let expected = perf_align_up(off, target_align) - off;
                    if pb != expected {
                        all_align_pad = false;
                        break;
                    }
                }
                off += pb;
            } else {
                off += p.types[fn_node.type_id].size;
            }
            fld = fn_node.next;
        }
        if !all_align_pad { continue; }
        // Sort non-pad fields descending by natural alignment.
        for i in 1..aligns.len {
            let ka = aligns[i];
            let ks = sizes[i];
            var j = i;
            while j > 0 && aligns[j - 1] < ka {
                aligns[j] = aligns[j - 1];
                sizes[j] = sizes[j - 1];
                j -= 1;
            }
            aligns[j] = ka;
            sizes[j] = ks;
        }
        var sorted_off = 0;
        for i in aligns.len {
            sorted_off = perf_align_up(sorted_off, aligns[i]) + sizes[i];
        }
        let sorted_total = if last_is_pad {
            perf_align_up(sorted_off, max_align)
        } else { sorted_off };
        if sorted_total < t.size && p.nodes[first_pad].token >= 0 {
            seen_pad[dn.token] = true;
            perf_note(
                p,
                rows,
                dn.token,
                "struct-padding-hole",
                "Explicit alignment padding inflates this struct's packed size. Grouping fields by descending natural alignment reduces padding bytes and shrinks the struct's real size."
            );
            rows[rows.len - 1].evidence = PerfEvidence {
                token: p.nodes[first_pad].token,
                fact: "alignment padding can be reduced by grouping fields by descending alignment"
            };
        }
    }
}

fn perf_param_readonly_and_used(p: const Program&, body: i64, sym: i64) -> bool {
    if body < 0 || sym < 0 { return false; }
    var reads = 0;
    var stack: i64[>..] = [body];
    var steps = 0;
    while stack.len > 0 && steps < 4096 {
        steps++;
        let id = stack.pop();
        if id < 0 { continue; }
        let n: const Node& = p.nodes[id];
        if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE {
            var cap = node_captures(p, id);
            while cap >= 0 {
                if p.nodes[cap].symbol == sym { return false; }
                cap = p.nodes[cap].next;
            }
            continue;
        }
        if n.kind == N_NAME && n.symbol == sym {
            reads++;
        } else if n.kind == N_RETURN {
            var r = n.first;
            while r >= 0 {
                let rn = perf_unwrap(p, r);
                if rn >= 0 && p.nodes[rn].kind == N_NAME && p.nodes[rn].symbol == sym {
                    return false;
                }
                r = p.nodes[r].next;
            }
        } else if n.kind == N_ASSIGN {
            if perf_root_symbol(p, n.left) == sym { return false; }
        } else if n.kind == N_MULTI_ASSIGN {
            var a = n.left;
            while a >= 0 {
                if perf_root_symbol(p, a) == sym { return false; }
                a = p.nodes[a].next;
            }
        } else if n.kind == N_UNARY {
            if (n.integer == T_INC || n.integer == T_DEC) &&
                perf_root_symbol(p, n.left) == sym { return false; }
            if n.integer == T_BITAND &&
                n.type_id >= 0 &&
                p.types[n.type_id].kind == TY_REF &&
                (p.types[n.type_id].flags & TF_CONST) == 0 &&
                perf_root_symbol(p, n.left) == sym { return false; }
        } else if n.kind == N_CALL && n.symbol >= 0 {
            let callee: const Symbol& = p.symbols[n.symbol];
            if (callee.flags & S_BUILTIN) != 0 {
                let bi = callee.index;
                if (bi == 2 ||
                    bi == 24 ||
                    bi == 25 ||
                    bi == 26 ||
                    bi == 27 ||
                    bi == 28 ||
                    bi == 29 ||
                    bi == 40 ||
                    bi == 41 ||
                    bi == 42) &&
                    perf_root_symbol(p, n.first) == sym { return false; }
            } else if (callee.flags & S_FUNCTION) != 0 && callee.node >= 0 {
                var arg = n.first;
                var formal = p.nodes[callee.node].first;
                while arg >= 0 && formal >= 0 {
                    let ft = p.nodes[formal].type_id;
                    if ft >= 0 {
                        let fty: const Type& = p.types[ft];
                        if (fty.kind == TY_REF || fty.kind == TY_SLICE) &&
                            (fty.flags & TF_CONST) == 0 &&
                            perf_root_symbol(p, arg) == sym { return false; }
                    }
                    arg = p.nodes[arg].next;
                    formal = p.nodes[formal].next;
                }
            }
        }
        perf_push_all_children(p, id, stack);
    }
    return steps < 4096 && reads > 0;
}

fn perf_large_value_params(
    p: const Program&,
    owner: i64,
    seen_param: bool[>..]&,
    rows: LintRow[>..]&
) {
    let f: const Node& = p.nodes[owner];
    if f.kind != N_FUNCTION ||
        f.right < 0 ||
        f.token < 0 ||
        library_node(p, owner) ||
        (f.flags & (F_EXTERN | F_EXPORT | F_THREAD | F_CORO | F_CORO_RESUME_FN | F_GENERIC | F_SYNTHETIC)) != 0 {
        return;
    }
    let origin = node_origin(p, owner);
    if origin >= 0 && p.nodes[origin].third >= 0 { return; }
    var param = f.first;
    while param >= 0 {
        let pn: const Node& = p.nodes[param];
        param = pn.next;
        if pn.kind != N_PARAM ||
            pn.symbol < 0 ||
            pn.type_id < 0 ||
            pn.token < 0 ||
            seen_param[pn.token] { continue; }
        if (pn.flags & (F_VAR | F_REFERENCE)) != 0 ||
            (p.symbols[pn.symbol].flags & S_MUTABLE) != 0 { continue; }
        let t: const Type& = p.types[pn.type_id];
        if t.kind != TY_STRUCT || t.size < 64 || t.declaration < 0 { continue; }
        let dn: const Node& = p.nodes[t.declaration];
        if dn.kind != N_STRUCT || (dn.flags & (F_CORO | F_ROOT)) != 0 { continue; }
        if perf_size_class(p, pn.type_id) != 0 { continue; }
        if !perf_param_readonly_and_used(p, f.right, pn.symbol) { continue; }
        seen_param[pn.token] = true;
        perf_note(
            p,
            rows,
            pn.token,
            "large-value-param",
            "This read-only fixed-size struct parameter is at least 64 bytes and is copied by value on every call. Consider passing it as const T&."
        );
        rows[rows.len - 1].evidence = PerfEvidence {
            token: f.token,
            fact: "read-only struct parameter of at least 64 bytes copied by value"
        };
    }
}

// --- Category 1: Bounds & checkfree ---

struct PerfLoopFrame {
    loop_id: i64,
    iter_sym: i64 = -1,
    index_sym: i64 = -1,
    iter_is_seq: bool = false,
    lo_const: i64 = -1,
    hi_len_seq: i64 = -1,
    hi_len_sub: i64 = 0,
    hi_const: i64 = -1,
}

struct PerfGuard {
    cond: i64,
    negated: bool = false,
    disabled_depth: i64 = -1,
}

fn perf_fn_uses_typed_index(p: const Program&, owner: i64) -> bool {
    let f: const Node& = p.nodes[owner];
    var param = f.first;
    while param >= 0 {
        let tid = p.nodes[param].type_id;
        if tid >= 0 && p.types[tid].kind == TY_INT && p.types[tid].index_type >= 0 {
            return true;
        }
        param = p.nodes[param].next;
    }
    return false;
}

// True if sequence place `seq` might change length in `owner`.
fn perf_seq_len_changes_in_fn(
    p: const Program&,
    scopes: const Scopes&,
    owner: i64,
    seq: i64
) -> bool {
    let seq_ty = perf_receiver(p, seq);
    if seq_ty >= 0 &&
        p.types[seq_ty].kind == TY_ARRAY &&
        p.types[seq_ty].array_kind == A_FIXED { return false; }
    let root = perf_root_symbol(p, seq);
    if root < 0 { return true; }
    let s: const Symbol& = p.symbols[root];
    if p.nodes[seq].kind == N_NAME && s.type_id >= 0 {
        let st: const Type& = p.types[s.type_id];
        if st.kind == TY_SLICE && (s.flags & S_MUTABLE) == 0 { return false; }
        if st.kind == TY_ARRAY && st.array_kind == A_FIXED { return false; }
    }
    if owner < 0 || p.nodes[owner].right < 0 { return true; }
    let body = p.nodes[owner].right;
    if perf_mutated_in(p, body, root) { return true; }
    let is_ref = s.type_id >= 0 && p.types[s.type_id].kind == TY_REF;
    if (is_ref || perf_sym_exposed_in_fn(p, owner, root)) &&
        perf_has_indirect_write(p, scopes, body) {
        return true;
    }
    return false;
}

// Resolve `seq.len`, `seq.len - k`, or an immutable `let n = seq.len` / `let n = seq.len - k`
// when `seq`'s length is stable across `owner`.
recursive fn perf_resolve_len_expr(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    expr_id: i64,
    depth: i64 = 0
) -> bool, i64, i64 {
    if expr_id < 0 || depth > 4 { return false, -1, 0; }
    let n: const Node& = p.nodes[expr_id];
    if perf_builtin(p, expr_id, 21) {
        return true, n.first, 0;
    }
    if n.kind == N_BINARY && n.integer == T_MINUS {
        let ok, seq, sub = perf_resolve_len_expr(p, c, scopes, owner, n.left, depth + 1);
        if ok {
            let k = perf_constant(p, c, n.right);
            if k.valid && k.value >= 0 { return true, seq, sub + k.value; }
        }
    }
    if n.kind == N_NAME && n.symbol >= 0 {
        let s: const Symbol& = p.symbols[n.symbol];
        if (s.flags & (S_MUTABLE | S_PARAMETER | S_GLOBAL)) == 0 &&
            s.node >= 0 &&
            p.nodes[s.node].kind == N_VARIABLE &&
            p.nodes[s.node].first < 0 &&
            p.nodes[s.node].right >= 0 &&
            (p.nodes[s.node].flags & (F_VAR | F_REFERENCE | F_REUSABLE)) == 0 {
            let ok, seq, sub = perf_resolve_len_expr(
                p,
                c,
                scopes,
                owner,
                p.nodes[s.node].right,
                depth + 1
            );
            if ok && !perf_seq_len_changes_in_fn(p, scopes, owner, seq) {
                return true, seq, sub;
            }
        }
    }
    return false, -1, 0;
}

// Structural equality for stable expressions including repeated indexed reads
// such as `order[i]` (guard invalidation handles any intervening mutation).
recursive fn perf_same_stable_expr(
    p: const Program&,
    a: i64,
    b: i64,
    depth: i64 = 0
) -> bool {
    if a < 0 || b < 0 || depth > 8 { return false; }
    if perf_equal_value(p, a, b) { return true; }
    let na: const Node& = p.nodes[a];
    let nb: const Node& = p.nodes[b];
    if na.kind != nb.kind || na.type_id < 0 || na.type_id != nb.type_id {
        return false;
    }
    if na.kind == N_INDEX {
        return perf_same_stable_expr(p, na.left, nb.left, depth + 1) &&
            perf_same_stable_expr(p, na.right, nb.right, depth + 1);
    }
    if na.kind == N_MEMBER && na.symbol == nb.symbol {
        return perf_same_stable_expr(p, na.left, nb.left, depth + 1);
    }
    if na.kind == N_CAST {
        return perf_same_stable_expr(p, na.left, nb.left, depth + 1);
    }
    return false;
}

// Check if two index expressions refer to the same base plus constant offset:
// returns (true, a_off - b_off) when a == base + a_off and b == base + b_off.
fn perf_same_expr_diff(
    p: Program&,
    c: Checker&,
    a: i64,
    b: i64
) -> bool, i64 {
    if a < 0 || b < 0 { return false, 0; }
    if perf_same_stable_expr(p, a, b) { return true, 0; }
    var a_base = a;
    var a_off = 0;
    let na: const Node& = p.nodes[a];
    if na.kind == N_BINARY && (na.integer == T_PLUS || na.integer == T_MINUS) {
        let rc = perf_constant(p, c, na.right);
        if rc.valid {
            a_base = na.left;
            a_off = if na.integer == T_PLUS { rc.value } else { -rc.value };
        } else if na.integer == T_PLUS {
            let lc = perf_constant(p, c, na.left);
            if lc.valid {
                a_base = na.right;
                a_off = lc.value;
            }
        }
    }
    var b_base = b;
    var b_off = 0;
    let nb: const Node& = p.nodes[b];
    if nb.kind == N_BINARY && (nb.integer == T_PLUS || nb.integer == T_MINUS) {
        let rc = perf_constant(p, c, nb.right);
        if rc.valid {
            b_base = nb.left;
            b_off = if nb.integer == T_PLUS { rc.value } else { -rc.value };
        } else if nb.integer == T_PLUS {
            let lc = perf_constant(p, c, nb.left);
            if lc.valid {
                b_base = nb.right;
                b_off = lc.value;
            }
        }
    }
    if perf_same_stable_expr(p, a_base, b_base) {
        return true, a_off - b_off;
    }
    return false, 0;
}

fn perf_flip_cmp(op: i64) -> i64 {
    if op == T_LT { return T_GTEQ; }
    if op == T_LTEQ { return T_GT; }
    if op == T_GT { return T_LTEQ; }
    if op == T_GTEQ { return T_LT; }
    if op == T_EQ { return T_NEQ; }
    if op == T_NEQ { return T_EQ; }
    return -1;
}

fn perf_swap_cmp(op: i64) -> i64 {
    if op == T_LT { return T_GT; }
    if op == T_LTEQ { return T_GTEQ; }
    if op == T_GT { return T_LT; }
    if op == T_GTEQ { return T_LTEQ; }
    return op;
}

// Polarity-aware test: does guard prove `expr >= 0`?
recursive fn perf_guard_proves_nonneg(
    p: Program&,
    c: Checker&,
    cond: i64,
    negated: bool,
    expr: i64,
    depth: i64 = 0
) -> bool {
    if cond < 0 || depth > 12 { return false; }
    let n: const Node& = p.nodes[cond];
    if n.kind == N_UNARY && n.integer == T_NOT {
        return perf_guard_proves_nonneg(p, c, n.left, !negated, expr, depth + 1);
    }
    if n.kind == N_BINARY {
        if !negated && n.integer == T_ANDAND || negated && n.integer == T_OROR {
            return perf_guard_proves_nonneg(p, c, n.left, negated, expr, depth + 1) ||
                perf_guard_proves_nonneg(p, c, n.right, negated, expr, depth + 1);
        }
        var op = n.integer;
        if negated { op = perf_flip_cmp(op); }
        if op != T_LT && op != T_LTEQ && op != T_GT && op != T_GTEQ { return false; }
        // Check `lhs op rhs` and swapped `rhs swap(op) lhs`.
        for side in 0..2 {
            let lhs = if side == 0 { n.left } else { n.right };
            let rhs = if side == 0 { n.right } else { n.left };
            let cur_op = if side == 0 { op } else { perf_swap_cmp(op) };
            let kc = perf_constant(p, c, rhs);
            if !kc.valid { continue; }
            let same, diff = perf_same_expr_diff(p, c, expr, lhs);
            if !same { continue; }
            // expr == lhs + diff. Need lhs >= -diff.
            if cur_op == T_GTEQ && kc.value + diff >= 0 { return true; }
            if cur_op == T_GT && kc.value + 1 + diff >= 0 { return true; }
        }
    }
    return false;
}

// Polarity-aware test: does guard prove `expr < seq.len` (strict=true)
// or `expr <= seq.len` (strict=false)?
recursive fn perf_guard_proves_upper(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    cond: i64,
    negated: bool,
    seq: i64,
    expr: i64,
    strict: bool,
    depth: i64 = 0
) -> bool {
    if cond < 0 || depth > 12 { return false; }
    let n: const Node& = p.nodes[cond];
    if n.kind == N_UNARY && n.integer == T_NOT {
        return perf_guard_proves_upper(
            p,
            c,
            scopes,
            owner,
            n.left,
            !negated,
            seq,
            expr,
            strict,
            depth + 1
        );
    }
    if n.kind == N_BINARY {
        if !negated && n.integer == T_ANDAND || negated && n.integer == T_OROR {
            return perf_guard_proves_upper(
                p,
                c,
                scopes,
                owner,
                n.left,
                negated,
                seq,
                expr,
                strict,
                depth + 1
            ) ||
                perf_guard_proves_upper(
                    p,
                    c,
                    scopes,
                    owner,
                    n.right,
                    negated,
                    seq,
                    expr,
                    strict,
                    depth + 1
                );
        }
        var op = n.integer;
        if negated { op = perf_flip_cmp(op); }
        if op != T_LT &&
            op != T_LTEQ &&
            op != T_GT &&
            op != T_GTEQ &&
            op != T_EQ &&
            op != T_NEQ { return false; }
        let ec = perf_constant(p, c, expr);
        for side in 0..2 {
            let lhs = if side == 0 { n.left } else { n.right };
            let rhs = if side == 0 { n.right } else { n.left };
            let cur_op = if side == 0 { op } else { perf_swap_cmp(op) };
            let is_len, lseq, lsub = perf_resolve_len_expr(p, c, scopes, owner, rhs);
            if !is_len || !perf_same_place(p, lseq, seq) { continue; }
            // Constant minimum-length guards: `a.len >= 4`, `!(a.len < 4)`, `a.len != 0`, etc.
            if ec.valid && ec.value >= 0 {
                let lc = perf_constant(p, c, lhs);
                if lc.valid {
                    var has_min = false;
                    var min_len = 0;
                    if cur_op == T_LT {
                        has_min = true;
                        min_len = lc.value + lsub + 1;
                    } else if cur_op == T_LTEQ || cur_op == T_EQ {
                        has_min = true;
                        min_len = lc.value + lsub;
                    } else if cur_op == T_NEQ && lc.value == 0 && lsub == 0 {
                        has_min = true;
                        min_len = 1;
                    }
                    if has_min {
                        if strict && ec.value < min_len { return true; }
                        if !strict && ec.value <= min_len { return true; }
                    }
                }
            }
            if cur_op != T_LT && cur_op != T_LTEQ && cur_op != T_EQ { continue; }
            let same, diff = perf_same_expr_diff(p, c, expr, lhs);
            if !same { continue; }
            // Guard states: lhs (<, <=, or ==) seq.len - lsub, and expr == lhs + diff.
            // Thus expr <= seq.len - lsub + diff - (1 if cur_op == T_LT else 0).
            let slack = lsub - diff + (if cur_op == T_LT { 1 } else { 0 });
            if slack >= (if strict { 1 } else { 0 }) {
                return true;
            }
        }
    }
    return false;
}

// Polarity-aware test: does guard prove `lo <= hi`?
recursive fn perf_guard_proves_le(
    p: Program&,
    c: Checker&,
    cond: i64,
    negated: bool,
    lo: i64,
    hi: i64,
    depth: i64 = 0
) -> bool {
    if cond < 0 || depth > 12 { return false; }
    let n: const Node& = p.nodes[cond];
    if n.kind == N_UNARY && n.integer == T_NOT {
        return perf_guard_proves_le(p, c, n.left, !negated, lo, hi, depth + 1);
    }
    if n.kind == N_BINARY {
        if !negated && n.integer == T_ANDAND || negated && n.integer == T_OROR {
            return perf_guard_proves_le(p, c, n.left, negated, lo, hi, depth + 1) ||
                perf_guard_proves_le(p, c, n.right, negated, lo, hi, depth + 1);
        }
        var op = n.integer;
        if negated { op = perf_flip_cmp(op); }
        if op == T_LT || op == T_LTEQ {
            if perf_same_stable_expr(p, n.left, lo) && perf_same_stable_expr(p, n.right, hi) {
                return true;
            }
        } else if op == T_GT || op == T_GTEQ {
            if perf_same_stable_expr(p, n.left, hi) && perf_same_stable_expr(p, n.right, lo) {
                return true;
            }
        }
    }
    return false;
}

// True if `stmt` may mutate any index, sequence, or indexed base referenced by `cond`.
fn perf_guard_invalidated_by(
    p: const Program&,
    scopes: const Scopes&,
    owner: i64,
    cond: i64,
    stmt: i64
) -> bool {
    if cond < 0 || stmt < 0 { return false; }
    var checked_indirect = false;
    var has_indirect = false;
    var stack: i64[>..] = [cond];
    var steps = 0;
    while stack.len > 0 && steps < 256 {
        steps++;
        let id = stack.pop();
        if id < 0 { continue; }
        let n: const Node& = p.nodes[id];
        if n.kind == N_INDEX && n.left >= 0 {
            let base = perf_root_symbol(p, n.left);
            if base < 0 {
                if !checked_indirect {
                    checked_indirect = true;
                    has_indirect = perf_has_indirect_write(p, scopes, stmt);
                }
                if has_indirect { return true; }
            } else {
                let bs: const Symbol& = p.symbols[base];
                let may_alias = perf_sym_exposed_in_fn(p, owner, base) ||
                    bs.type_id >= 0 &&
                    (p.types[bs.type_id].kind == TY_SLICE || p.types[bs.type_id].kind == TY_REF);
                if may_alias {
                    if !checked_indirect {
                        checked_indirect = true;
                        has_indirect = perf_has_indirect_write(p, scopes, stmt);
                    }
                    if has_indirect { return true; }
                }
            }
        }
        if n.kind == N_NAME && n.symbol >= 0 {
            let sym = n.symbol;
            if perf_mutated_in(p, stmt, sym) { return true; }
            let s: const Symbol& = p.symbols[sym];
            let is_ref = s.type_id >= 0 && p.types[s.type_id].kind == TY_REF;
            if is_ref || perf_sym_exposed_in_fn(p, owner, sym) {
                if !checked_indirect {
                    checked_indirect = true;
                    has_indirect = perf_has_indirect_write(p, scopes, stmt);
                }
                if has_indirect { return true; }
            }
        }
        perf_push_all_children(p, id, stack);
    }
    return steps >= 256;
}

fn perf_filter_guards(
    p: const Program&,
    scopes: const Scopes&,
    owner: i64,
    guards: PerfGuard[>..]&,
    stmt: i64,
    depth: i64
) {
    if guards.len == 0 || stmt < 0 { return; }
    for i in guards.len {
        if guards[i].disabled_depth < 0 &&
            perf_guard_invalidated_by(p, scopes, owner, guards[i].cond, stmt) {
            guards[i].disabled_depth = depth;
        }
    }
}

fn perf_restore_guards(guards: PerfGuard[>..]&, mark: i64, depth: i64) {
    if guards.len > mark {
        guards.resize(mark, PerfGuard { cond: -1 });
    }
    for i in guards.len {
        if guards[i].disabled_depth == depth {
            guards[i].disabled_depth = -1;
        }
    }
}

fn perf_parse_loop_frame(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    loop_id: i64
) -> PerfLoopFrame {
    var frame = PerfLoopFrame { loop_id: loop_id };
    let n: const Node& = p.nodes[loop_id];
    if n.kind != N_FOR || n.left < 0 { return frame; }
    if n.first >= 0 {
        frame.iter_sym = p.nodes[n.first].symbol;
        let second = p.nodes[n.first].next;
        if second >= 0 {
            frame.index_sym = p.nodes[second].symbol;
        }
    }
    let seq = p.nodes[n.left];
    if seq.kind == N_RANGE {
        if seq.left >= 0 {
            let lo = perf_constant(p, c, seq.left);
            if lo.valid && lo.value >= 0 { frame.lo_const = lo.value; }
        }
        if seq.right >= 0 {
            let is_len, lseq, lsub = perf_resolve_len_expr(p, c, scopes, owner, seq.right);
            if is_len {
                frame.hi_len_seq = lseq;
                frame.hi_len_sub = lsub - (if (seq.flags & F_INCLUSIVE) != 0 { 1 } else { 0 });
            } else {
                let hc = perf_constant(p, c, seq.right);
                if hc.valid && hc.value >= 0 {
                    frame.hi_const = hc.value + (if (seq.flags & F_INCLUSIVE) != 0 { 1 } else { 0 });
                }
            }
        }
        return frame;
    }
    if seq.type_id >= 0 {
        let st: const Type& = p.types[seq.type_id];
        if st.kind == TY_ARRAY || st.kind == TY_SLICE || st.kind == TY_REF {
            frame.iter_is_seq = true;
            frame.lo_const = 0;
            frame.hi_len_seq = n.left;
            return frame;
        }
        if st.kind == TY_INT {
            frame.lo_const = 0;
            let is_len, lseq, lsub = perf_resolve_len_expr(p, c, scopes, owner, n.left);
            if is_len {
                frame.hi_len_seq = lseq;
                frame.hi_len_sub = lsub;
            } else {
                let hc = perf_constant(p, c, n.left);
                if hc.valid && hc.value >= 0 { frame.hi_const = hc.value; }
            }
        }
    }
    return frame;
}

fn perf_expr_is_sym_offset(
    p: Program&,
    c: Checker&,
    expr_id: i64,
    sym: i64
) -> bool, i64 {
    if expr_id < 0 || sym < 0 { return false, 0; }
    let n: const Node& = p.nodes[expr_id];
    if n.kind == N_NAME && n.symbol == sym { return true, 0; }
    if n.kind == N_BINARY && (n.integer == T_PLUS || n.integer == T_MINUS) {
        if n.left >= 0 && p.nodes[n.left].kind == N_NAME && p.nodes[n.left].symbol == sym {
            let k = perf_constant(p, c, n.right);
            if k.valid {
                return true, if n.integer == T_PLUS { k.value } else { -k.value };
            }
        }
        if n.integer == T_PLUS &&
            n.right >= 0 &&
            p.nodes[n.right].kind == N_NAME &&
            p.nodes[n.right].symbol == sym {
            let k = perf_constant(p, c, n.left);
            if k.valid { return true, k.value; }
        }
    }
    return false, 0;
}

fn perf_expr_proven_nonneg(
    p: Program&,
    c: Checker&,
    expr: i64,
    loops: const PerfLoopFrame[:],
    guards: const PerfGuard[:]
) -> bool {
    if expr < 0 { return true; }
    let n: const Node& = p.nodes[expr];
    if n.type_id >= 0 &&
        p.types[n.type_id].kind == TY_INT &&
        (p.types[n.type_id].flags & TF_UNSIGNED) != 0 { return true; }
    let kc = perf_constant(p, c, expr);
    if kc.valid && kc.value >= 0 { return true; }
    if perf_builtin(p, expr, 21) || perf_builtin(p, expr, 22) { return true; }
    for frame in loops {
        if frame.iter_is_seq && frame.index_sym >= 0 {
            let ok, off = perf_expr_is_sym_offset(p, c, expr, frame.index_sym);
            if ok && off >= 0 { return true; }
        }
        if !frame.iter_is_seq && frame.iter_sym >= 0 && frame.lo_const >= 0 {
            let ok, off = perf_expr_is_sym_offset(p, c, expr, frame.iter_sym);
            if ok && frame.lo_const + off >= 0 { return true; }
        }
    }
    for g in guards {
        if g.disabled_depth >= 0 { continue; }
        if perf_guard_proves_nonneg(p, c, g.cond, g.negated, expr) { return true; }
    }
    return false;
}

fn perf_expr_proven_upper(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    seq: i64,
    fixed_len: i64,
    expr: i64,
    strict: bool,
    loops: const PerfLoopFrame[:],
    guards: const PerfGuard[:]
) -> bool {
    if expr < 0 { return !strict; }
    let kc = perf_constant(p, c, expr);
    if kc.valid && fixed_len >= 0 {
        if strict && kc.value >= 0 && kc.value < fixed_len { return true; }
        if !strict && kc.value >= 0 && kc.value <= fixed_len { return true; }
    }
    let is_len, lseq, lsub = perf_resolve_len_expr(p, c, scopes, owner, expr);
    if is_len && perf_same_place(p, lseq, seq) {
        if !strict && lsub >= 0 { return true; }
        if strict && lsub >= 1 { return true; }
    }
    let limit_slack = if strict { 0 } else { 1 };
    for frame in loops {
        let sym = if frame.iter_is_seq { frame.index_sym } else { frame.iter_sym };
        if sym < 0 { continue; }
        let ok, off = perf_expr_is_sym_offset(p, c, expr, sym);
        if !ok { continue; }
        if frame.hi_len_seq >= 0 &&
            perf_same_place(p, frame.hi_len_seq, seq) &&
            off <= frame.hi_len_sub + limit_slack {
            return true;
        }
        if fixed_len > 0 &&
            frame.hi_const >= 0 &&
            frame.hi_const + off <= fixed_len + limit_slack {
            return true;
        }
    }
    for g in guards {
        if g.disabled_depth >= 0 { continue; }
        if perf_guard_proves_upper(
            p,
            c,
            scopes,
            owner,
            g.cond,
            g.negated,
            seq,
            expr,
            strict
        ) {
            return true;
        }
    }
    return false;
}

fn perf_bounds_proven_locally(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    node_id: i64,
    loops: const PerfLoopFrame[:],
    guards: const PerfGuard[:]
) -> bool {
    let n: const Node& = p.nodes[node_id];
    if (n.flags & F_BOUNDS_PROVEN) != 0 { return true; }
    let seq = n.left;
    if seq < 0 { return true; }
    let seq_ty = perf_receiver(p, seq);
    let fixed_len = if seq_ty >= 0 &&
        p.types[seq_ty].kind == TY_ARRAY &&
        p.types[seq_ty].array_kind == A_FIXED {
        p.types[seq_ty].count
    } else { -1 };
    if n.kind == N_INDEX {
        let idx = n.right;
        if idx < 0 { return true; }
        let idx_node: const Node& = p.nodes[idx];
        if fixed_len > 0 && idx_node.kind == N_BINARY {
            let rc = perf_constant(p, c, idx_node.right);
            if rc.valid {
                if idx_node.integer == T_BITAND && rc.value >= 0 && rc.value < fixed_len {
                    return true;
                }
                if idx_node.integer == T_MOD && rc.value > 0 && rc.value <= fixed_len {
                    return true;
                }
            }
        }
        return perf_expr_proven_nonneg(p, c, idx, loops, guards) &&
            perf_expr_proven_upper(
                p,
                c,
                scopes,
                owner,
                seq,
                fixed_len,
                idx,
                true,
                loops,
                guards
            );
    }
    if n.kind == N_SLICE {
        let lo = n.right;
        let hi = n.third;
        if lo < 0 && hi < 0 { return true; }
        if lo >= 0 && !perf_expr_proven_nonneg(p, c, lo, loops, guards) { return false; }
        if hi >= 0 &&
            !perf_expr_proven_upper(
                p,
                c,
                scopes,
                owner,
                seq,
                fixed_len,
                hi,
                false,
                loops,
                guards
            ) {
            return false;
        }
        if lo < 0 {
            return perf_expr_proven_nonneg(p, c, hi, loops, guards);
        }
        if hi < 0 {
            return perf_expr_proven_upper(
                p,
                c,
                scopes,
                owner,
                seq,
                fixed_len,
                lo,
                false,
                loops,
                guards
            );
        }
        // Both lo and hi present: also prove lo <= hi.
        let same, diff = perf_same_expr_diff(p, c, hi, lo);
        if same && diff >= 0 { return true; }
        let lc = perf_constant(p, c, lo);
        let hc = perf_constant(p, c, hi);
        if lc.valid && hc.valid && lc.value <= hc.value { return true; }
        if lc.valid && lc.value == 0 && perf_expr_proven_nonneg(p, c, hi, loops, guards) {
            return true;
        }
        let hi_is_len, hi_lseq, hi_lsub = perf_resolve_len_expr(p, c, scopes, owner, hi);
        if hi_is_len &&
            hi_lsub == 0 &&
            perf_same_place(p, hi_lseq, seq) &&
            perf_expr_proven_upper(
                p,
                c,
                scopes,
                owner,
                seq,
                fixed_len,
                lo,
                false,
                loops,
                guards
            ) {
            return true;
        }
        for g in guards {
            if g.disabled_depth >= 0 { continue; }
            if perf_guard_proves_le(p, c, g.cond, g.negated, lo, hi) { return true; }
        }
        return false;
    }
    return true;
}

// Check whether an index expression is data-driven / indirect inside a loop:
// arr[indices[i]], arr[edge.to], arr[idx] where idx is a `for idx in seq` element
// or a loop-local loaded from an index/member expression.
fn perf_indirect_index(
    p: const Program&,
    scopes: const Scopes&,
    idx: i64,
    loops: const PerfLoopFrame[:]
) -> bool {
    var cur = idx;
    while cur >= 0 && p.nodes[cur].kind == N_CAST {
        cur = p.nodes[cur].left;
    }
    if cur < 0 { return false; }
    let n: const Node& = p.nodes[cur];
    if n.kind == N_INDEX { return true; }
    if n.kind == N_MEMBER { return true; }
    if n.kind == N_NAME && n.symbol >= 0 {
        for frame in loops {
            if frame.iter_is_seq && frame.iter_sym == n.symbol {
                return true;
            }
        }
        let s: const Symbol& = p.symbols[n.symbol];
        if s.node >= 0 &&
            (s.flags & (S_PARAMETER | S_GLOBAL)) == 0 &&
            p.nodes[s.node].kind == N_VARIABLE &&
            p.nodes[s.node].right >= 0 {
            var inside = false;
            for frame in loops {
                if perf_is_declared_inside(p, scopes, frame.loop_id, n.symbol) {
                    inside = true;
                    break;
                }
            }
            if inside {
                var init = p.nodes[s.node].right;
                while init >= 0 && p.nodes[init].kind == N_CAST {
                    init = p.nodes[init].left;
                }
                if init >= 0 &&
                    (p.nodes[init].kind == N_INDEX || p.nodes[init].kind == N_MEMBER) {
                    return true;
                }
            }
        }
    }
    return false;
}

// Walk a non-checkfree helper function to detect if it retains an unproven bounds check.
recursive fn perf_callee_has_unproven(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    node_id: i64,
    loops: PerfLoopFrame[>..]&,
    guards: PerfGuard[>..]&,
    depth: i64
) -> bool {
    if node_id < 0 || depth > 64 { return false; }
    let n: const Node& = p.nodes[node_id];
    if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE { return false; }
    if (n.kind == N_INDEX || n.kind == N_SLICE) &&
        (n.flags & (F_CHECKED | F_SYNTHETIC | F_DISPATCH)) == F_CHECKED {
        if !perf_bounds_proven_locally(p, c, scopes, owner, node_id, loops[..], guards[..]) {
            return true;
        }
    }
    if n.kind == N_BLOCK {
        let mark = guards.len;
        var at = n.first;
        while at >= 0 {
            if perf_callee_has_unproven(p, c, scopes, owner, at, loops, guards, depth + 1) {
                perf_restore_guards(guards, mark, depth);
                return true;
            }
            perf_filter_guards(p, scopes, owner, guards, at, depth);
            let st: const Node& = p.nodes[at];
            if st.kind == N_IF &&
                st.left >= 0 &&
                st.third < 0 &&
                st.right >= 0 &&
                (p.nodes[st.right].flags & F_DIVERGES) != 0 &&
                !perf_guard_invalidated_by(p, scopes, owner, st.left, st.left) {
                guards.push(PerfGuard { cond: st.left, negated: true });
            }
            if perf_stops(p, c, at) { break; }
            at = st.next;
        }
        let hit = n.right >= 0 &&
            perf_callee_has_unproven(p, c, scopes, owner, n.right, loops, guards, depth + 1);
        perf_restore_guards(guards, mark, depth);
        return hit;
    }
    if n.kind == N_IF {
        if perf_callee_has_unproven(p, c, scopes, owner, n.left, loops, guards, depth + 1) {
            return true;
        }
        let truth = perf_truth(p, c, n.left);
        if truth != 0 && n.right >= 0 {
            guards.push(PerfGuard { cond: n.left, negated: false });
            let hit = perf_callee_has_unproven(
                p,
                c,
                scopes,
                owner,
                n.right,
                loops,
                guards,
                depth + 1
            );
            guards.pop();
            if hit { return true; }
        }
        if truth != 1 && n.third >= 0 {
            guards.push(PerfGuard { cond: n.left, negated: true });
            let hit = perf_callee_has_unproven(
                p,
                c,
                scopes,
                owner,
                n.third,
                loops,
                guards,
                depth + 1
            );
            guards.pop();
            if hit { return true; }
        }
        return false;
    }
    if n.kind == N_FOR || n.kind == N_WHILE || n.kind == N_LOOP {
        if perf_callee_has_unproven(p, c, scopes, owner, n.left, loops, guards, depth + 1) {
            return true;
        }
        var visits = 2;
        if n.kind == N_FOR {
            visits = perf_trips(p, c, n.left);
        }
        if n.kind == N_WHILE && perf_truth(p, c, n.left) == 0 { visits = 0; }
        if visits == 0 || n.right < 0 { return false; }
        let mark = guards.len;
        perf_filter_guards(p, scopes, owner, guards, n.right, depth);
        if n.kind == N_WHILE && n.left >= 0 {
            perf_filter_guards(p, scopes, owner, guards, n.left, depth);
        }
        loops.push(perf_parse_loop_frame(p, c, scopes, owner, node_id));
        if n.kind == N_WHILE && n.left >= 0 {
            guards.push(PerfGuard { cond: n.left, negated: false });
        }
        let hit = perf_callee_has_unproven(p, c, scopes, owner, n.right, loops, guards, depth + 1);
        loops.pop();
        perf_restore_guards(guards, mark, depth);
        return hit;
    }
    if n.kind == N_BINARY && (n.integer == T_ANDAND || n.integer == T_OROR) {
        if perf_callee_has_unproven(p, c, scopes, owner, n.left, loops, guards, depth + 1) {
            return true;
        }
        let truth = perf_truth(p, c, n.left);
        if n.integer == T_ANDAND && truth == 0 || n.integer == T_OROR && truth == 1 {
            return false;
        }
        guards.push(PerfGuard { cond: n.left, negated: n.integer == T_OROR });
        let hit = perf_callee_has_unproven(p, c, scopes, owner, n.right, loops, guards, depth + 1);
        guards.pop();
        return hit;
    }
    if n.left >= 0 &&
        perf_callee_has_unproven(p, c, scopes, owner, n.left, loops, guards, depth + 1) {
        return true;
    }
    if n.right >= 0 &&
        perf_callee_has_unproven(p, c, scopes, owner, n.right, loops, guards, depth + 1) {
        return true;
    }
    if n.third >= 0 &&
        perf_callee_has_unproven(p, c, scopes, owner, n.third, loops, guards, depth + 1) {
        return true;
    }
    var child = n.first;
    while child >= 0 {
        if perf_callee_has_unproven(p, c, scopes, owner, child, loops, guards, depth + 1) {
            return true;
        }
        child = p.nodes[child].next;
    }
    return false;
}

fn perf_helper_keeps_bounds(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    callee_fn: i64
) -> bool {
    if callee_fn < 0 { return false; }
    let f: const Node& = p.nodes[callee_fn];
    if f.kind != N_FUNCTION ||
        f.right < 0 ||
        library_node(p, callee_fn) ||
        (f.flags & (F_CHECKED | F_CHECKFREE | F_EXTERN | F_CORO | F_SYNTHETIC)) != F_CHECKED {
        return false;
    }
    var loops: PerfLoopFrame[>..] = [];
    var guards: PerfGuard[>..] = [];
    return perf_callee_has_unproven(p, c, scopes, callee_fn, f.right, loops, guards, 0);
}

recursive fn perf_walk_bounds(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    checkfree_mode: bool,
    node_id: i64,
    loops: PerfLoopFrame[>..]&,
    guards: PerfGuard[>..]&,
    seen_tok: bool[>..]&,
    rows: LintRow[>..]&,
    depth: i64,
    skip_slice: bool = false
) {
    if node_id < 0 || depth > 96 { return; }
    let n: const Node& = p.nodes[node_id];
    if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE { return; }
    if n.kind == N_VARIABLE && (n.flags & F_CONST) != 0 { return; }

    if n.kind == N_BLOCK {
        let mark = guards.len;
        var at = n.first;
        while at >= 0 {
            perf_walk_bounds(
                p,
                c,
                scopes,
                owner,
                checkfree_mode,
                perf_statement(p, at),
                loops,
                guards,
                seen_tok,
                rows,
                depth + 1
            );
            perf_filter_guards(p, scopes, owner, guards, at, depth);
            let st: const Node& = p.nodes[at];
            if st.kind == N_IF &&
                st.left >= 0 &&
                st.third < 0 &&
                st.right >= 0 &&
                (p.nodes[st.right].flags & F_DIVERGES) != 0 &&
                !perf_guard_invalidated_by(p, scopes, owner, st.left, st.left) {
                guards.push(PerfGuard { cond: st.left, negated: true });
            }
            if perf_stops(p, c, at) { break; }
            at = st.next;
        }
        if n.right >= 0 {
            perf_walk_bounds(
                p,
                c,
                scopes,
                owner,
                checkfree_mode,
                n.right,
                loops,
                guards,
                seen_tok,
                rows,
                depth + 1
            );
        }
        perf_restore_guards(guards, mark, depth);
        return;
    }

    if n.kind == N_IF {
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.left,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
        let truth = perf_truth(p, c, n.left);
        if truth != 0 && n.right >= 0 {
            guards.push(PerfGuard { cond: n.left, negated: false });
            perf_walk_bounds(
                p,
                c,
                scopes,
                owner,
                checkfree_mode,
                n.right,
                loops,
                guards,
                seen_tok,
                rows,
                depth + 1
            );
            guards.pop();
        }
        if truth != 1 && n.third >= 0 {
            guards.push(PerfGuard { cond: n.left, negated: true });
            perf_walk_bounds(
                p,
                c,
                scopes,
                owner,
                checkfree_mode,
                n.third,
                loops,
                guards,
                seen_tok,
                rows,
                depth + 1
            );
            guards.pop();
        }
        return;
    }

    if n.kind == N_FOR || n.kind == N_WHILE || n.kind == N_LOOP {
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.left,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
        var visits = 2;
        if n.kind == N_FOR {
            visits = perf_trips(p, c, n.left);
        }
        if n.kind == N_WHILE && perf_truth(p, c, n.left) == 0 { visits = 0; }
        if visits == 0 || n.right < 0 { return; }
        let mark = guards.len;
        perf_filter_guards(p, scopes, owner, guards, n.right, depth);
        if n.kind == N_WHILE && n.left >= 0 {
            perf_filter_guards(p, scopes, owner, guards, n.left, depth);
        }
        let repeat = visits > 1 && (p.nodes[n.right].flags & F_DIVERGES) == 0;
        if repeat {
            loops.push(perf_parse_loop_frame(p, c, scopes, owner, node_id));
        }
        if n.kind == N_WHILE && n.left >= 0 {
            guards.push(PerfGuard { cond: n.left, negated: false });
        }
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.right,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
        if repeat { loops.pop(); }
        perf_restore_guards(guards, mark, depth);
        return;
    }

    if n.kind == N_MATCH {
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.left,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
        if perf_constant(p, c, n.left).valid { return; }
        var a = n.first;
        while a >= 0 {
            let arm: const Node& = p.nodes[a];
            if arm.kind == N_ARM && arm.third < 0 {
                perf_walk_bounds(
                    p,
                    c,
                    scopes,
                    owner,
                    checkfree_mode,
                    arm.right,
                    loops,
                    guards,
                    seen_tok,
                    rows,
                    depth + 1
                );
            }
            a = arm.next;
        }
        return;
    }

    let ok_node = n.token >= 0 &&
        !seen_tok[n.token] &&
        (n.flags & (F_CHECKED | F_REACHABLE | F_SYNTHETIC | F_DISPATCH)) == (F_CHECKED | F_REACHABLE) &&
        !p.sources[p.tokens[n.token].source].library;

    if ok_node &&
        (n.kind == N_INDEX || n.kind == N_SLICE) &&
        (n.flags & (F_FROM_END | F_TO_END)) == 0 {
        let proven = perf_bounds_proven_locally(
            p,
            c,
            scopes,
            owner,
            node_id,
            loops[..],
            guards[..]
        );
        if !proven {
            let ev_tok = if loops.len > 0 {
                p.nodes[loops[loops.len - 1].loop_id].token
            } else {
                p.nodes[owner].token
            };
            if checkfree_mode && ev_tok >= 0 {
                seen_tok[n.token] = true;
                perf_note(
                    p,
                    rows,
                    n.token,
                    "checkfree-blocker",
                    if n.kind == N_INDEX {
                        "This indexing operation retains a runtime bounds check, blocking checkfree execution. Consider a typed index, an explicit bounds guard, or length-bounded iteration."
                    } else {
                        "This slice retains a runtime bounds check, blocking checkfree execution. Consider an explicit bounds guard or proven slice bounds."
                    }
                );
                rows[rows.len - 1].evidence = PerfEvidence {
                    token: ev_tok,
                    fact: if n.kind == N_INDEX {
                        "unproven index blocks checkfree execution"
                    } else {
                        "unproven slice blocks checkfree execution"
                    },
                    receiver: n.left
                };
            } else if !checkfree_mode && loops.len > 0 && ev_tok >= 0 {
                var emit = false;
                if n.kind == N_INDEX {
                    emit = perf_indirect_index(p, scopes, n.right, loops[..]);
                } else if !skip_slice && n.right >= 0 && n.third >= 0 {
                    emit = !perf_constant(p, c, n.right).valid ||
                        !perf_constant(p, c, n.third).valid;
                }
                if emit {
                    seen_tok[n.token] = true;
                    perf_note(
                        p,
                        rows,
                        n.token,
                        "unproven-loop-index",
                        if n.kind == N_INDEX {
                            "This dynamic index inside a loop keeps a runtime bounds check on every iteration. Consider a typed index, a hoisted bounds check, or direct element iteration."
                        } else {
                            "This dynamic slice inside a loop keeps runtime bounds checks on every iteration. Consider hoisting a length guard or bounding the loop to the slice length."
                        }
                    );
                    rows[rows.len - 1].evidence = PerfEvidence {
                        token: ev_tok,
                        fact: if n.kind == N_INDEX {
                            "dynamic index inside loop requires runtime bounds check"
                        } else {
                            "dynamic slice inside loop requires runtime bounds check"
                        },
                        receiver: n.left,
                        input: if n.kind == N_INDEX { n.right } else { -1 }
                    };
                }
            }
        }
    } else if ok_node && checkfree_mode && n.kind == N_CALL && perf_direct_call(p, node_id) {
        let callee: const Symbol& = p.symbols[n.symbol];
        if (callee.flags & (S_FUNCTION | S_BUILTIN | S_EXTERN)) == S_FUNCTION &&
            callee.node >= 0 &&
            callee.node != owner &&
            perf_helper_keeps_bounds(p, c, scopes, callee.node) {
            let ev_tok = if loops.len > 0 {
                p.nodes[loops[loops.len - 1].loop_id].token
            } else {
                p.nodes[owner].token
            };
            if ev_tok >= 0 {
                seen_tok[n.token] = true;
                perf_note(
                    p,
                    rows,
                    n.token,
                    "checkfree-blocker",
                    "This call reaches a non-checkfree helper that keeps an unproven bounds check, blocking checkfree execution. Prove bounds in the callee or pass a typed index."
                );
                rows[rows.len - 1].evidence = PerfEvidence {
                    token: ev_tok,
                    fact: "called helper retains an unproven bounds check"
                };
            }
        }
    }

    if n.kind == N_BINARY && (n.integer == T_ANDAND || n.integer == T_OROR) {
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.left,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
        let truth = perf_truth(p, c, n.left);
        if n.integer == T_ANDAND && truth == 0 || n.integer == T_OROR && truth == 1 {
            return;
        }
        guards.push(PerfGuard { cond: n.left, negated: n.integer == T_OROR });
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.right,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
        guards.pop();
        return;
    }

    if n.left >= 0 {
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.left,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
    }
    if n.right >= 0 {
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.right,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
    }
    if n.third >= 0 {
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            n.third,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1
        );
    }
    let bulk_slice_call = n.kind == N_CALL &&
        (perf_builtin(p, node_id, 40) ||
            perf_call(p, node_id) &&
            token_text(p, n.token) == "copy_from");
    var child = n.first;
    while child >= 0 {
        perf_walk_bounds(
            p,
            c,
            scopes,
            owner,
            checkfree_mode,
            child,
            loops,
            guards,
            seen_tok,
            rows,
            depth + 1,
            bulk_slice_call
        );
        child = p.nodes[child].next;
    }
}

fn perf_bounds_and_layout(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    walked: const bool[:],
    rows: LintRow[>..]&
) {
    perf_struct_layout_checks(p, walked, rows);
    var seen_param: bool[>..] = [];
    seen_param.resize(p.tokens.len, false);
    var seen_bounds: bool[>..] = [];
    seen_bounds.resize(p.tokens.len, false);
    var loops: PerfLoopFrame[>..] = [];
    var guards: PerfGuard[>..] = [];
    for &n, id in p.nodes {
        if n.kind != N_FUNCTION ||
            !walked[id] ||
            n.right < 0 ||
            n.token < 0 ||
            library_node(p, id) ||
            (n.flags & (F_CHECKED | F_REACHABLE | F_GENERIC | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) {
            continue;
        }
        let origin = node_origin(p, id);
        if origin >= 0 && p.nodes[origin].third >= 0 { continue; }
        perf_large_value_params(p, id, seen_param, rows);
        if (n.flags & (F_CORO | F_CORO_RESUME_FN | F_TRUSTED)) != 0 { continue; }
        let is_cf = (n.flags & F_CHECKFREE) != 0;
        let checkfree_mode = is_cf || id != p.entry && perf_fn_uses_typed_index(p, id);
        loops.clear();
        guards.clear();
        perf_walk_bounds(
            p,
            c,
            scopes,
            id,
            checkfree_mode,
            n.right,
            loops,
            guards,
            seen_bounds,
            rows,
            0
        );
    }
}
