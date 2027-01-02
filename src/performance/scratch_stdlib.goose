// Opt-in advice for per-iteration scratch buffers, loop-invariant stdlib
// parsing/compilation (regex, json, csv), and repeated pool alloc/free churn.
import frontend.cache;
import performance.flow;
import performance.bounds_layout;

// Pinned SHA-256 digests from build/stdlib/upstream.json (goosew v2026.6-40).
// Custom --stdlib files with the same filename never inherit these contracts.
const PERF_REGEX_SHA: const u8[:] = "9fb86509727e18997ea0c14d49f39e08243983b62de047738ca1cb516c4627d4";
const PERF_JSON_SHA: const u8[:] = "6311cac1fc926a26d6f02549ea7aaa86283e50aef1c920eee22d47e77eaa02a2";
const PERF_CSV_SHA: const u8[:] = "a49b0647f4a2f8ca36170e5a184ab6c6e505492434d0a10a5e05127e96da61ba";
const PERF_SLICE_POOL_SHA: const u8[:] = "43795f99b6ddcb2fca8b16840364e8c8abaf5a60eeb68d9164a504f891cd857e";
const PERF_SLOT_POOL_SHA: const u8[:] = "e392b81a5e891b3b90315770b2c2f79e09b20ea2a7e687bf3e74c9f625933dc4";

struct PerfStdSources {
    regex_src: i64 = -1,
    json_src: i64 = -1,
    csv_src: i64 = -1,
    slice_pool_src: i64 = -1,
    slot_pool_src: i64 = -1,
}

fn perf_stdlib_source(
    p: const Program&,
    filename: const u8[:],
    expected_sha: const u8[:]
) -> i64 {
    var digest: u8[>..] = [];
    for &s, i in p.sources {
        if !s.library || s.text_len <= 0 { continue; }
        let path = source_path(p, i);
        if path == filename ||
            (path.len > filename.len &&
                path[path.len - filename.len - 1] == '/' &&
                ends_with(path, filename)) {
            digest.clear();
            cache_sha256_hex(source_text(p, i), digest);
            if digest == expected_sha { return i; }
        }
    }
    return -1;
}

fn perf_callee_in(p: const Program&, src: i64, call_id: i64) -> const u8[:] {
    if src < 0 || !perf_call(p, call_id) { return ""; }
    let s: const Symbol& = p.symbols[p.nodes[call_id].symbol];
    if s.node < 0 || (s.flags & (S_BUILTIN | S_FUNCTION | S_EXTERN)) != S_FUNCTION {
        return "";
    }
    let fn_node: const Node& = p.nodes[s.node];
    if fn_node.kind != N_FUNCTION ||
        fn_node.token < 0 ||
        p.tokens[fn_node.token].source != src { return ""; }
    return token_text(p, fn_node.token);
}

fn perf_scratch_growable_decl(p: const Program&, decl_id: i64) -> bool {
    let n: const Node& = p.nodes[decl_id];
    if n.kind != N_VARIABLE ||
        n.symbol < 0 ||
        n.first >= 0 ||
        n.right < 0 ||
        n.type_id < 0 ||
        (n.flags & (F_VAR | F_REFERENCE | F_LINEAR_MOVE | F_MULTI | F_SYNTHETIC | F_REUSABLE | F_CONST)) != F_VAR {
        return false;
    }
    let t: const Type& = p.types[n.type_id];
    if t.kind != TY_ARRAY ||
        (t.array_kind != A_GROW && t.array_kind != A_GROWSHRINK) ||
        t.storage != 0 ||
        t.holds_linear ||
        perf_size_class(p, t.element) != 0 { return false; }
    let init: const Node& = p.nodes[n.right];
    return init.kind == N_ARRAY &&
        init.first < 0 &&
        init.right < 0 &&
        init.next < 0;
}

// Flow-aware scan of statements after decl_id in the same block.
// Ignores dead branches (`if false`, zero-trip loops) and stops after diverging statements.
recursive fn perf_scratch_scan_node(
    p: Program&,
    c: Checker&,
    id: i64,
    sym: i64,
    grown: bool&,
    escaped: bool&,
    steps: i64&,
    depth: i64
) {
    if id < 0 || escaped || steps >= 4096 || depth > 96 { return; }
    steps++;
    let n: const Node& = p.nodes[id];
    if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE {
        var cap = node_captures(p, id);
        while cap >= 0 {
            if p.nodes[cap].symbol == sym {
                escaped = true;
                return;
            }
            cap = p.nodes[cap].next;
        }
        return;
    }
    if n.kind == N_BLOCK {
        var at = n.first;
        while at >= 0 && !escaped {
            perf_scratch_scan_node(
                p,
                c,
                perf_statement(p, at),
                sym,
                grown,
                escaped,
                steps,
                depth + 1
            );
            if perf_stops(p, c, at) { break; }
            at = p.nodes[at].next;
        }
        if n.right >= 0 && !escaped {
            perf_scratch_scan_node(p, c, n.right, sym, grown, escaped, steps, depth + 1);
        }
        return;
    }
    if n.kind == N_IF {
        perf_scratch_scan_node(p, c, n.left, sym, grown, escaped, steps, depth + 1);
        let truth = perf_truth(p, c, n.left);
        if truth != 0 && n.right >= 0 {
            perf_scratch_scan_node(p, c, n.right, sym, grown, escaped, steps, depth + 1);
        }
        if truth != 1 && n.third >= 0 {
            perf_scratch_scan_node(p, c, n.third, sym, grown, escaped, steps, depth + 1);
        }
        return;
    }
    if n.kind == N_FOR || n.kind == N_WHILE || n.kind == N_LOOP {
        perf_scratch_scan_node(p, c, n.left, sym, grown, escaped, steps, depth + 1);
        var visits = 2;
        if n.kind == N_FOR {
            visits = perf_trips(p, c, n.left);
        }
        if n.kind == N_WHILE && perf_truth(p, c, n.left) == 0 { visits = 0; }
        if visits != 0 && n.right >= 0 {
            perf_scratch_scan_node(p, c, n.right, sym, grown, escaped, steps, depth + 1);
        }
        return;
    }
    if n.kind == N_MATCH {
        perf_scratch_scan_node(p, c, n.left, sym, grown, escaped, steps, depth + 1);
        let const_scrut = perf_constant(p, c, n.left).valid;
        var a = n.first;
        while a >= 0 && !escaped {
            let arm: const Node& = p.nodes[a];
            if arm.kind == N_ARM {
                if arm.third >= 0 {
                    perf_scratch_scan_node(p, c, arm.third, sym, grown, escaped, steps, depth + 1);
                    if escaped { return; }
                    if perf_truth(p, c, arm.third) == 0 {
                        a = arm.next;
                        continue;
                    }
                }
                if const_scrut {
                    if perf_contains_sym(p, arm.right, sym) {
                        escaped = true;
                        return;
                    }
                } else {
                    perf_scratch_scan_node(p, c, arm.right, sym, grown, escaped, steps, depth + 1);
                }
            }
            a = arm.next;
        }
        return;
    }
    if n.kind == N_BINARY && (n.integer == T_ANDAND || n.integer == T_OROR) {
        perf_scratch_scan_node(p, c, n.left, sym, grown, escaped, steps, depth + 1);
        let truth = perf_truth(p, c, n.left);
        if n.integer == T_ANDAND && truth == 0 || n.integer == T_OROR && truth == 1 {
            return;
        }
        perf_scratch_scan_node(p, c, n.right, sym, grown, escaped, steps, depth + 1);
        return;
    }
    if n.kind == N_RETURN || n.kind == N_BREAK {
        var a = if n.kind == N_RETURN { n.first } else { n.left };
        while a >= 0 {
            if perf_root_symbol(p, a) == sym {
                escaped = true;
                return;
            }
            a = if n.kind == N_RETURN { p.nodes[a].next } else { -1 };
        }
    } else if n.kind == N_ASSIGN {
        if perf_root_symbol(p, n.right) == sym {
            escaped = true;
            return;
        }
    } else if n.kind == N_MULTI_ASSIGN {
        var a = n.right;
        while a >= 0 {
            if perf_root_symbol(p, a) == sym {
                escaped = true;
                return;
            }
            a = p.nodes[a].next;
        }
    } else if n.kind == N_RECORD || n.kind == N_TUPLE || n.kind == N_ARRAY || n.kind == N_FILL {
        var a = n.first;
        while a >= 0 {
            let item = if p.nodes[a].kind == N_BINDING { p.nodes[a].right } else { a };
            if perf_root_symbol(p, item) == sym {
                escaped = true;
                return;
            }
            a = p.nodes[a].next;
        }
        if n.kind == N_FILL && perf_root_symbol(p, n.right) == sym {
            escaped = true;
            return;
        }
    } else if n.kind == N_CALL && n.symbol >= 0 {
        let callee: const Symbol& = p.symbols[n.symbol];
        if (callee.flags & S_BUILTIN) != 0 {
            let bi = callee.index;
            if perf_root_symbol(p, n.first) == sym {
                if bi == 24 || bi == 25 || bi == 2 {
                    grown = true;
                } else if bi == 28 {
                    let sz = perf_second(p, id);
                    if sz >= 0 && !perf_number(p, sz, 0) {
                        grown = true;
                    }
                }
            }
            if (bi == 24 || bi == 25) && n.first >= 0 {
                let arg = p.nodes[n.first].next;
                if arg >= 0 && perf_root_symbol(p, arg) == sym {
                    escaped = true;
                    return;
                }
            }
        } else if n.type_id >= 0 {
            let rt: const Type& = p.types[n.type_id];
            if rt.kind == TY_REF || rt.kind == TY_SLICE {
                var arg = n.first;
                while arg >= 0 {
                    if perf_root_symbol(p, arg) == sym {
                        escaped = true;
                        return;
                    }
                    arg = p.nodes[arg].next;
                }
            }
        }
    }
    if n.left >= 0 {
        perf_scratch_scan_node(p, c, n.left, sym, grown, escaped, steps, depth + 1);
    }
    if n.right >= 0 {
        perf_scratch_scan_node(p, c, n.right, sym, grown, escaped, steps, depth + 1);
    }
    if n.third >= 0 {
        perf_scratch_scan_node(p, c, n.third, sym, grown, escaped, steps, depth + 1);
    }
    var child = n.first;
    while child >= 0 && !escaped {
        perf_scratch_scan_node(p, c, child, sym, grown, escaped, steps, depth + 1);
        child = p.nodes[child].next;
    }
}

fn perf_scratch_usage(p: Program&, c: Checker&, decl_id: i64, sym: i64) -> bool, bool {
    var grown = false;
    var escaped = false;
    var steps = 0;
    var stmt = p.nodes[decl_id].next;
    while stmt >= 0 && !escaped && steps < 4096 {
        perf_scratch_scan_node(p, c, perf_statement(p, stmt), sym, grown, escaped, steps, 0);
        if perf_stops(p, c, stmt) { break; }
        stmt = p.nodes[stmt].next;
    }
    if steps >= 4096 { return false, true; }
    return grown, escaped;
}

// Check whether any reachable node inside `node_id` contains an early exit
// targeting the enclosing loop (`continue`, `break` at loop_depth==0, or `return`).
recursive fn perf_has_early_loop_exit(
    p: Program&,
    c: Checker&,
    node_id: i64,
    inner_loop_depth: i64,
    depth: i64 = 0
) -> bool {
    if node_id < 0 || depth > 64 { return false; }
    let n: const Node& = p.nodes[node_id];
    if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE { return false; }
    if n.kind == N_RETURN { return true; }
    if (n.kind == N_CONTINUE || n.kind == N_BREAK) && inner_loop_depth == 0 {
        return true;
    }
    if n.kind == N_BLOCK {
        var at = n.first;
        while at >= 0 {
            if perf_has_early_loop_exit(
                p,
                c,
                perf_statement(p, at),
                inner_loop_depth,
                depth + 1
            ) {
                return true;
            }
            if perf_stops(p, c, at) { return false; }
            at = p.nodes[at].next;
        }
        return n.right >= 0 &&
            perf_has_early_loop_exit(p, c, n.right, inner_loop_depth, depth + 1);
    }
    if n.kind == N_IF {
        if perf_has_early_loop_exit(p, c, n.left, inner_loop_depth, depth + 1) { return true; }
        let truth = perf_truth(p, c, n.left);
        if truth != 0 &&
            n.right >= 0 &&
            perf_has_early_loop_exit(p, c, n.right, inner_loop_depth, depth + 1) {
            return true;
        }
        if truth != 1 &&
            n.third >= 0 &&
            perf_has_early_loop_exit(p, c, n.third, inner_loop_depth, depth + 1) {
            return true;
        }
        return false;
    }
    if n.kind == N_FOR || n.kind == N_WHILE || n.kind == N_LOOP {
        if perf_has_early_loop_exit(p, c, n.left, inner_loop_depth, depth + 1) { return true; }
        var visits = 2;
        if n.kind == N_FOR {
            visits = perf_trips(p, c, n.left);
        }
        if n.kind == N_WHILE && perf_truth(p, c, n.left) == 0 { visits = 0; }
        if visits != 0 &&
            n.right >= 0 &&
            perf_has_early_loop_exit(p, c, n.right, inner_loop_depth + 1, depth + 1) {
            return true;
        }
        return false;
    }
    if n.kind == N_BINARY && (n.integer == T_ANDAND || n.integer == T_OROR) {
        if perf_has_early_loop_exit(p, c, n.left, inner_loop_depth, depth + 1) { return true; }
        let truth = perf_truth(p, c, n.left);
        if n.integer == T_ANDAND && truth == 0 || n.integer == T_OROR && truth == 1 {
            return false;
        }
        return perf_has_early_loop_exit(p, c, n.right, inner_loop_depth, depth + 1);
    }
    if n.kind == N_MATCH {
        if perf_has_early_loop_exit(p, c, n.left, inner_loop_depth, depth + 1) { return true; }
        var a = n.first;
        while a >= 0 {
            let arm: const Node& = p.nodes[a];
            if arm.kind == N_ARM {
                if arm.third >= 0 {
                    if perf_has_early_loop_exit(p, c, arm.third, inner_loop_depth, depth + 1) {
                        return true;
                    }
                    if perf_truth(p, c, arm.third) == 0 {
                        a = arm.next;
                        continue;
                    }
                }
                if perf_has_early_loop_exit(p, c, arm.right, inner_loop_depth, depth + 1) {
                    return true;
                }
            }
            a = arm.next;
        }
        return false;
    }
    if n.left >= 0 && perf_has_early_loop_exit(p, c, n.left, inner_loop_depth, depth + 1) {
        return true;
    }
    if n.right >= 0 && perf_has_early_loop_exit(p, c, n.right, inner_loop_depth, depth + 1) {
        return true;
    }
    if n.third >= 0 && perf_has_early_loop_exit(p, c, n.third, inner_loop_depth, depth + 1) {
        return true;
    }
    var child = n.first;
    while child >= 0 {
        if perf_has_early_loop_exit(p, c, child, inner_loop_depth, depth + 1) { return true; }
        child = p.nodes[child].next;
    }
    return false;
}

// Check whether `sym` escapes or is mutated/rebound anywhere in `node_id`.
fn perf_pool_handle_escapes(p: const Program&, node_id: i64, sym: i64) -> bool {
    var stack: i64[>..] = [node_id];
    var steps = 0;
    while stack.len > 0 && steps < 2048 {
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
        if n.kind == N_RETURN || n.kind == N_BREAK {
            var a = if n.kind == N_RETURN { n.first } else { n.left };
            while a >= 0 {
                if perf_root_symbol(p, a) == sym { return true; }
                a = if n.kind == N_RETURN { p.nodes[a].next } else { -1 };
            }
        } else if n.kind == N_ASSIGN {
            // Reassigning/rebinding the handle itself, or storing the handle anywhere.
            if n.left >= 0 && p.nodes[n.left].kind == N_NAME && p.nodes[n.left].symbol == sym {
                return true;
            }
            if n.right >= 0 &&
                perf_root_symbol(p, n.right) == sym &&
                p.nodes[n.right].kind != N_INDEX &&
                !(p.nodes[n.right].kind == N_CALL && perf_builtin(p, n.right, 21)) {
                return true;
            }
        } else if n.kind == N_MULTI_ASSIGN {
            return true;
        } else if n.kind == N_RECORD || n.kind == N_TUPLE || n.kind == N_ARRAY || n.kind == N_FILL {
            var a = n.first;
            while a >= 0 {
                let item = if p.nodes[a].kind == N_BINDING { p.nodes[a].right } else { a };
                if perf_root_symbol(p, item) == sym && p.nodes[item].kind != N_INDEX {
                    return true;
                }
                a = p.nodes[a].next;
            }
            if n.kind == N_FILL &&
                perf_root_symbol(p, n.right) == sym &&
                p.nodes[n.right].kind != N_INDEX {
                return true;
            }
        } else if n.kind == N_CALL {
            // Allow `.len` (21) and bulk overwrites (`move_from` 40, `copy_from`, `fill`).
            let ok_call = perf_builtin(p, id, 21) ||
                perf_builtin(p, id, 40) ||
                perf_call(p, id) &&
                (token_text(p, n.token) == "copy_from" || token_text(p, n.token) == "fill");
            if !ok_call {
                var a = n.first;
                while a >= 0 {
                    if p.nodes[a].kind != N_INDEX && perf_root_symbol(p, a) == sym {
                        return true;
                    }
                    a = p.nodes[a].next;
                }
            }
        }
        perf_push_all_children(p, id, stack);
    }
    return steps >= 2048;
}

fn perf_contains_sym(p: const Program&, root_id: i64, sym: i64) -> bool {
    var stack: i64[>..] = [root_id];
    var steps = 0;
    while stack.len > 0 && steps < 2048 {
        steps++;
        let id = stack.pop();
        if id < 0 { continue; }
        let n: const Node& = p.nodes[id];
        if n.kind == N_NAME && n.symbol == sym { return true; }
        if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE { continue; }
        perf_push_all_children(p, id, stack);
    }
    return steps >= 2048;
}

// Check that every element read from a slice_pool slice between decl_id and
// free_call is preceded by an unconditional plain write (so hoisting the
// allocation does not observe stale data from a previous iteration).
fn perf_slice_overwritten_before_read(
    p: Program&,
    c: Checker&,
    decl_id: i64,
    free_call: i64,
    sym: i64
) -> bool {
    var written: i64[>..] = [];
    var all_written = false;
    var stmt = p.nodes[decl_id].next;
    while stmt >= 0 && stmt != free_call {
        let cur = perf_statement(p, stmt);
        let st: const Node& = p.nodes[cur];
        // Direct plain overwrite `buf[const] = rhs` (rhs must not read unwritten buf).
        if st.kind == N_ASSIGN &&
            st.integer == T_ASSIGN &&
            st.left >= 0 &&
            p.nodes[st.left].kind == N_INDEX &&
            perf_binding(p, p.nodes[st.left].left, sym) {
            if !all_written && perf_contains_sym(p, st.right, sym) { return false; }
            let kc = perf_constant(p, c, p.nodes[st.left].right);
            if kc.valid && kc.value >= 0 {
                var known = false;
                for w in written {
                    if w == kc.value {
                        known = true;
                        break;
                    }
                }
                if !known { written.push(kc.value); }
            }
            stmt = p.nodes[stmt].next;
            continue;
        }
        // Full slice overwrite via `fill(buf, v)`, `buf.copy_from(src)`, `buf.move_from(src)`.
        if st.kind == N_CALL &&
            (perf_builtin(p, cur, 40) ||
                perf_call(p, cur) &&
                (token_text(p, st.token) == "copy_from" || token_text(p, st.token) == "fill")) &&
            perf_binding(p, perf_borrowed_place(p, cur), sym) {
            let src = perf_second(p, cur);
            if !all_written && src >= 0 && perf_contains_sym(p, src, sym) { return false; }
            all_written = true;
            stmt = p.nodes[stmt].next;
            continue;
        }
        // Otherwise inspect every read of `sym` in this statement.
        if !all_written && perf_contains_sym(p, cur, sym) {
            var stack: i64[>..] = [cur];
            var steps = 0;
            while stack.len > 0 && steps < 2048 {
                steps++;
                let id = stack.pop();
                if id < 0 { continue; }
                let n: const Node& = p.nodes[id];
                if n.kind == N_ASSIGN &&
                    n.integer != T_ASSIGN &&
                    n.left >= 0 &&
                    p.nodes[n.left].kind == N_INDEX &&
                    perf_binding(p, p.nodes[n.left].left, sym) {
                    // Compound assignment (`buf[0] += 1`) reads before writing!
                    let kc = perf_constant(p, c, p.nodes[n.left].right);
                    var ok = false;
                    if kc.valid {
                        for w in written {
                            if w == kc.value {
                                ok = true;
                                break;
                            }
                        }
                    }
                    if !ok { return false; }
                } else if n.kind == N_INDEX && perf_binding(p, n.left, sym) {
                    let kc = perf_constant(p, c, n.right);
                    var ok = false;
                    if kc.valid {
                        for w in written {
                            if w == kc.value {
                                ok = true;
                                break;
                            }
                        }
                    }
                    if !ok { return false; }
                    if n.right >= 0 { stack.push(n.right); }
                    continue;
                } else if n.kind == N_CALL &&
                    perf_builtin(p, id, 21) &&
                    perf_binding(p, n.first, sym) {
                    // Reading `buf.len` does not read element contents.
                    continue;
                } else if n.kind == N_NAME && n.symbol == sym {
                    // Any other direct use of `buf` (slicing, passing to helper, etc.).
                    return false;
                }
                perf_push_all_children(p, id, stack);
            }
            if steps >= 2048 { return false; }
        }
        stmt = p.nodes[stmt].next;
    }
    return true;
}

// Find a matching release call that post-dominates decl_id on every continuing
// path in the same block, with no escape and no use after free.
fn perf_find_pool_free(
    p: Program&,
    c: Checker&,
    decl_id: i64,
    alloc_id: i64,
    src: i64,
    is_slice_pool: bool
) -> i64 {
    let sym = p.nodes[decl_id].symbol;
    let pool = perf_borrowed_place(p, alloc_id);
    if sym < 0 || pool < 0 { return -1; }
    var free_call = -1;
    var stmt = p.nodes[decl_id].next;
    while stmt >= 0 {
        let st: const Node& = p.nodes[stmt];
        if st.kind == N_CALL {
            let name = perf_callee_in(p, src, stmt);
            let match_free = if is_slice_pool {
                name == "free_slice" || name == "release"
            } else {
                name == "free" || name == "free_ref" || name == "release"
            };
            if match_free &&
                perf_same_place(p, pool, perf_borrowed_place(p, stmt)) &&
                perf_binding(p, perf_second(p, stmt), sym) {
                free_call = stmt;
                break;
            }
        }
        if perf_has_early_loop_exit(p, c, perf_statement(p, stmt), 0) { return -1; }
        if perf_pool_handle_escapes(p, stmt, sym) { return -1; }
        stmt = st.next;
    }
    if free_call < 0 { return -1; }
    // Handle must not be used after release in the same block.
    var after = p.nodes[free_call].next;
    while after >= 0 {
        if perf_contains_sym(p, after, sym) { return -1; }
        after = p.nodes[after].next;
    }
    if is_slice_pool && !perf_slice_overwritten_before_read(p, c, decl_id, free_call, sym) {
        return -1;
    }
    return free_call;
}

recursive fn perf_walk_scratch_stdlib(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    std_src: const PerfStdSources&,
    node_id: i64,
    loop_id: i64,
    seen_tok: bool[>..]&,
    rows: LintRow[>..]&,
    depth: i64
) {
    if node_id < 0 || depth > 96 { return; }
    let n: const Node& = p.nodes[node_id];
    if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE { return; }
    if n.kind == N_VARIABLE && (n.flags & F_CONST) != 0 { return; }

    if n.kind == N_BLOCK {
        var at = n.first;
        while at >= 0 {
            let cur = perf_statement(p, at);
            let st: const Node& = p.nodes[cur];
            if loop_id >= 0 &&
                st.kind == N_VARIABLE &&
                st.token >= 0 &&
                !seen_tok[st.token] &&
                (st.flags & (F_CHECKED | F_SYNTHETIC)) == F_CHECKED &&
                !p.sources[p.tokens[st.token].source].library {
                // Rule: loop-scratch-buffer
                if perf_scratch_growable_decl(p, cur) {
                    let grown, escaped = perf_scratch_usage(p, c, cur, st.symbol);
                    if grown && !escaped {
                        seen_tok[st.token] = true;
                        perf_note(
                            p,
                            rows,
                            st.token,
                            "loop-scratch-buffer",
                            "This growable local buffer is reinitialized and grown on every loop iteration without escaping. Hoist it before the loop and call clear() each iteration."
                        );
                        rows[rows.len - 1].evidence = PerfEvidence {
                            token: p.nodes[loop_id].token,
                            fact: "growable scratch buffer reinitialized per loop iteration"
                        };
                    }
                }
                // Rule: loop-pool-churn
                if st.first < 0 && st.right >= 0 && p.nodes[st.right].kind == N_CALL {
                    let alloc = st.right;
                    let alloc_tok = p.nodes[alloc].token;
                    if alloc_tok >= 0 && !seen_tok[alloc_tok] {
                        let sp_name = perf_callee_in(p, std_src.slice_pool_src, alloc);
                        if sp_name == "alloc_slice" || sp_name == "take_slice" {
                            let sz = perf_second(p, alloc);
                            if sz >= 0 &&
                                !perf_number(p, sz, 0) &&
                                perf_loop_invariant_scalar(p, scopes, owner, loop_id, sz) {
                                let free_call = perf_find_pool_free(
                                    p,
                                    c,
                                    cur,
                                    alloc,
                                    std_src.slice_pool_src,
                                    true
                                );
                                if free_call >= 0 && p.nodes[free_call].token >= 0 {
                                    seen_tok[alloc_tok] = true;
                                    perf_note(
                                        p,
                                        rows,
                                        alloc_tok,
                                        "loop-pool-churn",
                                        "This fixed-size slice_pool allocation is freed on every path in the same loop iteration. Hoist the allocation before the loop, overwrite or reset elements on reuse, and free it after."
                                    );
                                    rows[rows.len - 1].evidence = PerfEvidence {
                                        token: p.nodes[free_call].token,
                                        fact: "pool allocation released in the same loop iteration",
                                        receiver: perf_borrowed_place(p, alloc)
                                    };
                                }
                            }
                        } else {
                            let sl_name = perf_callee_in(p, std_src.slot_pool_src, alloc);
                            if sl_name == "alloc_index" ||
                                sl_name == "alloc_ref" ||
                                sl_name == "take" {
                                let free_call = perf_find_pool_free(
                                    p,
                                    c,
                                    cur,
                                    alloc,
                                    std_src.slot_pool_src,
                                    false
                                );
                                if free_call >= 0 && p.nodes[free_call].token >= 0 {
                                    seen_tok[alloc_tok] = true;
                                    perf_note(
                                        p,
                                        rows,
                                        alloc_tok,
                                        "loop-pool-churn",
                                        "This slot_pool slot is allocated and freed on every path in the same loop iteration. Hoist the slot or use a local variable to avoid repeated freelist traffic."
                                    );
                                    rows[rows.len - 1].evidence = PerfEvidence {
                                        token: p.nodes[free_call].token,
                                        fact: "pool allocation released in the same loop iteration",
                                        receiver: perf_borrowed_place(p, alloc)
                                    };
                                }
                            }
                        }
                    }
                }
            }
            perf_walk_scratch_stdlib(
                p,
                c,
                scopes,
                owner,
                std_src,
                cur,
                loop_id,
                seen_tok,
                rows,
                depth + 1
            );
            if perf_stops(p, c, at) { break; }
            at = p.nodes[at].next;
        }
        if n.right >= 0 {
            perf_walk_scratch_stdlib(
                p,
                c,
                scopes,
                owner,
                std_src,
                n.right,
                loop_id,
                seen_tok,
                rows,
                depth + 1
            );
        }
        return;
    }

    if n.kind == N_IF {
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.left,
            loop_id,
            seen_tok,
            rows,
            depth + 1
        );
        let truth = perf_truth(p, c, n.left);
        if truth != 0 && n.right >= 0 {
            perf_walk_scratch_stdlib(
                p,
                c,
                scopes,
                owner,
                std_src,
                n.right,
                loop_id,
                seen_tok,
                rows,
                depth + 1
            );
        }
        if truth != 1 && n.third >= 0 {
            perf_walk_scratch_stdlib(
                p,
                c,
                scopes,
                owner,
                std_src,
                n.third,
                loop_id,
                seen_tok,
                rows,
                depth + 1
            );
        }
        return;
    }

    if n.kind == N_FOR || n.kind == N_WHILE || n.kind == N_LOOP {
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.left,
            loop_id,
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
        let repeat = visits > 1 && (p.nodes[n.right].flags & F_DIVERGES) == 0;
        let next_loop = if repeat { node_id } else { loop_id };
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.right,
            next_loop,
            seen_tok,
            rows,
            depth + 1
        );
        return;
    }

    if n.kind == N_MATCH {
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.left,
            loop_id,
            seen_tok,
            rows,
            depth + 1
        );
        if perf_constant(p, c, n.left).valid { return; }
        var a = n.first;
        while a >= 0 {
            let arm: const Node& = p.nodes[a];
            if arm.kind == N_ARM && arm.third < 0 {
                perf_walk_scratch_stdlib(
                    p,
                    c,
                    scopes,
                    owner,
                    std_src,
                    arm.right,
                    loop_id,
                    seen_tok,
                    rows,
                    depth + 1
                );
            }
            a = arm.next;
        }
        return;
    }

    if loop_id >= 0 &&
        n.kind == N_CALL &&
        n.token >= 0 &&
        !seen_tok[n.token] &&
        !p.sources[p.tokens[n.token].source].library {
        // Rule: loop-regex-compile (1-argument pure overload only; exclude compile(pat, err))
        if perf_callee_in(p, std_src.regex_src, node_id) == "compile" &&
            n.first >= 0 &&
            p.nodes[n.first].next < 0 &&
            perf_loop_invariant_slice(p, scopes, owner, loop_id, n.first) {
            seen_tok[n.token] = true;
            perf_note(
                p,
                rows,
                n.token,
                "loop-regex-compile",
                "regex::compile builds a pattern automaton from a loop-invariant pattern on every iteration. Compile the Regex once before the loop and reuse it."
            );
            rows[rows.len - 1].evidence = PerfEvidence {
                token: p.nodes[loop_id].token,
                fact: "regex compiled from loop-invariant pattern inside loop",
                input: n.first
            };
        } else if perf_callee_in(p, std_src.json_src, node_id) == "parse" &&
            perf_loop_invariant_slice(p, scopes, owner, loop_id, n.first) {
            // Rule: loop-json-parse
            seen_tok[n.token] = true;
            perf_note(
                p,
                rows,
                n.token,
                "loop-json-parse",
                "json::parse reparses the same loop-invariant byte slice on every iteration. Parse the document once before the loop and query the parsed tree inside."
            );
            rows[rows.len - 1].evidence = PerfEvidence {
                token: p.nodes[loop_id].token,
                fact: "json parsed from loop-invariant input inside loop",
                input: n.first
            };
        } else if perf_callee_in(p, std_src.csv_src, node_id) == "each_record" &&
            perf_loop_invariant_slice(p, scopes, owner, loop_id, n.first) {
            // Rule: loop-csv-parse
            seen_tok[n.token] = true;
            perf_note(
                p,
                rows,
                n.token,
                "loop-csv-parse",
                "csv::each_record rescans the same loop-invariant CSV text on every iteration. Parse or index the records once before the loop."
            );
            rows[rows.len - 1].evidence = PerfEvidence {
                token: p.nodes[loop_id].token,
                fact: "csv parsed from loop-invariant input inside loop",
                input: n.first
            };
        }
    }

    if n.kind == N_BINARY && (n.integer == T_ANDAND || n.integer == T_OROR) {
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.left,
            loop_id,
            seen_tok,
            rows,
            depth + 1
        );
        let truth = perf_truth(p, c, n.left);
        if n.integer == T_ANDAND && truth == 0 || n.integer == T_OROR && truth == 1 {
            return;
        }
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.right,
            loop_id,
            seen_tok,
            rows,
            depth + 1
        );
        return;
    }

    if n.left >= 0 {
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.left,
            loop_id,
            seen_tok,
            rows,
            depth + 1
        );
    }
    if n.right >= 0 {
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.right,
            loop_id,
            seen_tok,
            rows,
            depth + 1
        );
    }
    if n.third >= 0 {
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            n.third,
            loop_id,
            seen_tok,
            rows,
            depth + 1
        );
    }
    var child = n.first;
    while child >= 0 {
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            owner,
            std_src,
            child,
            loop_id,
            seen_tok,
            rows,
            depth + 1
        );
        child = p.nodes[child].next;
    }
}

fn perf_scratch_and_stdlib(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    walked: const bool[:],
    rows: LintRow[>..]&
) {
    let std_src = PerfStdSources {
        regex_src: perf_stdlib_source(p, "regex.goose", PERF_REGEX_SHA),
        json_src: perf_stdlib_source(p, "json.goose", PERF_JSON_SHA),
        csv_src: perf_stdlib_source(p, "csv.goose", PERF_CSV_SHA),
        slice_pool_src: perf_stdlib_source(p, "slice_pool.goose", PERF_SLICE_POOL_SHA),
        slot_pool_src: perf_stdlib_source(p, "slot_pool.goose", PERF_SLOT_POOL_SHA),
    };
    var seen_tok: bool[>..] = [];
    seen_tok.resize(p.tokens.len, false);
    for &n, id in p.nodes {
        if n.kind != N_FUNCTION ||
            !walked[id] ||
            n.right < 0 ||
            n.token < 0 ||
            library_node(p, id) ||
            (n.flags & (F_CHECKED | F_REACHABLE | F_CORO | F_CORO_RESUME_FN | F_GENERIC | F_TRUSTED | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) {
            continue;
        }
        let origin = node_origin(p, id);
        if origin >= 0 && p.nodes[origin].third >= 0 { continue; }
        perf_walk_scratch_stdlib(
            p,
            c,
            scopes,
            id,
            std_src,
            n.right,
            -1,
            seen_tok,
            rows,
            0
        );
    }
}
