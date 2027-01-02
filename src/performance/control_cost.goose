// Opt-in advice for scalar division cost inside loops, per-iteration defer
// unwind bookkeeping, and large coroutine locals kept live across yields.
import performance.flow;
import performance.bounds_layout;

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

recursive fn perf_walk_control_cost(
    p: Program&,
    c: Checker&,
    scopes: const Scopes&,
    node_id: i64,
    loops: i64[>..]&,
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
            perf_walk_control_cost(p, c, scopes, cur, loops, seen_tok, rows, depth + 1);
            if perf_stops(p, c, at) { break; }
            at = p.nodes[at].next;
        }
        if n.right >= 0 {
            perf_walk_control_cost(p, c, scopes, n.right, loops, seen_tok, rows, depth + 1);
        }
        return;
    }

    if n.kind == N_IF {
        perf_walk_control_cost(p, c, scopes, n.left, loops, seen_tok, rows, depth + 1);
        let truth = perf_truth(p, c, n.left);
        if truth != 0 && n.right >= 0 {
            perf_walk_control_cost(p, c, scopes, n.right, loops, seen_tok, rows, depth + 1);
        }
        if truth != 1 && n.third >= 0 {
            perf_walk_control_cost(p, c, scopes, n.third, loops, seen_tok, rows, depth + 1);
        }
        return;
    }

    if n.kind == N_FOR || n.kind == N_WHILE || n.kind == N_LOOP {
        perf_walk_control_cost(p, c, scopes, n.left, loops, seen_tok, rows, depth + 1);
        var visits = 2;
        if n.kind == N_FOR {
            visits = perf_trips(p, c, n.left);
        }
        if n.kind == N_WHILE && perf_truth(p, c, n.left) == 0 { visits = 0; }
        if visits == 0 || n.right < 0 { return; }
        let repeat = visits > 1 && (p.nodes[n.right].flags & F_DIVERGES) == 0;
        if repeat { loops.push(node_id); }
        perf_walk_control_cost(p, c, scopes, n.right, loops, seen_tok, rows, depth + 1);
        if repeat { loops.pop(); }
        return;
    }

    if n.kind == N_MATCH {
        perf_walk_control_cost(p, c, scopes, n.left, loops, seen_tok, rows, depth + 1);
        if perf_constant(p, c, n.left).valid { return; }
        var a = n.first;
        while a >= 0 {
            let arm: const Node& = p.nodes[a];
            if arm.kind == N_ARM && arm.third < 0 {
                perf_walk_control_cost(p, c, scopes, arm.right, loops, seen_tok, rows, depth + 1);
            }
            a = arm.next;
        }
        return;
    }

    // Rule: loop-defer-unwind
    if loops.len > 0 &&
        n.kind == N_DEFER &&
        (n.flags & F_SYNTHETIC) == 0 &&
        n.token >= 0 &&
        !seen_tok[n.token] &&
        !p.sources[p.tokens[n.token].source].library {
        let loop_id = loops[loops.len - 1];
        if p.nodes[loop_id].token >= 0 {
            seen_tok[n.token] = true;
            perf_note(
                p,
                rows,
                n.token,
                "loop-defer-unwind",
                "Declaring defer inside a loop body adds per-iteration cleanup and unwind bookkeeping. Move cleanup outside the loop or run it explicitly before loop exits."
            );
            rows[rows.len - 1].evidence = PerfEvidence {
                token: p.nodes[loop_id].token,
                fact: "defer declared inside loop body adds per-iteration unwind work"
            };
        }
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
                let rhs_inv = perf_loop_invariant_scalar(p, scopes, loop_id, n.right);
                let lhs_inv = perf_loop_invariant_scalar(p, scopes, loop_id, n.left);
                if rhs_inv && (!rhs_const.valid || lhs_inv) {
                    seen_tok[n.token] = true;
                    perf_note(
                        p,
                        rows,
                        n.token,
                        "loop-invariant-div",
                        if lhs_inv {
                            "Both operands of this integer division or remainder are loop-invariant. Hoist the calculation before the loop to avoid repeating it."
                        } else {
                            "This loop repeats integer division or remainder by a runtime loop-invariant divisor. Hoist invariant work, precompute a scaled step, or replace with an incremental counter where possible."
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

    if n.kind == N_BINARY && (n.integer == T_ANDAND || n.integer == T_OROR) {
        perf_walk_control_cost(p, c, scopes, n.left, loops, seen_tok, rows, depth + 1);
        let truth = perf_truth(p, c, n.left);
        if n.integer == T_ANDAND && truth == 0 || n.integer == T_OROR && truth == 1 {
            return;
        }
        perf_walk_control_cost(p, c, scopes, n.right, loops, seen_tok, rows, depth + 1);
        return;
    }

    if n.left >= 0 {
        perf_walk_control_cost(p, c, scopes, n.left, loops, seen_tok, rows, depth + 1);
    }
    if n.right >= 0 {
        perf_walk_control_cost(p, c, scopes, n.right, loops, seen_tok, rows, depth + 1);
    }
    if n.third >= 0 {
        perf_walk_control_cost(p, c, scopes, n.third, loops, seen_tok, rows, depth + 1);
    }
    var child = n.first;
    while child >= 0 {
        perf_walk_control_cost(p, c, scopes, child, loops, seen_tok, rows, depth + 1);
        child = p.nodes[child].next;
    }
}

// Rule: coro-yield-live-frame
// Use the checker's own p.coro.kept table, which records every local
// assigned before a yield and read after it.
fn perf_coro_live_frames(p: const Program&, rows: LintRow[>..]&) {
    if p.coro.kept.len == 0 { return; }
    var seen_var: bool[>..] = [];
    seen_var.resize(p.tokens.len, false);
    for &y in p.coro.yields {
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
    perf_coro_live_frames(p, rows);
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
        perf_walk_control_cost(p, c, scopes, n.right, loops, seen_tok, rows, 0);
    }
}
