// Lower bounds for the work an edit would actually replace. These are
// admission tests only. Safety of every emitted edit is proved separately.
// Empty intervals, unresolved aliases and exhausted budgets mean "unknown".
import performance.context;
import performance.evidence;
import performance.shrink;
import performance.right;

let PERF_MAX: i64 = 9223372036854775807;

// Only the builtin with plain values. Every argument is visited for
// effects separately. User-defined formatting is not a length proof.
fn perf_print_values(p: const Program&, n: Node) -> bool {
    var a = n.first;
    while a >= 0 {
        let t = p.nodes[a].type_id;
        if t < TYPE_BOOL || t > TYPE_STRING { return false; }
        a = p.nodes[a].next;
    }
    return true;
}

fn perf_exact(value: i64) -> PerfBounds {
    if value < 0 { return PerfBounds {}; }
    return PerfBounds { low: value, high: value };
}

// No inference from a missing effect. Local mutations are deliberately
// absent from the checker summary and view effects need not be transitive.
// Check all arguments and every statement, including both arms and back
// edges, before carrying a length across an intervening operation.
recursive fn perf_keeps_length(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    depth: i64,
    fuel: i64&
) -> bool {
    if id < 0 { return true; }
    if depth <= 0 || fuel <= 0 { return false; }
    fuel--;
    let n = p.nodes[id];
    let k = n.kind;
    if (n.flags & (F_LINEAR_MOVE | F_DISPATCH | F_REFERENCE | F_RETURN_MOVE)) != 0 { return false; }
    if k == N_NAME ||
        k == N_INTEGER ||
        k == N_BOOL ||
        k == N_FLOAT ||
        k == N_STRING ||
        k == N_NULL ||
        k == N_CONTINUE ||
        k == N_EMPTY { return true; }
    if k == N_BLOCK ||
        k == N_CALL ||
        k == N_VARIABLE ||
        k == N_RETURN ||
        k == N_ARRAY ||
        k == N_FILL ||
        k == N_TUPLE ||
        k == N_RECORD {
        // [value; count] and [..capacity] can run code in any of
        // three positions. The value is in the ordinary element list.
        if (k == N_ARRAY || k == N_FILL) &&
            (!perf_keeps_length(p, x, n.right, depth - 1, fuel) ||
                !perf_keeps_length(p, x, n.third, depth - 1, fuel)) { return false; }
        if k == N_CALL && !x.links[id].query {
            if !perf_call(p, id) { return false; }
            let s = p.symbols[n.symbol];
            if (s.flags & S_BUILTIN) != 0 {
                if s.index == 0 {
                    if !perf_print_values(p, n) { return false; }
                } else if s.index == 40 {
                    // .move_from updates fixed-size elements, never the
                    // length. Exclude elements that can be descriptors.
                    let dst = perf_receiver(p, n.first);
                    if dst < 0 || !perf_movable_element(p, p.types[dst].element) { return false; }
                } else if s.index != 21 && s.index != 22 && s.index != 3 { return false; }
            } else {
                if (s.flags & (S_FUNCTION | S_EXTERN)) != S_FUNCTION || s.node < 0 { return false; }
                let f = p.nodes[s.node];
                if f.kind != N_FUNCTION ||
                    f.right < 0 ||
                    (f.flags & (F_CHECKED | F_RECURSIVE | F_CORO | F_TRUSTED | F_CHECKFREE | F_CAPTURE)) != F_CHECKED ||
                    !perf_keeps_length(p, x, f.right, depth - 1, fuel) { return false; }
            }
        }
        var a = if k == N_VARIABLE { n.right } else { n.first };
        while a >= 0 {
            if !perf_keeps_length(p, x, a, depth - 1, fuel) { return false; }
            a = p.nodes[a].next;
        }
        return k != N_BLOCK || perf_keeps_length(p, x, n.right, depth - 1, fuel);
    }
    if k == N_BINDING || k == N_DEFER {
        return perf_keeps_length(p, x, n.right, depth - 1, fuel);
    }
    if k == N_ASSIGN {
        if n.left < 0 { return false; }
        let ty = p.nodes[n.left].type_id;
        if !(ty >= TYPE_BOOL && ty <= TYPE_F64) && !perf_movable_element(p, ty) { return false; }
    } else if k == N_UNARY ||
        k == N_CAST ||
        k == N_EXPR_STMT ||
        k == N_MEMBER ||
        k == N_BREAK {
        return perf_keeps_length(p, x, n.left, depth - 1, fuel);
    } else if k != N_BINARY &&
        k != N_INDEX &&
        k != N_SLICE &&
        k != N_RANGE &&
        k != N_IF &&
        k != N_FOR &&
        k != N_WHILE &&
        k != N_LOOP {
        return false;
    }
    return perf_keeps_length(p, x, n.left, depth - 1, fuel) &&
        perf_keeps_length(p, x, n.right, depth - 1, fuel) &&
        ((k != N_IF && k != N_SLICE) || perf_keeps_length(p, x, n.third, depth - 1, fuel));
}

fn perf_stable_arguments(
    p: const Program&,
    x: const PerfContext&,
    call: i64,
    fuel: i64&
) -> bool {
    var a = p.nodes[call].first;
    while a >= 0 {
        if !perf_keeps_length(p, x, a, 16, fuel) { return false; }
        a = p.nodes[a].next;
    }
    return true;
}

// Join over every caller except checked literal dead arms, without
// assuming correlation between parameters. At least one call must remain.
// The caller's arguments must leave all lengths alone. A later argument
// can mutate storage even when the argument itself is a simple name.
recursive fn perf_argument_bounds(
    p: const Program&,
    x: const PerfContext&,
    symbol: i64,
    length: bool,
    depth: i64,
    fuel: i64&
) -> PerfBounds {
    let none = PerfBounds {};
    if depth <= 0 || fuel <= 0 { return none; }
    var edge = perf_incoming(p, x, p.symbols[symbol].owner);
    if edge < 0 { return none; }
    var span = PerfBounds { low: PERF_MAX, high: 0 };
    while edge >= 0 && fuel > 0 {
        fuel--;
        let call = x.callers[edge].id;
        edge = x.callers[edge].next;
        if perf_dead_arm(p, x, call) { continue; }
        let arg = perf_actual(p, call, symbol);
        if arg < 0 || !perf_stable_arguments(p, x, call, fuel) { return none; }
        let b = if length {
            perf_width(p, x, arg, call, depth - 1, fuel)
        } else {
            perf_amount(p, x, arg, call, depth - 1, fuel)
        };
        if b.high < b.low { return none; }
        span.low = min(span.low, b.low);
        span.high = max(span.high, b.high);
    }
    if fuel <= 0 || span.high < span.low { return none; }
    return span;
}

fn perf_interval(a: PerfBounds, op: i64, b: PerfBounds) -> PerfBounds {
    if a.high < a.low || b.high < b.low || a.low < 0 || b.low < 0 { return PerfBounds {}; }
    if op == T_PLUS && a.high <= PERF_MAX - b.high {
        return PerfBounds { low: a.low + b.low, high: a.high + b.high };
    }
    if op == T_MINUS && a.low >= b.high {
        return PerfBounds { low: a.low - b.high, high: a.high - b.low };
    }
    if op == T_MUL && (b.high == 0 || a.high <= PERF_MAX / b.high) {
        return PerfBounds { low: a.low * b.low, high: a.high * b.high };
    }
    if op == T_MOD && b.low > 0 {
        return PerfBounds { high: min(a.high, b.high - 1) };
    }
    return PerfBounds {};
}

recursive fn perf_amount(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    site: i64,
    depth: i64,
    fuel: i64&
) -> PerfBounds {
    let none = PerfBounds {};
    if id < 0 || depth <= 0 || fuel <= 0 { return none; }
    fuel--;
    let n = p.nodes[id];
    if n.type_id != TYPE_I64 ||
        (n.flags & (F_CHECKED | F_UNSIGNED | F_SYNTHETIC | F_DISPATCH | F_LINEAR_MOVE)) != F_CHECKED { return none; }
    if n.kind == N_INTEGER { return perf_exact(n.integer); }
    if perf_builtin(p, id, 21) {
        return perf_width(p, x, n.first, site, depth - 1, fuel);
    }
    if n.kind == N_BINARY {
        let a = perf_amount(p, x, n.left, site, depth - 1, fuel);
        let b = perf_amount(p, x, n.right, site, depth - 1, fuel);
        return perf_interval(a, n.integer, b);
    }
    if n.kind != N_NAME || n.symbol < 0 || x.changed[n.symbol] { return none; }
    let s = p.symbols[n.symbol];
    if s.node < 0 || s.type_id != TYPE_I64 { return none; }
    if s.flags == S_PARAMETER {
        return perf_argument_bounds(p, x, n.symbol, false, depth - 1, fuel);
    }
    if (s.flags & ~S_MUTABLE) != 0 { return none; }
    let d = p.nodes[s.node];
    if d.kind == N_VARIABLE &&
        d.symbol == n.symbol &&
        d.first < 0 &&
        (d.flags & (F_MULTI | F_REFERENCE | F_SYNTHETIC | F_REUSABLE)) == 0 {
        return perf_amount(p, x, d.right, s.node, depth - 1, fuel);
    }
    if d.kind != N_BINDING { return none; }
    let loop_id = x.links[s.node].parent;
    if loop_id < 0 { return none; }
    let loop_node = p.nodes[loop_id];
    if loop_node.kind != N_FOR ||
        loop_node.first != s.node ||
        d.next >= 0 ||
        loop_node.left < 0 ||
        (loop_node.flags & (F_REFERENCE | F_SYNTHETIC)) != 0 { return none; }
    let seq = p.nodes[loop_node.left];
    if seq.type_id != TYPE_I64 { return none; }
    if seq.kind == N_RANGE {
        let a = perf_amount(p, x, seq.left, loop_id, depth - 1, fuel);
        let b = perf_amount(p, x, seq.right, loop_id, depth - 1, fuel);
        if a.high < a.low || b.high <= a.low || (seq.flags & F_INCLUSIVE) != 0 { return none; }
        return PerfBounds { low: a.low, high: b.high - 1 };
    }
    let count = perf_amount(p, x, loop_node.left, loop_id, depth - 1, fuel);
    if count.high <= 0 { return none; }
    return PerfBounds { high: count.high - 1 };
}

// A dominating comparison can establish the floor even at an open entry
// point. Use the same true/false-edge proof as the shrink safety checks.
fn perf_guard_floor(p: const Program&, test: i64, value: i64, truth: bool) -> i64 {
    if test < 0 || p.nodes[test].kind != N_BINARY { return 0; }
    var right = p.nodes[test].right;
    if right >= 0 &&
        p.nodes[test].integer == T_ANDAND &&
        truth &&
        p.nodes[right].kind == N_BINARY {
        right = p.nodes[right].right;
    }
    if right < 0 || p.nodes[right].kind != N_INTEGER { return 0; }
    let v = p.nodes[right].integer;
    if v < 0 || v >= PERF_MAX { return 0; }
    if perf_at_least(p, test, value, v + 1, truth) { return v + 1; }
    if v > 0 && perf_at_least(p, test, value, v, truth) { return v; }
    return 0;
}

fn perf_plus_count(span: PerfBounds, added: i64) -> PerfBounds {
    // All lengths are nonnegative on a successful path. A push that
    // traps cannot reach the candidate. Never wrap a bound of our own.
    if span.high < span.low {
        return PerfBounds { low: added, high: PERF_MAX };
    }
    if span.low > PERF_MAX - added { return PerfBounds {}; }
    return PerfBounds {
        low: span.low + added,
        high: if span.high > PERF_MAX - added { PERF_MAX } else { span.high + added }
    };
}

// A resize on an independently allocated local cannot change this
// length. Still visit every argument. No such inference for two formal
// references, for copied descriptors, or for indirect/overloaded calls.
fn perf_fresh_buffer(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    if n.kind != N_NAME || n.symbol < 0 || !perf_grow(p, n.type_id) { return false; }
    let s = p.symbols[n.symbol];
    if s.flags != S_MUTABLE || s.type_id != n.type_id || s.node < 0 || s.owner < 0 { return false; }
    let d = p.nodes[s.node];
    return d.kind == N_VARIABLE &&
        d.symbol == n.symbol &&
        d.first < 0 &&
        d.right >= 0 &&
        (d.flags & (F_VAR | F_REFERENCE | F_LINEAR_MOVE | F_MULTI | F_SYNTHETIC | F_REUSABLE)) == F_VAR &&
        p.nodes[d.right].kind == N_ARRAY;
}

fn perf_other_buffer(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    at: i64,
    fuel: i64&
) -> bool {
    let n = p.nodes[at];
    if n.kind != N_CALL ||
        !perf_fresh_buffer(p, id) ||
        !perf_fresh_buffer(p, n.first) ||
        p.nodes[id].symbol == p.nodes[n.first].symbol ||
        !perf_call(p, at) { return false; }
    let s = p.symbols[n.symbol];
    if (s.flags & S_BUILTIN) == 0 || s.index < 24 || s.index > 29 { return false; }
    var arg = p.nodes[n.first].next;
    while arg >= 0 {
        if !perf_keeps_length(p, x, arg, 16, fuel) { return false; }
        arg = p.nodes[arg].next;
    }
    return true;
}

recursive fn perf_prior_width(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    site: i64,
    depth: i64,
    fuel: i64&
) -> PerfBounds {
    let n = p.nodes[id];
    var cursor = site;
    var added = 0;
    while cursor >= 0 && fuel > 0 && depth > 0 {
        fuel--;
        let link = x.links[cursor];
        if link.parent < 0 { break; }
        let parent = p.nodes[link.parent];
        if parent.kind == N_BLOCK {
            var at = link.previous;
            while at >= 0 && fuel > 0 {
                fuel--;
                let prev = p.nodes[at];
                if prev.kind == N_VARIABLE && prev.symbol == n.symbol && n.kind == N_NAME {
                    if prev.right < 0 ||
                        prev.first >= 0 ||
                        (prev.flags & (F_REUSABLE | F_REFERENCE | F_LINEAR_MOVE)) != 0 {
                        break;
                    }
                    let b = perf_width(p, x, prev.right, at, depth - 1, fuel);
                    return perf_plus_count(b, added);
                }
                // On fallthrough the original loop and any checked
                // bulk replacement add exactly the same count. Use the
                // receiver's binding and field chain, never its spelling.
                if prev.kind == N_FOR && x.links[at].bounded_growth > 0 {
                    let push = p.nodes[prev.right].first;
                    let count = x.links[at].bounded_growth as i64;
                    if count > 0 &&
                        count <= PERF_MAX - added &&
                        perf_same_place(p, id, p.nodes[push].first) {
                        added += count;
                        at = x.links[at].previous;
                        continue;
                    }
                }
                if prev.kind == N_CALL && perf_same_place(p, id, prev.first) {
                    if perf_builtin(p, at, 29) { return perf_exact(added); }
                    if perf_builtin(p, at, 28) {
                        let amount = perf_amount(p, x, perf_second(p, at), at, depth - 1, fuel);
                        return perf_plus_count(amount, added);
                    }
                    if perf_builtin(p, at, 24) &&
                        added < PERF_MAX &&
                        perf_keeps_length(p, x, perf_second(p, at), 16, fuel) {
                        added++;
                        at = x.links[at].previous;
                        continue;
                    }
                    if perf_builtin(p, at, 25) && perf_keeps_length(
                        p,
                        x,
                        perf_second(p, at),
                        16,
                        fuel
                    ) {
                        let b = perf_width(p, x, perf_second(p, at), at, depth - 1, fuel);
                        // Only an exact amount is safe for both ends of a bound.
                        if b.low == b.high && b.low <= PERF_MAX - added {
                            added += b.low;
                            at = x.links[at].previous;
                            continue;
                        }
                        return PerfBounds { low: added, high: PERF_MAX };
                    }
                }
                if prev.kind == N_IF &&
                    prev.third < 0 &&
                    prev.right >= 0 &&
                    (p.nodes[prev.right].flags & F_DIVERGES) != 0 {
                    let floor = perf_guard_floor(p, prev.left, id, false);
                    if floor > 0 {
                        return perf_plus_count(PerfBounds { low: floor, high: PERF_MAX }, added);
                    }
                }
                if !perf_other_buffer(p, x, id, at, fuel) && !perf_keeps_length(p, x, at, 24, fuel) {
                    return PerfBounds { low: added, high: PERF_MAX };
                }
                at = x.links[at].previous;
            }
        } else if parent.kind == N_IF {
            if cursor != parent.left {
                let floor = perf_guard_floor(p, parent.left, id, cursor == parent.right);
                if floor > 0 {
                    return perf_plus_count(PerfBounds { low: floor, high: PERF_MAX }, added);
                }
                if !perf_keeps_length(p, x, parent.left, 16, fuel) { break; }
            }
        } else if parent.kind == N_WHILE || parent.kind == N_FOR || parent.kind == N_LOOP {
            if !perf_keeps_length(p, x, link.parent, 32, fuel) { break; }
        } else if parent.kind == N_FUNCTION {
            if n.kind == N_NAME && n.symbol >= 0 && p.symbols[n.symbol].flags == S_PARAMETER {
                let b = perf_argument_bounds(p, x, n.symbol, true, depth - 1, fuel);
                return perf_plus_count(b, added);
            }
            break;
        } else if parent.kind == N_ASSIGN && cursor == parent.right {
            if !perf_keeps_length(p, x, parent.left, 16, fuel) { break; }
        } else if parent.kind == N_BINARY || parent.kind == N_INDEX {
            let other = if cursor == parent.left { parent.right } else { parent.left };
            if !perf_keeps_length(p, x, other, 16, fuel) || (parent.flags & F_DISPATCH) != 0 { break; }
        } else if parent.kind == N_CALL || parent.kind == N_VARIABLE || parent.kind == N_RETURN {
            var a = if parent.kind == N_VARIABLE { parent.right } else { parent.first };
            while a >= 0 {
                if a != cursor && !perf_keeps_length(p, x, a, 16, fuel) {
                    return PerfBounds { low: added, high: PERF_MAX };
                }
                a = p.nodes[a].next;
            }
        } else if parent.kind != N_CAST && parent.kind != N_EXPR_STMT && parent.kind != N_UNARY {
            break;
        }
        cursor = link.parent;
    }
    if fuel <= 0 { return PerfBounds {}; }
    return PerfBounds { low: added, high: PERF_MAX };
}

recursive fn perf_width(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    site: i64,
    depth: i64,
    fuel: i64&
) -> PerfBounds {
    let none = PerfBounds {};
    if id < 0 || depth <= 0 || fuel <= 0 { return none; }
    fuel--;
    let n = p.nodes[id];
    if n.type_id < 0 ||
        (n.flags & (F_DISPATCH | F_LINEAR_MOVE | F_FROM_END | F_TO_END | F_INCLUSIVE)) != 0 { return none; }
    if n.kind == N_UNARY && (n.integer == T_BITAND || n.integer == T_MUL) {
        let ty = if n.integer == T_BITAND { n.type_id } else { p.nodes[n.left].type_id };
        if ty < 0 ||
            p.types[ty].kind != TY_REF ||
            (p.types[ty].flags & (TF_LINEAR | TF_OPTIONAL)) != 0 { return none; }
        return perf_width(p, x, n.left, site, depth - 1, fuel);
    }
    let ty = perf_receiver(p, id);
    if ty < 0 || p.types[ty].storage != 0 || p.types[ty].holds_linear { return none; }
    let t = p.types[ty];
    if t.kind == TY_ARRAY && t.array_kind == A_FIXED { return perf_exact(t.count); }
    if n.kind == N_STRING && n.token >= 0 && p.tokens[n.token].kind == T_STRLIT {
        return perf_exact(p.tokens[n.token].text_len);
    }
    if n.kind == N_ARRAY && n.first < 0 && n.right < 0 && n.left < 0 { return perf_exact(0); }
    if n.kind == N_SLICE {
        if !perf_keeps_length(p, x, id, 16, fuel) { return none; }
        let lo = if n.right < 0 { perf_exact(0) } else {
            perf_amount(p, x, n.right, site, depth - 1, fuel)
        };
        let hi = if n.third < 0 {
            perf_width(p, x, n.left, site, depth - 1, fuel)
        } else {
            perf_amount(p, x, n.third, site, depth - 1, fuel)
        };
        return perf_interval(hi, T_MINUS, lo);
    }
    if !perf_place(p, id) { return none; }
    if n.kind == N_NAME {
        if n.symbol < 0 { return none; }
        let s = p.symbols[n.symbol];
        if s.node < 0 || (s.flags & (S_GLOBAL | S_CAPTURE)) != 0 { return none; }
        // A by-value slice retains its own length even if another
        // buffer grows. Do not lose that snapshot at a call barrier.
        if t.kind == TY_SLICE && s.flags == S_PARAMETER && !x.changed[n.symbol] {
            let from_calls = perf_argument_bounds(p, x, n.symbol, true, depth - 1, fuel);
            if from_calls.high >= from_calls.low &&
                (from_calls.low > 0 || from_calls.high == 0) { return from_calls; }
        }
        if t.kind == TY_SLICE && s.flags == 0 && !x.changed[n.symbol] {
            let d = p.nodes[s.node];
            if d.kind == N_VARIABLE && d.first < 0 && d.right >= 0 && d.symbol == n.symbol {
                return perf_width(p, x, d.right, s.node, depth - 1, fuel);
            }
        }
    }
    return perf_prior_width(p, x, id, site, depth - 1, fuel);
}

// Distinguish an unknown size from a known short run hidden in a
// helper. The checked loop expression is evaluated once at entry.
// This bound is for screening a cost, never for removing a bounds check.
fn perf_push_count(p: const Program&, x: const PerfContext&, row: LintRow, fuel: i64&) -> PerfBounds {
    let count = row.evidence.iterations;
    if count >= 0 { return perf_exact(count); }
    let id = row.site;
    if id < 0 { return PerfBounds {}; }
    let n = p.nodes[id];
    if row.rule == "bulk-push" && n.kind == N_CALL {
        let v = perf_second(p, id);
        if v < 0 { return PerfBounds {}; }
        return perf_amount(p, x, p.nodes[v].next, id, 24, fuel);
    }
    return perf_loop_count(p, x, id, fuel);
}

fn perf_loop_count(p: const Program&, x: const PerfContext&, id: i64, fuel: i64&) -> PerfBounds {
    let n = p.nodes[id];
    if n.kind != N_FOR || n.left < 0 { return PerfBounds {}; }
    let seq = p.nodes[n.left];
    if seq.kind == N_RANGE {
        if (seq.flags & (F_INCLUSIVE | F_UNSIGNED | F_FROM_END | F_TO_END | F_DISPATCH)) != 0 ||
            !perf_keeps_length(p, x, n.left, 16, fuel) { return PerfBounds {}; }
        let lo = perf_amount(p, x, seq.left, id, 24, fuel);
        let hi = perf_amount(p, x, seq.right, id, 24, fuel);
        return perf_interval(hi, T_MINUS, lo);
    }
    if seq.type_id == TYPE_I64 {
        return perf_amount(p, x, n.left, id, 24, fuel);
    }
    return perf_width(p, x, n.left, id, 24, fuel);
}
