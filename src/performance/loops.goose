// Costs the pinned backend retains. Indexed store loops alone are
// deliberately absent. cg_bulk_loop can use memory.copy or memory.fill.
import performance.flow;
import performance.buffers;
import performance.tails;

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
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[index].token,
        fact: "index zero inside repeated code",
        receiver: perf_borrowed_place(p, id)
    };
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

// A widening unsigned conversion or an explicit wrapping integer cast.
// Ordinary narrowing may trap. Leave those loops and custom conversions alone.
fn perf_index_conversion(
    p: const Program&,
    value: Node,
    src: i64,
    dst: i64
) -> bool {
    if src < TYPE_I8 ||
        src > TYPE_U64 ||
        dst < TYPE_I8 ||
        dst > TYPE_U64 ||
        dst == src ||
        (value.flags & (F_LINEAR_MOVE | F_DISPATCH)) != 0 { return false; }
    if value.kind == N_CAST {
        if value.type_id != dst { return false; }
        if (value.flags & F_UNSIGNED) != 0 { return true; }
    }
    return src >= TYPE_U8 && dst > src;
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
        !perf_place(p, x.left) ||
        perf_same_place(p, dst, x.left) ||
        !perf_raw_sequence(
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
    let element = p.types[perf_receiver(p, dst)].element;
    if element != x.type_id {
        let argument = p.nodes[p.nodes[dst].next];
        if !perf_binding(p, x.right, sym) ||
            !perf_index_conversion(
                p,
                argument,
                x.type_id,
                element
            ) { return; }
        perf_note(
            p,
            rows,
            p.nodes[push].token,
            "indexed-conversion",
            "Each indexed conversion publishes a new length per push. Pre-sizing initializes slots that the conversion then overwrites. That extra pass has been slower at -O0 even on large inputs. Measure both profiles and preserve range bounds, wrapping, aliasing and partial failures."
        );
        return;
    }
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
    p: Program&,
    c: Checker&,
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
            !perf_builtin(p, head.next, 24) ||
            p.nodes[head.next].next >= 0 ||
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
                "Each discarded pop checks for emptiness and updates length. A single pop_n can be slower for short runs and trap before any partial removals. Check the count, available elements and observed failure behavior."
            );
        } else if n.kind == N_WHILE {
            perf_truncate(
                p,
                c,
                seq,
                call,
                rows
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
    let input = if x.kind == N_CAST { x.left } else { dst.next };
    if via >= 0 || input >= 0 && p.nodes[input].kind == N_INDEX {
        let value = if via >= 0 { via } else { input };
        // Do not mistake a cast via an intermediate type for a direct copy.
        if x.kind == N_CAST &&
            (x.type_id != p.types[ty].element ||
                p.nodes[value].type_id == p.types[ty].element) { return; }
        perf_indexed_push(
            p,
            loop_id,
            op,
            value,
            rows
        );
        return;
    }
    if x.type_id != p.types[ty].element {
        perf_convert(
            p,
            loop_id,
            op,
            rows
        );
        return;
    }
    if perf_raw_sequence(p, n.left, x.type_id) &&
        x.kind == N_NAME &&
        x.symbol >= 0 &&
        p.nodes[n.first].symbol == x.symbol &&
        perf_place(p, n.left) &&
        !perf_same_place(p, n.left, call.first) {
        perf_note(
            p,
            rows,
            call.token,
            "push-loop",
            "The sole loop operation pushes each unchanged scalar with a length update per element. Consider append after checking overlap, final length and partial failure order."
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
            "The loop pushes one invariant scalar with a length update per iteration. Consider resize with fill only after checking the trip count, length overflow, growth and failure order. A live slice can prevent resize."
        );
    }
}
