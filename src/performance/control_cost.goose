// Opt-in advice for scalar division cost inside loops, multi-exit defer
// duplication inside loops, and large coroutine locals kept live across yields.
import performance.flow;
import performance.bounds_layout;
import performance.scratch_stdlib;

fn perf_is_pow2(v: i64) -> bool {
    return v >= 2 && (v & (v - 1)) == 0;
}

fn perf_is_nonneg_for_counter(
    p: Program&,
    c: Checker&,
    sym: i64,
    loops: const i64[:]
) -> bool {
    if sym < 0 { return false; }
    for loop_id in loops {
        let ln: const Node& = p.nodes[loop_id];
        if ln.kind != N_FOR || ln.left < 0 { continue; }
        if ln.first >= 0 && p.nodes[ln.first].symbol == sym {
            let seq: const Node& = p.nodes[ln.left];
            if seq.kind == N_RANGE {
                let lo = perf_constant(p, c, seq.left);
                if lo.valid && lo.value >= 0 { return true; }
            } else if seq.type_id >= 0 && p.types[seq.type_id].kind == TY_INT {
                return true;
            }
        }
        if ln.first >= 0 {
            let second = p.nodes[ln.first].next;
            if second >= 0 && p.nodes[second].symbol == sym { return true; }
        }
    }
    return false;
}

// A single-fallthrough defer inside a loop lowers identically to placing its
// body at the end of the block. Only flag defer inside a loop when later
// reachable statements in its block introduce early exits (continue/break/return)
// that duplicate cleanup across multiple exit paths.
fn perf_defer_has_multi_exit(p: Program&, c: Checker&, defer_id: i64) -> bool {
    var stmt = p.nodes[defer_id].next;
    while stmt >= 0 {
        if perf_has_early_loop_exit(p, c, perf_statement(p, stmt), 0) { return true; }
        if perf_stops(p, c, stmt) { break; }
        stmt = p.nodes[stmt].next;
    }
    return false;
}

recursive fn perf_walk_control_cost(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    owner: i64,
    node_id: i64,
    loops: i64[>..]&,
    cond_in_loop: bool,
    seen_tok: bool[>..]&,
    rows: LintRow[>..]&,
    depth: i64
) {
    if node_id < 0 || depth > 96 { return; }
    let n: const Node& = p.nodes[node_id];
    if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE { return; }
    if n.kind == N_VARIABLE && (n.flags & F_CONST) != 0 { return; }

    if n.kind == N_BLOCK {
        var guarded = cond_in_loop;
        var at = n.first;
        while at >= 0 {
            let cur = perf_statement(p, at);
            let st: const Node& = p.nodes[cur];
            // Rule: loop-defer-unwind (only when subsequent exits duplicate cleanup)
            if loops.len > 0 &&
                st.kind == N_DEFER &&
                (st.flags & F_SYNTHETIC) == 0 &&
                st.token >= 0 &&
                !seen_tok[st.token] &&
                !p.sources[p.tokens[st.token].source].library &&
                perf_defer_has_multi_exit(p, c, cur) {
                let loop_id = loops[loops.len - 1];
                if p.nodes[loop_id].token >= 0 {
                    seen_tok[st.token] = true;
                    perf_note(
                        p,
                        rows,
                        st.token,
                        "loop-defer-unwind",
                        "Declaring defer inside a multi-exit loop body duplicates cleanup across continue, break, return, and fallthrough paths. Hoist cleanup outside the loop or reset explicitly at iteration start."
                    );
                    rows[rows.len - 1].evidence = PerfEvidence {
                        token: p.nodes[loop_id].token,
                        fact: "defer inside multi-exit loop duplicates cleanup on every exit path"
                    };
                }
            }
            perf_walk_control_cost(
                p,
                c,
                scopes,
                owner,
                cur,
                loops,
                guarded,
                seen_tok,
                rows,
                depth + 1
            );
            if loops.len > 0 &&
                st.kind == N_IF &&
                st.left >= 0 &&
                st.third < 0 &&
                st.right >= 0 &&
                (p.nodes[st.right].flags & F_DIVERGES) != 0 {
                guarded = true;
            }
            if perf_stops(p, c, at) { break; }
            at = p.nodes[at].next;
        }
        if n.right >= 0 {
            perf_walk_control_cost(
                p,
                c,
                scopes,
                owner,
                n.right,
                loops,
                guarded,
                seen_tok,
                rows,
                depth + 1
            );
        }
        return;
    }

    if n.kind == N_IF {
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.left,
            loops,
            cond_in_loop,
            seen_tok,
            rows,
            depth + 1
        );
        let truth = perf_truth(p, c, n.left);
        let arm_cond = cond_in_loop || loops.len > 0 && truth < 0;
        if truth != 0 && n.right >= 0 {
            perf_walk_control_cost(
                p,
                c,
                scopes,
                owner,
                n.right,
                loops,
                arm_cond,
                seen_tok,
                rows,
                depth + 1
            );
        }
        if truth != 1 && n.third >= 0 {
            perf_walk_control_cost(
                p,
                c,
                scopes,
                owner,
                n.third,
                loops,
                arm_cond,
                seen_tok,
                rows,
                depth + 1
            );
        }
        return;
    }

    if n.kind == N_FOR || n.kind == N_WHILE || n.kind == N_LOOP {
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.left,
            loops,
            cond_in_loop,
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
        if repeat { loops.push(node_id); }
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.right,
            loops,
            false,
            seen_tok,
            rows,
            depth + 1
        );
        if repeat { loops.pop(); }
        return;
    }

    if n.kind == N_MATCH {
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.left,
            loops,
            cond_in_loop,
            seen_tok,
            rows,
            depth + 1
        );
        if perf_constant(p, c, n.left).valid { return; }
        let arm_cond = cond_in_loop || loops.len > 0;
        var a = n.first;
        while a >= 0 {
            let arm: const Node& = p.nodes[a];
            if arm.kind == N_ARM && arm.third < 0 {
                perf_walk_control_cost(
                    p,
                    c,
                    scopes,
                    owner,
                    arm.right,
                    loops,
                    arm_cond,
                    seen_tok,
                    rows,
                    depth + 1
                );
            }
            a = arm.next;
        }
        return;
    }

    // Rules: signed-pow2-div and loop-invariant-div
    let is_divmod = (n.kind == N_BINARY && (n.integer == T_DIV || n.integer == T_MOD)) ||
        (n.kind == N_ASSIGN && (n.integer == T_DIVEQ || n.integer == T_MODEQ));
    if loops.len > 0 &&
        is_divmod &&
        n.token >= 0 &&
        !seen_tok[n.token] &&
        n.left >= 0 &&
        n.right >= 0 &&
        (n.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC)) == (F_CHECKED | F_REACHABLE) &&
        !p.sources[p.tokens[n.token].source].library {
        let ltid = p.nodes[n.left].type_id;
        let rtid = p.nodes[n.right].type_id;
        if ltid >= 0 &&
            rtid >= 0 &&
            p.types[ltid].kind == TY_INT &&
            p.types[ltid].storage == 0 &&
            p.types[rtid].kind == TY_INT &&
            p.types[rtid].storage == 0 {
            let loop_id = loops[loops.len - 1];
            let loop_tok = p.nodes[loop_id].token;
            let is_div = n.integer == T_DIV || n.integer == T_DIVEQ;
            let rhs_const = perf_constant(p, c, n.right);
            let lhs_const = perf_constant(p, c, n.left);
            if loop_tok >= 0 &&
                is_div &&
                rhs_const.valid &&
                perf_is_pow2(rhs_const.value) &&
                (p.types[ltid].flags & TF_UNSIGNED) == 0 &&
                !lhs_const.valid &&
                !(p.nodes[n.left].kind == N_NAME &&
                    perf_is_nonneg_for_counter(p, c, p.nodes[n.left].symbol, loops[..])) {
                seen_tok[n.token] = true;
                perf_note(
                    p,
                    rows,
                    n.token,
                    "signed-pow2-div",
                    "Signed integer division by a power of two inside a loop retains signed division fixup. If values are nonnegative, unsigned conversion or a right shift avoids division."
                );
                rows[rows.len - 1].evidence = PerfEvidence {
                    token: loop_tok,
                    fact: "signed division by power of two inside loop keeps signed division"
                };
            } else if loop_tok >= 0 &&
                !(rhs_const.valid && (rhs_const.value == 1 || perf_is_pow2(rhs_const.value))) &&
                !(rhs_const.valid && lhs_const.valid) {
                let rhs_nonzero = rhs_const.valid && rhs_const.value != 0;
                // Do not suggest hoisting a potentially trapping division out of
                // an inner guard (`if divisor != 0`, `if divisor == 0 { continue; }`).
                if rhs_nonzero || !cond_in_loop {
                    let rhs_inv = perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.right);
                    let lhs_inv = perf_loop_invariant_scalar(p, scopes, owner, loop_id, n.left);
                    if rhs_inv && (!rhs_const.valid || lhs_inv) {
                        seen_tok[n.token] = true;
                        perf_note(
                            p,
                            rows,
                            n.token,
                            "loop-invariant-div",
                            if lhs_inv {
                                "Both operands of this integer division or remainder are loop-invariant. Hoist the calculation under a non-empty loop guard, preserving zero-trip and divide-by-zero behavior."
                            } else {
                                "This loop repeats integer division or remainder by a runtime loop-invariant divisor. Hoist invariant work behind a non-empty loop guard or replace with an incremental counter where possible."
                            }
                        );
                        rows[rows.len - 1].evidence = PerfEvidence {
                            token: loop_tok,
                            fact: "integer division or remainder with loop-invariant divisor inside loop"
                        };
                    }
                }
            }
        }
    }

    if n.kind == N_BINARY && (n.integer == T_ANDAND || n.integer == T_OROR) {
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.left,
            loops,
            cond_in_loop,
            seen_tok,
            rows,
            depth + 1
        );
        let truth = perf_truth(p, c, n.left);
        if n.integer == T_ANDAND && truth == 0 || n.integer == T_OROR && truth == 1 {
            return;
        }
        let rhs_cond = cond_in_loop || loops.len > 0 && truth < 0;
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.right,
            loops,
            rhs_cond,
            seen_tok,
            rows,
            depth + 1
        );
        return;
    }

    if n.left >= 0 {
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.left,
            loops,
            cond_in_loop,
            seen_tok,
            rows,
            depth + 1
        );
    }
    if n.right >= 0 {
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.right,
            loops,
            cond_in_loop,
            seen_tok,
            rows,
            depth + 1
        );
    }
    if n.third >= 0 {
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            n.third,
            loops,
            cond_in_loop,
            seen_tok,
            rows,
            depth + 1
        );
    }
    var child = n.first;
    while child >= 0 {
        perf_walk_control_cost(
            p,
            c,
            scopes,
            owner,
            child,
            loops,
            cond_in_loop,
            seen_tok,
            rows,
            depth + 1
        );
        child = p.nodes[child].next;
    }
}

fn perf_coro_yield_inst(p: const Program&, frame_sym: i64) -> i64 {
    if frame_sym < 0 || frame_sym >= p.symbols.len { return -1; }
    var tid: i64 = p.symbols[frame_sym].type_id;
    while tid >= 0 && tid < p.types.len && p.types[tid].kind == TY_REF {
        tid = p.types[tid].element;
    }
    if tid < 0 || tid >= p.types.len { return -1; }
    return p.types[tid].coro_inst;
}

fn perf_mark_coro_type(p: const Program&, tid_in: i64, live_inst: bool[>..]&) {
    var tid = tid_in;
    while tid >= 0 && tid < p.types.len && p.types[tid].kind == TY_REF {
        tid = p.types[tid].element;
    }
    if tid >= 0 && tid < p.types.len {
        let inst = p.types[tid].coro_inst;
        if inst >= 0 && inst < live_inst.len {
            live_inst[inst] = true;
        }
    }
}

// Rule: coro-yield-live-frame
// Filter p.coro.kept records by coroutine instances actually reached from live
// walked code (including global coroutine frames resumed/iterated from live code,
// while excluding coroutines only constructed or resumed behind dead guards).
fn perf_coro_live_frames(
    p: const Program&,
    walked: const bool[:],
    rows: LintRow[>..]&
) {
    if p.coro.kept.len == 0 || p.coro.insts.len == 0 { return; }
    var live_inst: bool[>..] = [];
    live_inst.resize(p.coro.insts.len, false);
    if p.entry < 0 {
        for i in live_inst.len { live_inst[i] = true; }
    } else {
        for &n, id in p.nodes {
            if !walked[id] { continue; }
            if n.type_id >= 0 {
                perf_mark_coro_type(p, n.type_id, live_inst);
            }
            if n.kind == N_CALL {
                var arg = n.first;
                while arg >= 0 {
                    if p.nodes[arg].type_id >= 0 {
                        perf_mark_coro_type(p, p.nodes[arg].type_id, live_inst);
                    }
                    arg = p.nodes[arg].next;
                }
                if n.symbol >= 0 && (p.symbols[n.symbol].flags & S_FUNCTION) != 0 {
                    let cfn = p.symbols[n.symbol].node;
                    if cfn >= 0 &&
                        (p.nodes[cfn].flags & F_CORO_RESUME_FN) != 0 &&
                        p.nodes[cfn].first >= 0 {
                        perf_mark_coro_type(p, p.nodes[p.nodes[cfn].first].type_id, live_inst);
                    }
                }
            } else if n.kind == N_FUNCTION &&
                (n.flags & F_CORO_RESUME_FN) != 0 &&
                n.first >= 0 {
                perf_mark_coro_type(p, p.nodes[n.first].type_id, live_inst);
            } else if n.kind == N_FOR && n.left >= 0 && p.nodes[n.left].type_id >= 0 {
                perf_mark_coro_type(p, p.nodes[n.left].type_id, live_inst);
            }
        }
        // Propagate to nested coroutines called directly from live coroutines.
        var changed = true;
        var rounds = 0;
        while changed && rounds < 32 {
            changed = false;
            rounds++;
            for &y in p.coro.yields {
                let parent_inst = perf_coro_yield_inst(p, y.frame_sym);
                if parent_inst >= 0 &&
                    parent_inst < live_inst.len &&
                    live_inst[parent_inst] &&
                    y.for_call_inst >= 0 &&
                    y.for_call_inst < live_inst.len &&
                    !live_inst[y.for_call_inst] {
                    live_inst[y.for_call_inst] = true;
                    changed = true;
                }
            }
        }
    }

    var seen_var: bool[>..] = [];
    seen_var.resize(p.tokens.len, false);
    for &y in p.coro.yields {
        let inst = perf_coro_yield_inst(p, y.frame_sym);
        if inst < 0 || inst >= live_inst.len || !live_inst[inst] { continue; }
        let start = y.kept_start;
        let end = start + y.kept_len;
        if start < 0 || end > p.coro.kept.len { continue; }
        for ki in start..end {
            let kp: const CoroKept& = p.coro.kept[ki];
            // load_node < 0 marks a `var` coroutine parameter, not a local.
            if kp.load_node < 0 || kp.sym < 0 || kp.sym >= p.symbols.len || kp.store_node < 0 {
                continue;
            }
            let sym: const Symbol& = p.symbols[kp.sym];
            let vty = sym.type_id;
            if vty < 0 || vty >= p.types.len { continue; }
            let t: const Type& = p.types[vty];
            if t.size < 64 { continue; }
            let large_fixed = (t.kind == TY_ARRAY && t.array_kind == A_FIXED) ||
                (t.kind == TY_STRUCT &&
                    t.declaration >= 0 &&
                    p.nodes[t.declaration].kind == N_STRUCT &&
                    (p.nodes[t.declaration].flags & (F_CORO | F_ROOT)) == 0);
            if !large_fixed { continue; }
            let var_tok = if sym.node >= 0 && p.nodes[sym.node].token >= 0 {
                p.nodes[sym.node].token
            } else {
                sym.name_token
            };
            let yield_tok = p.nodes[kp.store_node].token;
            if var_tok < 0 ||
                var_tok >= seen_var.len ||
                yield_tok < 0 ||
                yield_tok >= p.tokens.len ||
                seen_var[var_tok] { continue; }
            let vsrc = p.tokens[var_tok].source;
            if p.sources[vsrc].library || p.tokens[yield_tok].source != vsrc { continue; }
            seen_var[var_tok] = true;
            perf_note(
                p,
                rows,
                var_tok,
                "coro-yield-live-frame",
                "This large local of at least 64 bytes stays live across a yield, bloating the saved coroutine frame. Narrow its scope before yield, recompute it after resuming, or store only the needed summary."
            );
            rows[rows.len - 1].evidence = PerfEvidence {
                token: yield_tok,
                fact: "large local stays live across yield and inflates the coroutine frame"
            };
        }
    }
}

fn perf_control_costs(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    walked: const bool[:],
    rows: LintRow[>..]&
) {
    perf_coro_live_frames(p, walked, rows);
    var seen_tok: bool[>..] = [];
    seen_tok.resize(p.tokens.len, false);
    var loops: i64[>..] = [];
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
        loops.clear();
        perf_walk_control_cost(
            p,
            c,
            scopes,
            id,
            n.right,
            loops,
            false,
            seen_tok,
            rows,
            0
        );
    }
}
