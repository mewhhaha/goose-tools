// Opt-in advice for per-iteration scratch buffers, loop-invariant stdlib
// parsing/compilation (regex, json, csv), and repeated pool alloc/free churn.
import performance.flow;
import performance.bounds_layout;

struct PerfStdSources {
    regex_src: i64 = -1,
    json_src: i64 = -1,
    csv_src: i64 = -1,
    slice_pool_src: i64 = -1,
    slot_pool_src: i64 = -1,
}

fn perf_stdlib_source(p: const Program&, filename: const u8[:]) -> i64 {
    for &s, i in p.sources {
        if !s.library { continue; }
        let path = source_path(p, i);
        if path == filename ||
            (path.len > filename.len &&
                path[path.len - filename.len - 1] == '/' &&
                ends_with(path, filename)) {
            return i;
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

// Inspect statements after decl_id in the same block:
// return (grown, escaped).
fn perf_scratch_usage(p: const Program&, decl_id: i64, sym: i64) -> bool, bool {
    var grown = false;
    var stack: i64[>..] = [];
    var stmt = p.nodes[decl_id].next;
    while stmt >= 0 {
        stack.push(stmt);
        stmt = p.nodes[stmt].next;
    }
    var steps = 0;
    while stack.len > 0 && steps < 4096 {
        steps++;
        let id = stack.pop();
        if id < 0 { continue; }
        let n: const Node& = p.nodes[id];
        if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE {
            var cap = node_captures(p, id);
            while cap >= 0 {
                if p.nodes[cap].symbol == sym { return false, true; }
                cap = p.nodes[cap].next;
            }
            continue;
        }
        if n.kind == N_RETURN || n.kind == N_BREAK {
            var a = if n.kind == N_RETURN { n.first } else { n.left };
            while a >= 0 {
                if perf_root_symbol(p, a) == sym { return false, true; }
                a = if n.kind == N_RETURN { p.nodes[a].next } else { -1 };
            }
        } else if n.kind == N_ASSIGN {
            if perf_root_symbol(p, n.right) == sym { return false, true; }
        } else if n.kind == N_MULTI_ASSIGN {
            var a = n.right;
            while a >= 0 {
                if perf_root_symbol(p, a) == sym { return false, true; }
                a = p.nodes[a].next;
            }
        } else if n.kind == N_RECORD || n.kind == N_TUPLE || n.kind == N_ARRAY || n.kind == N_FILL {
            var a = n.first;
            while a >= 0 {
                let item = if p.nodes[a].kind == N_BINDING { p.nodes[a].right } else { a };
                if perf_root_symbol(p, item) == sym { return false, true; }
                a = p.nodes[a].next;
            }
            if n.kind == N_FILL && perf_root_symbol(p, n.right) == sym { return false, true; }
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
                    if arg >= 0 && perf_root_symbol(p, arg) == sym { return false, true; }
                }
            } else if n.type_id >= 0 {
                let rt: const Type& = p.types[n.type_id];
                if rt.kind == TY_REF || rt.kind == TY_SLICE {
                    var arg = n.first;
                    while arg >= 0 {
                        if perf_root_symbol(p, arg) == sym { return false, true; }
                        arg = p.nodes[arg].next;
                    }
                }
            }
        }
        perf_push_all_children(p, id, stack);
    }
    if steps >= 4096 { return false, true; }
    return grown, false;
}

// Find a matching release call for a pool allocation in subsequent statements
// of the same block. Returns the release call node ID or -1.
fn perf_find_pool_free(
    p: const Program&,
    decl_id: i64,
    alloc_id: i64,
    src: i64,
    is_slice_pool: bool
) -> i64 {
    let sym = p.nodes[decl_id].symbol;
    let pool = perf_borrowed_place(p, alloc_id);
    if sym < 0 || pool < 0 { return -1; }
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
                return stmt;
            }
        }
        stmt = st.next;
    }
    return -1;
}

recursive fn perf_walk_scratch_stdlib(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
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
                    let grown, escaped = perf_scratch_usage(p, cur, st.symbol);
                    if grown && !escaped {
                        seen_tok[st.token] = true;
                        perf_note(
                            p,
                            rows,
                            st.token,
                            "loop-scratch-buffer",
                            "This growable local buffer is declared and grown on every loop iteration without escaping. Hoist the buffer before the loop and call clear() each iteration to reuse its storage."
                        );
                        rows[rows.len - 1].evidence = PerfEvidence {
                            token: p.nodes[loop_id].token,
                            fact: "growable scratch buffer allocated per loop iteration"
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
                                perf_loop_invariant_scalar(p, scopes, loop_id, sz) {
                                let free_call = perf_find_pool_free(
                                    p,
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
                                        "This fixed-size slice_pool allocation is freed in the same loop iteration. Hoist the allocation before the loop and free it after to avoid repeated span-tree work."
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
                                        "This slot_pool slot is allocated and freed in the same loop iteration. Hoist the slot or use a local variable to avoid repeated freelist traffic."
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
        // Rule: loop-regex-compile
        if perf_callee_in(p, std_src.regex_src, node_id) == "compile" &&
            perf_loop_invariant_slice(p, scopes, loop_id, n.first) {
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
            perf_loop_invariant_slice(p, scopes, loop_id, n.first) {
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
            perf_loop_invariant_slice(p, scopes, loop_id, n.first) {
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
        regex_src: perf_stdlib_source(p, "regex.goose"),
        json_src: perf_stdlib_source(p, "json.goose"),
        csv_src: perf_stdlib_source(p, "csv.goose"),
        slice_pool_src: perf_stdlib_source(p, "slice_pool.goose"),
        slot_pool_src: perf_stdlib_source(p, "slot_pool.goose"),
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
            std_src,
            n.right,
            -1,
            seen_tok,
            rows,
            0
        );
    }
}
