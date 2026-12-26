// Batch only neighboring statements on one checked place. The suggestions
// change partial failure behavior, so never synthesize an edit for them.
import performance.flow;

fn perf_contiguous(
    p: const Program&,
    a: i64,
    b: i64,
    dst: i64
) -> bool {
    let x = p.nodes[a];
    let y = p.nodes[b];
    if x.kind != N_SLICE ||
        y.kind != N_SLICE ||
        ((x.flags | y.flags) & (F_FROM_END | F_TO_END | F_DISPATCH)) != 0 ||
        !perf_same_place(p, x.left, y.left) || perf_same_place(p, dst, x.left) || !perf_equal_value(
            p,
            x.third,
            y.right
        ) { return false; }
    if x.right >= 0 && !perf_scalar(p, x.right) || y.third >= 0 && !perf_scalar(
        p,
        y.third
    ) { return false; }
    return perf_raw_sequence(p, x.left, p.types[perf_receiver(p, dst)].element);
}

fn perf_batch_kind(
    p: const Program&,
    a: i64,
    b: i64
) -> i64 {
    if !perf_call(p, a) || !perf_call(p, b) { return 0; }
    let from = p.nodes[a].first;
    let to = p.nodes[b].first;
    let ty = perf_receiver(p, from);
    if !perf_grow(p, ty) || !perf_same_place(p, from, to) { return 0; }
    let i = p.nodes[from].next;
    let j = p.nodes[to].next;
    if i < 0 ||
        j < 0 ||
        p.nodes[i].next >= 0 ||
        p.nodes[j].next >= 0 { return 0; }
    let x = p.nodes[i];
    let y = p.nodes[j];
    if perf_builtin(p, a, 24) && perf_builtin(p, b, 24) &&
        p.types[ty].element == TYPE_U8 &&
        p.types[ty].length_storage < 0 &&
        p.types[ty].size == 6 * p.pointer_bytes &&
        x.type_id == TYPE_U8 &&
        y.type_id == TYPE_U8 &&
        perf_scalar(p, i) && perf_scalar(p, j) { return 1; }
    if perf_builtin(p, a, 25) && perf_builtin(p, b, 25) {
        if x.kind == N_STRING &&
            y.kind == N_STRING &&
            x.token >= 0 &&
            y.token >= 0 &&
            token_text(p, x.token).len > 2 && token_text(p, y.token).len > 2 {
            return 2;
        }
        if perf_contiguous(
            p,
            i,
            j,
            from
        ) { return 3; }
    }
    return 0;
}

fn perf_batch(
    p: const Program&,
    step: PerfStep,
    rows: LintRow[>..]&
) {
    let a = p.nodes[step.id];
    let kind = perf_batch_kind(p, step.id, a.next);
    // One note at the first operation of a whole run.
    if kind == 0 || kind == perf_batch_kind(p, step.previous, step.id) { return; }
    if kind == 1 {
        perf_note(
            p,
            rows,
            a.token,
            "byte-pushes",
            "Adjacent byte pushes update one buffer length separately. A fixed append of 2 to 8 bytes can reserve and publish once in direct Wasm. Review partial writes and failure order."
        );
    } else if kind == 2 {
        perf_note(
            p,
            rows,
            a.token,
            "literal-appends",
            "Adjacent literal appends each extend the same buffer. Consider a single literal if partial writes, failure order and source readability permit."
        );
    } else {
        perf_note(
            p,
            rows,
            a.token,
            "contiguous-appends",
            "Two adjacent appends copy contiguous slices with separate growth checks. Consider one slice only if bounds, overlap and partial failures permit."
        );
    }
}

// A resize growth still initializes the new slots even if cg_bulk_loop
// later recognizes the following stores. Require a known empty local,
// an invariant count and complete coverage by exactly one scalar store.
fn perf_overwrite(
    p: const Program&,
    step: PerfStep,
    rows: LintRow[>..]&
) {
    let n = p.nodes[step.id];
    if !perf_builtin(p, step.id, 28) || n.next < 0 || step.previous < 0 { return; }
    let dst = p.nodes[n.first];
    if dst.kind != N_NAME ||
        dst.symbol < 0 ||
        p.symbols[dst.symbol].flags != S_MUTABLE ||
        !perf_grow(p, dst.type_id) { return; }
    let before = p.nodes[step.previous];
    if before.kind == N_VARIABLE &&
        before.symbol == dst.symbol &&
        before.right >= 0 {
        let init = p.nodes[before.right];
        if init.kind != N_ARRAY || init.first >= 0 || init.right >= 0 { return; }
    } else if !perf_builtin(p, step.previous, 29) || !perf_same_place(
        p,
        before.first,
        n.first
    ) { return; }
    let count = dst.next;
    if count < 0 || !perf_scalar(p, count) || !perf_scalar(p, p.nodes[count].next) ||
        p.nodes[count].kind == N_INTEGER &&
        p.nodes[count].integer <= 1 { return; }
    let iter = p.nodes[n.next];
    if iter.kind != N_FOR ||
        iter.first < 0 ||
        iter.right < 0 ||
        !perf_equal_value(p, count, iter.left) { return; }
    let body = p.nodes[iter.right];
    if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { return; }
    let assign = p.nodes[body.first];
    if assign.kind != N_ASSIGN ||
        assign.next >= 0 ||
        assign.integer != T_ASSIGN ||
        assign.left < 0 ||
        assign.right < 0 { return; }
    let target = p.nodes[assign.left];
    if target.kind != N_INDEX || !perf_same_place(p, target.left, n.first) ||
        target.right < 0 ||
        (target.flags & (F_FROM_END | F_DISPATCH)) != 0 ||
        p.nodes[target.right].kind != N_NAME ||
        p.nodes[target.right].symbol != p.nodes[iter.first].symbol { return; }
    let val = p.nodes[assign.right];
    if val.type_id != p.types[dst.type_id].element { return; }
    if perf_scalar(p, assign.right) {
        perf_note(
            p,
            rows,
            n.token,
            "resize-fill",
            "resize initializes an empty local and the next loop overwrites every slot with one invariant scalar. Consider using that scalar as the fill, retaining count and failure checks."
        );
    } else if val.kind == N_INDEX &&
        (val.flags & (F_FROM_END | F_DISPATCH)) == 0 &&
        perf_same_place(p, val.right, target.right) && perf_place(p, val.left) && !perf_same_place(
            p,
            val.left,
            n.first
        ) &&
        perf_raw_sequence(p, val.left, val.type_id) {
        perf_note(
            p,
            rows,
            n.token,
            "resize-copy",
            "resize fills an empty local before a contiguous copy overwrites every slot. Consider appending the input prefix directly if bounds, overlap and partial failures permit."
        );
    }
}
