// Costs the pinned backend retains. Indexed store loops alone are
// deliberately absent. cg_bulk_loop can use memory.copy or memory.fill.
import performance.flow;
import performance.buffers;

fn perf_front(
    p: const Program&,
    lib: i64,
    id: i64,
    rows: LintRow[>..]&
) {
    let name = perf_std(p, lib, id);
    if name != "remove_at" && name != "insert_at" { return; }
    let call = p.nodes[id];
    let index = perf_second(p, id);
    if index < 0 ||
        p.nodes[index].kind != N_INTEGER ||
        p.nodes[index].integer != 0 { return; }
    if name == "remove_at" {
        perf_note(
            p,
            rows,
            call.token,
            "front-removal",
            "In this loop remove_at at zero shifts the remaining suffix. Consider a head cursor or queue if intermediate states are unobserved."
        );
    } else {
        perf_note(
            p,
            rows,
            call.token,
            "front-insertion",
            "In this loop insert_at at zero shifts the existing elements. Consider batching in reverse order if intermediate states and failure order permit."
        );
    }
}

// Only a single loop counter plus an invariant integer expression. Never
// assume overflow-free offsets, and do not accept index/call expressions.
fn perf_base(
    p: const Program&,
    id: i64,
    sym: i64
) -> bool {
    if id < 0 ||
        p.nodes[id].type_id < TYPE_I8 ||
        p.nodes[id].type_id > TYPE_U64 { return false; }
    if perf_scalar(p, id) { return true; }
    var at = perf_unwrap(p, id);
    if at < 0 || p.nodes[at].kind != N_MEMBER { return false; }
    while at >= 0 && p.nodes[at].kind == N_MEMBER {
        at = perf_unwrap(p, p.nodes[at].left);
    }
    return at >= 0 &&
        p.nodes[at].kind == N_NAME &&
        p.nodes[at].symbol >= 0 &&
        p.nodes[at].symbol != sym;
}

fn perf_offset(
    p: const Program&,
    id: i64,
    sym: i64
) -> bool {
    let n = p.nodes[id];
    if n.kind != N_BINARY ||
        n.integer != T_PLUS ||
        n.left < 0 ||
        n.right < 0 ||
        (n.flags & (F_DISPATCH | F_SYNTHETIC)) != 0 { return false; }
    var base = n.left;
    if perf_binding(p, n.left, sym) {
        base = n.right;
    }
    else if !perf_binding(p, n.right, sym) { return false; }
    let x = p.nodes[base];
    if x.kind == N_BINARY && (x.integer == T_PLUS || x.integer == T_MINUS) {
        return perf_base(p, x.left, sym) && perf_base(p, x.right, sym);
    }
    return perf_base(p, base, sym);
}

fn perf_indexed_push(
    p: const Program&,
    loop_id: i64,
    push: i64,
    value: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[loop_id];
    let dst = p.nodes[push].first;
    let x = p.nodes[value];
    if x.kind != N_INDEX ||
        x.right < 0 ||
        (x.flags & (F_FROM_END | F_DISPATCH | F_REFERENCE_CONTEXT)) != 0 ||
        !perf_place(p, x.left) || perf_same_place(p, dst, x.left) || !perf_raw_sequence(
            p,
            x.left,
            x.type_id
        ) { return; }
    let seq = p.nodes[n.left];
    if seq.type_id < 0 || p.types[seq.type_id].kind != TY_INT { return; }
    if seq.kind == N_RANGE &&
        ((seq.flags & F_INCLUSIVE) != 0 ||
                seq.left < 0 ||
                (!perf_scalar(p, seq.left) && !perf_place(p, seq.left))) { return; }
    let end = if seq.kind == N_RANGE { seq.right } else { n.left };
    if perf_builtin(p, end, 21) {
        if !perf_same_place(p, p.nodes[end].first, x.left) { return; }
    } else if !perf_scalar(p, end) && !perf_place(p, end) { return; }
    let sym = p.nodes[n.first].symbol;
    if perf_binding(p, x.right, sym) {
        perf_note(
            p,
            rows,
            p.nodes[push].token,
            "indexed-append",
            "The loop pushes consecutive indexed elements with one length update per element. Consider append of the corresponding slice if bounds, overlap, empty ranges and failure order permit."
        );
    } else if perf_offset(p, x.right, sym) {
        perf_note(
            p,
            rows,
            p.nodes[push].token,
            "offset-append",
            "This loop pushes an element at a fixed base plus the counter on each iteration. Consider one slice append after checking offset arithmetic, empty ranges, bounds, overlap and partial failures."
        );
    }
}

fn perf_loop(
    p: const Program&,
    loop_id: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[loop_id];
    if n.right < 0 || n.left < 0 { return; }
    let seq = p.nodes[n.left];
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        body.right >= 0 ||
        (body.flags & F_DIVERGES) != 0 { return; }
    var op = body.first;
    var via = -1;
    let head = p.nodes[op];
    if head.next >= 0 {
        if n.kind != N_FOR || n.first < 0 || (n.flags & F_REFERENCE) != 0 { return; }
        if head.kind != N_VARIABLE {
            perf_fills(
                p,
                n,
                op,
                head.next,
                rows
            );
            return;
        }
        // An inferred, unaliased scalar forwarding exactly one indexed load.
        if head.symbol < 0 ||
            p.symbols[head.symbol].flags != 0 ||
            head.first >= 0 ||
            head.left >= 0 ||
            head.right < 0 ||
            p.nodes[head.right].kind != N_INDEX ||
            (head.flags & (F_VAR | F_CONST | F_REFERENCE | F_SYNTHETIC | F_REUSABLE)) != 0 ||
            !perf_builtin(p, head.next, 24) || p.nodes[head.next].next >= 0 ||
            !perf_binding(p, perf_second(p, head.next), head.symbol) { return; }
        op = head.next;
        via = head.right;
    }
    let call = p.nodes[op];
    if !perf_builtin(p, op, 24) && !perf_builtin(p, op, 26) { return; }
    let dst = p.nodes[call.first];
    let ty = perf_receiver(p, call.first);
    if !perf_grow(p, ty) || !perf_place(p, call.first) { return; }
    if perf_builtin(p, op, 26) {
        if n.kind == N_FOR &&
            seq.type_id >= 0 &&
            p.types[seq.type_id].kind == TY_INT {
            perf_note(
                p,
                rows,
                call.token,
                "pop-loop",
                "Each discarded pop checks for emptiness and updates length. Consider pop_n only for a valid nonnegative count with no observable partial removals."
            );
        } else if n.kind == N_WHILE &&
            seq.kind == N_BINARY &&
            seq.integer == T_GT &&
            perf_builtin(p, seq.left, 21) &&
            perf_same_place(p, call.first, p.nodes[seq.left].first) &&
            seq.right >= 0 &&
            p.nodes[seq.right].kind == N_INTEGER &&
            p.nodes[seq.right].integer == 0 {
            perf_note(
                p,
                rows,
                call.token,
                "drain-loop",
                "The loop tests length and discards one pop until empty. Consider clear if capacity, live views and removal semantics permit."
            );
        }
        return;
    }
    if n.kind != N_FOR ||
        n.first < 0 ||
        dst.next < 0 ||
        seq.type_id < 0 ||
        (n.flags & F_REFERENCE) != 0 { return; }
    let x = p.nodes[dst.next];
    if x.next >= 0 { return; }
    if x.type_id != p.types[ty].element {
        if via < 0 {
            perf_convert(
                p,
                loop_id,
                op,
                rows
            );
        }
        return;
    }
    if perf_raw_sequence(p, n.left, x.type_id) &&
        x.kind == N_NAME &&
        x.symbol >= 0 &&
        p.nodes[n.first].symbol == x.symbol &&
        perf_place(p, n.left) && !perf_same_place(p, n.left, call.first) {
        perf_note(
            p,
            rows,
            call.token,
            "push-loop",
            "The sole loop operation pushes each unchanged scalar with a length update per element. Consider append after checking overlap, capacity visibility and failure order."
        );
    } else if via >= 0 || x.kind == N_INDEX {
        perf_indexed_push(
            p,
            loop_id,
            op,
            if via >= 0 { via } else { dst.next },
            rows
        );
    } else if x.kind == N_CAST || seq.kind == N_ARRAY {
        if perf_byte_builder(p, ty) {
            perf_pack(
                p,
                loop_id,
                op,
                rows
            );
        }
        perf_convert(
            p,
            loop_id,
            op,
            rows
        );
    } else if p.types[seq.type_id].kind == TY_INT && perf_scalar(p, dst.next) {
        perf_note(
            p,
            rows,
            call.token,
            "fill-loop",
            "The loop pushes one invariant scalar with a length update per iteration. Consider resize with fill after checking the trip count, new length overflow and growth semantics."
        );
    }
}
