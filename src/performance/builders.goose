// Batch only neighboring statements on one checked place. The suggestions
// change partial failure behavior, so never synthesize an edit for them.
import performance.evidence;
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
        !perf_same_place(p, x.left, y.left) ||
        perf_same_place(p, dst, x.left) ||
        !perf_equal_value(
            p,
            x.third,
            y.right
        ) { return false; }
    if x.right >= 0 &&
        !perf_scalar(p, x.right) ||
        y.third >= 0 &&
        !perf_scalar(
            p,
            y.third
        ) { return false; }
    return perf_raw_sequence(p, x.left, p.types[perf_receiver(p, dst)].element);
}

// Encoders commonly assemble bytes by shifting an immutable integer,
// masking or setting tag bits, then truncating. Limit this to closed
// operations with literal in-range shifts and an explicit wrapping cast.
// A fixed append evaluates every element before the first write.
recursive fn perf_bits(
    p: const Program&,
    id: i64,
    depth: i64
) -> bool {
    if id < 0 || depth <= 0 { return false; }
    let n = p.nodes[id];
    if n.type_id < TYPE_I8 ||
        n.type_id > TYPE_U64 ||
        (n.flags & (F_CHECKED | F_DISPATCH | F_DIVERGES | F_LINEAR_MOVE)) != F_CHECKED {
        return false;
    }
    // check_conversion can narrow an integer literal in context,
    // leaving a synthetic N_INTEGER at the original literal token.
    if (n.flags & F_SYNTHETIC) != 0 {
        return n.kind == N_INTEGER &&
            n.token >= 0 &&
            p.tokens[n.token].kind == T_INTLIT;
    }
    if perf_scalar(p, id) { return true; }
    if n.kind != N_BINARY || n.left < 0 || n.right < 0 { return false; }
    if n.integer == T_SHR {
        let amount = p.nodes[n.right];
        return amount.kind == N_INTEGER &&
            amount.integer >= 0 &&
            amount.integer < p.types[n.type_id].count &&
            perf_bits(p, n.left, depth - 1);
    }
    return (n.integer == T_BITAND ||
        n.integer == T_BITOR ||
        n.integer == T_XOR) &&
        perf_bits(p, n.left, depth - 1) &&
        perf_bits(p, n.right, depth - 1);
}

fn perf_push_byte(p: const Program&, id: i64) -> bool {
    let n = p.nodes[id];
    return n.type_id == TYPE_U8 &&
        (perf_bits(p, id, 1) ||
            n.kind == N_CAST &&
            (n.flags & (F_UNSIGNED | F_SYNTHETIC | F_DISPATCH)) == F_UNSIGNED &&
            perf_bits(p, n.left, 5));
}

// Use the checked literal's decoded bytes. A raw empty string has six
// delimiter bytes in source. It contributes no payload to an append.
fn perf_literal_chunk(p: const Program&, arg: i64) -> i64 {
    let n = p.nodes[arg];
    if n.kind != N_STRING ||
        n.token < 0 ||
        p.tokens[n.token].kind != T_STRLIT ||
        (n.flags & F_SYNTHETIC) != 0 { return -1; }
    return p.tokens[n.token].text_len;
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
    if perf_builtin(p, a, 24) &&
        perf_builtin(p, b, 24) &&
        perf_byte_builder(p, ty) &&
        perf_push_byte(p, i) &&
        perf_push_byte(p, j) { return 1; }
    if perf_builtin(p, a, 25) && perf_builtin(p, b, 25) {
        if perf_literal_chunk(p, i) > 0 && perf_literal_chunk(p, j) > 0 {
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
            "These pushes update the same length separately. Direct Wasm at -O2 can publish 2 to 8 bytes together. At -O0 building the argument can cost more than the saved updates. Measure both profiles and preserve partial writes and failure order."
        );
    } else if kind == 2 {
        perf_note(
            p,
            rows,
            a.token,
            "literal-appends",
            "Each literal append publishes a new length. Combining literals copies the same payload. Measure the separate copies and alignment, preserving partial writes and failure order."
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
    var end = a.next;
    var run = 2;
    while p.nodes[end].next >= 0 &&
        perf_batch_kind(p, end, p.nodes[end].next) == kind {
        run++;
        end = p.nodes[end].next;
    }
    var e = PerfEvidence {
        token: p.nodes[end].token,
        fact: "end of run",
        receiver: a.first,
        operations: run
    };
    if kind == 1 {
        e.appended_bytes = run;
        e.chunk_min = 1;
        e.chunk_max = 1;
    } else if kind == 2 {
        // The run contains only nonempty literals, each checked above.
        // All lengths are in the same unit, including embedded NULs.
        var at = step.id;
        e.appended_bytes = 0;
        for i in run {
            let bytes = perf_literal_chunk(p, perf_second(p, at));
            e.appended_bytes += bytes;
            if i == 0 || bytes < e.chunk_min { e.chunk_min = bytes; }
            e.chunk_max = max(e.chunk_max, bytes);
            at = p.nodes[at].next;
        }
    }
    rows[rows.len - 1].evidence = e;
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
    } else if !perf_builtin(p, step.previous, 29) ||
        !perf_same_place(
            p,
            before.first,
            n.first
        ) { return; }
    let count = dst.next;
    if count < 0 ||
        !perf_scalar(p, count) ||
        !perf_scalar(p, p.nodes[count].next) ||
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
    if target.kind != N_INDEX ||
        !perf_same_place(p, target.left, n.first) ||
        target.right < 0 ||
        (target.flags & (F_FROM_END | F_DISPATCH)) != 0 ||
        p.nodes[target.right].kind != N_NAME ||
        p.nodes[target.right].symbol != p.nodes[iter.first].symbol { return; }
    let val = p.nodes[assign.right];
    if val.type_id != p.types[dst.type_id].element { return; }
    let mark = rows.len;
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
        perf_same_place(p, val.right, target.right) &&
        perf_place(p, val.left) &&
        !perf_same_place(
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
    if rows.len > mark {
        rows[mark].evidence = PerfEvidence {
            token: assign.token,
            fact: "loop targets every newly filled slot",
            receiver: n.first,
            input: if val.kind == N_INDEX { val.left } else { assign.right },
            iterations: perf_iterations(p, iter.left),
            element_bytes: p.types[val.type_id].size
        };
    }
}
