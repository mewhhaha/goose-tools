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
