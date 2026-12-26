// Work on the exact buffer observed by the length test and on a
// separate i64 threshold. A local variable may have been written before
// the loop. The body must contain only a discarded pop.
import performance.flow;

fn perf_limit(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    if n.type_id != TYPE_I64 || (n.flags & (F_DISPATCH | F_SYNTHETIC)) != 0 {
        return false;
    }
    if n.kind == N_INTEGER {
        return n.integer > 0 && n.integer <= 2147483647;
    }
    if n.kind != N_NAME || n.symbol < 0 { return false; }
    if perf_scalar(p, id) { return true; }
    let s = p.symbols[n.symbol];
    return s.flags == S_MUTABLE &&
        s.type_id == TYPE_I64 &&
        s.node >= 0 &&
        p.nodes[s.node].kind == N_VARIABLE &&
        (p.nodes[s.node].flags & (F_REFERENCE | F_REUSABLE)) == 0;
}

fn perf_truncate(
    p: Program&,
    c: Checker&,
    test: Node,
    call: Node,
    rows: LintRow[>..]&
) {
    if test.kind != N_BINARY ||
        test.integer != T_GT ||
        (test.flags & F_DISPATCH) != 0 ||
        !perf_builtin(p, test.left, 21) ||
        !perf_same_place(p, call.first, p.nodes[test.left].first) ||
        test.right < 0 {
        return;
    }
    let bound = p.nodes[test.right];
    if bound.kind == N_INTEGER && bound.integer == 0 {
        perf_note(
            p,
            rows,
            call.token,
            "drain-loop",
            "The loop tests length and discards one pop until empty. Consider clear if capacity, live views and removal semantics permit."
        );
        return;
    }
    if !perf_limit(p, test.right) {
        if bound.kind != N_BINARY ||
            bound.integer != T_PLUS ||
            bound.type_id != TYPE_I64 ||
            (bound.flags & F_DISPATCH) != 0 ||
            !perf_limit(p, bound.left) ||
            !perf_number(p, bound.right, 1) { return; }
    }
    let fixed = perf_constant(p, c, test.right);
    if fixed.valid && (fixed.value <= 0 || fixed.value > 2147483647) { return; }
    perf_note(
        p,
        rows,
        call.token,
        "truncate-loop",
        "This length test discards one pop at a time down to a separate bound. Consider a guarded pop_n(len - bound) only for 0 <= bound < len. Preserve overflow, zero trips, views and partial failures."
    );
}

// Only accept exactly the count saved from this receiver followed by
// that count plus a stable increment. No index evaluation, calls, from-end
// arithmetic or implicit conversions in the bounds.
fn perf_tail_sum(
    p: const Program&,
    id: i64,
    base: i64,
    delta: i64
) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    return n.kind == N_BINARY &&
        n.integer == T_PLUS &&
        n.type_id == TYPE_I64 &&
        (n.flags & (F_DISPATCH | F_SYNTHETIC)) == 0 &&
        perf_equal_value(p, n.left, base) &&
        perf_equal_value(p, n.right, delta);
}

fn perf_tail_copy(
    p: Program&,
    c: Checker&,
    lib: i64,
    step: PerfStep,
    rows: LintRow[>..]&
) {
    let n = p.nodes[step.id];
    if step.previous < 0 ||
        !perf_builtin(p, step.id, 28) ||
        perf_std(p, lib, n.next) != "copy_from" {
        return;
    }
    let ty = perf_receiver(p, n.first);
    if !perf_grow(p, ty) || !perf_place(p, n.first) { return; }
    let local = p.nodes[step.previous];
    if local.kind != N_VARIABLE ||
        local.symbol < 0 ||
        local.first >= 0 ||
        p.symbols[local.symbol].flags != 0 ||
        local.type_id != TYPE_I64 ||
        (local.flags & (F_VAR | F_CONST | F_REFERENCE | F_SYNTHETIC | F_REUSABLE)) != 0 ||
        !perf_builtin(p, local.right, 21) ||
        !perf_same_place(
            p,
            n.first,
            p.nodes[local.right].first
        ) { return; }
    let extent = perf_second(p, step.id);
    if extent < 0 { return; }
    let end = p.nodes[extent];
    if end.kind != N_BINARY ||
        end.integer != T_PLUS ||
        end.type_id != TYPE_I64 ||
        (end.flags & (F_DISPATCH | F_SYNTHETIC)) != 0 ||
        !perf_binding(p, end.left, local.symbol) ||
        !perf_scalar(p, end.right) ||
        p.nodes[end.right].type_id != TYPE_I64 ||
        !perf_scalar(p, end.next) { return; }
    let fixed = perf_constant(p, c, end.right);
    if fixed.valid && fixed.value <= 0 { return; }
    let elem = p.types[ty].element;
    let dst = p.nodes[n.next].first;
    let src = perf_second(p, n.next);
    if !perf_raw_sequence(p, dst, elem) || !perf_raw_sequence(p, src, elem) { return; }
    let a = p.nodes[dst];
    let b = p.nodes[src];
    if a.kind != N_SLICE ||
        b.kind != N_SLICE ||
        b.next >= 0 ||
        ((a.flags | b.flags) & (F_FROM_END | F_TO_END | F_DISPATCH)) != 0 ||
        !perf_same_place(p, n.first, a.left) ||
        !perf_place(p, b.left) ||
        !perf_binding(p, a.right, local.symbol) ||
        !perf_tail_sum(
            p,
            a.third,
            end.left,
            end.right
        ) { return; }
    if b.right < 0 {
        if !perf_equal_value(p, b.third, end.right) { return; }
    } else if !perf_scalar(p, b.right) ||
        perf_binding(p, b.right, local.symbol) ||
        !perf_tail_sum(
            p,
            b.third,
            b.right,
            end.right
        ) { return; }
    perf_note(
        p,
        rows,
        n.token,
        "resize-tail-copy",
        "On successful growth resize fills the added tail and copy_from writes the entire tail again. Consider appending the source slice only if it exists before growth. Check overlap, bounds, overflow and failure order."
    );
}
