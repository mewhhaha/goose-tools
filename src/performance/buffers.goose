// Match only scalar operations that cg_bulk_loop cannot turn into a
// bulk memory operation. All size and capacity changes are review-only.
import performance.flow;

// A fixed literal or an explicit sequence of shift distances. Restrict
// distances to whole bytes in the original checked integer width.
fn perf_literal_bytes(
    p: const Program&,
    a: Node,
    bits: i64
) -> bool {
    if a.kind != N_ARRAY ||
        a.type_id < 0 ||
        a.right >= 0 ||
        a.third >= 0 { return false; }
    let t = p.types[a.type_id];
    if t.kind != TY_ARRAY ||
        t.array_kind != A_FIXED ||
        t.count < 2 ||
        t.count > 8 { return false; }
    var at = a.first;
    for _i in t.count {
        if at < 0 { return false; }
        let x = p.nodes[at];
        if x.kind != N_INTEGER ||
            x.integer < 0 ||
            x.integer > 255 ||
            bits > 0 &&
            (x.integer % 8 != 0 ||
                x.integer + 8 > bits) { return false; }
        at = x.next;
    }
    return at < 0;
}

// A by-value binding from an outer loop is stable for the inner pack
// loop. Neither the inner loop's value nor its optional ordinal qualifies.
fn perf_pack_input(
    p: const Program&,
    n: Node,
    id: i64
) -> bool {
    if perf_scalar(p, id) { return true; }
    // A by-value slice descriptor has a stable length even if the body
    // appends to a different buffer. Never use a growable array's length.
    if perf_builtin(p, id, 21) {
        let v = p.nodes[p.nodes[id].first];
        if v.kind != N_NAME ||
            v.symbol < 0 ||
            v.type_id < 0 ||
            p.symbols[v.symbol].flags != S_PARAMETER { return false; }
        let t = p.types[v.type_id];
        return t.kind == TY_SLICE &&
            t.flags == TF_CONST &&
            t.element == TYPE_U8 &&
            t.storage == 0;
    }
    if id < 0 { return false; }
    let x = p.nodes[id];
    if x.kind != N_NAME ||
        x.symbol < 0 ||
        x.symbol == p.nodes[n.first].symbol ||
        (p.nodes[n.first].next >= 0 &&
            x.symbol == p.nodes[p.nodes[n.first].next].symbol) { return false; }
    let s = p.symbols[x.symbol];
    return s.flags == 0 &&
        s.node >= 0 &&
        s.type_id == x.type_id &&
        p.nodes[s.node].kind == N_BINDING &&
        (p.nodes[s.node].flags & (F_VAR | F_REFERENCE)) == 0;
}

// A fixed endian extraction needs precisely 0, 8, ..., (count-1)*8,
// optionally in reverse order. No algebra over arbitrary user expressions.
fn perf_scale_byte(p: const Program&, id: i64) -> i64 {
    if id < 0 { return -1; }
    let n = p.nodes[id];
    if n.kind != N_BINARY ||
        n.integer != T_MUL ||
        (n.flags & (F_DISPATCH | F_LINEAR_MOVE)) != 0 { return -1; }
    if perf_number(p, n.left, 8) { return n.right; }
    if perf_number(p, n.right, 8) { return n.left; }
    return -1;
}

fn perf_pack_order(
    p: const Program&,
    id: i64,
    sym: i64,
    count: i64
) -> bool {
    let factor = perf_scale_byte(p, id);
    if perf_binding(p, factor, sym) { return true; }
    let minus = p.nodes[if factor >= 0 { factor } else { id }];
    if minus.kind != N_BINARY ||
        minus.integer != T_MINUS ||
        (minus.flags & (F_DISPATCH | F_LINEAR_MOVE)) != 0 { return false; }
    if factor >= 0 {
        return perf_number(p, minus.left, count - 1) &&
            perf_binding(
                p,
                minus.right,
                sym
            );
    }
    return perf_number(p, minus.left, 8 * (count - 1)) &&
        perf_binding(
            p,
            perf_scale_byte(p, minus.right),
            sym
        );
}

fn perf_pack(
    p: const Program&,
    loop_id: i64,
    push: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[loop_id];
    let seq = p.nodes[n.left];
    let sym = p.nodes[n.first].symbol;
    let at = p.nodes[push].token;
    let val = perf_second(p, push);
    if val < 0 { return; }
    let cast = p.nodes[val];
    var expr = val;
    if cast.kind == N_CAST {
        expr = cast.left;
    }
    if expr < 0 { return; }
    if perf_binding(p, expr, sym) && perf_literal_bytes(p, seq, 0) {
        perf_note(
            p,
            rows,
            at,
            "literal-byte-loop",
            "The loop pushes a fixed list of two to eight byte values individually. At -O2 a fixed byte append can reserve and publish once. Check partial writes and failure order."
        );
        return;
    }
    if cast.kind != N_CAST { return; }
    let x = p.nodes[expr];
    let masked = x.kind == N_BINARY &&
        x.integer == T_BITAND &&
        perf_number(p, x.right, 255);
    if !masked && (cast.flags & F_UNSIGNED) == 0 { return; }
    let shift = if masked { x.left } else { expr };
    if shift < 0 { return; }
    let op = p.nodes[shift];
    if op.kind != N_BINARY ||
        op.integer != T_SHR ||
        !perf_pack_input(p, n, op.left) ||
        op.type_id < TYPE_I8 ||
        op.type_id > TYPE_U64 ||
        op.right < 0 { return; }
    let bits = p.types[op.type_id].count;
    if seq.kind == N_INTEGER &&
        seq.integer >= 2 &&
        seq.integer <= 8 &&
        8 * seq.integer <= bits {
        if !perf_pack_order(
            p,
            op.right,
            sym,
            seq.integer
        ) { return; }
    } else if !perf_binding(p, op.right, sym) ||
        !perf_literal_bytes(p, seq, bits) {
        return;
    }
    perf_note(
        p,
        rows,
        at,
        "packed-bytes",
        "This fixed loop extracts bytes from one scalar and extends the buffer per byte. At -O2 benchmark a fixed append in the same shift order if conversion, capacity and failure behavior permit. It can cost more at -O0."
    );
}

// A sequence of integer conversions still needs an element loop. Growing
// the output once also initializes the new slots, which can cost more.
fn perf_convert(
    p: const Program&,
    loop_id: i64,
    push: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[loop_id];
    let value = perf_second(p, push);
    if value < 0 { return; }
    let x = p.nodes[value];
    // A widening conversion may be implicit. The argument retains its
    // natural type, while push converts to the destination element type.
    let item = if x.kind == N_CAST { x.left } else { value };
    if !perf_binding(p, item, p.nodes[n.first].symbol) ||
        (x.flags & (F_LINEAR_MOVE | F_DISPATCH)) != 0 { return; }
    let src = p.nodes[item].type_id;
    let dst = p.types[perf_receiver(p, p.nodes[push].first)].element;
    if src < TYPE_U8 ||
        src > TYPE_U64 ||
        dst < TYPE_U8 ||
        dst > TYPE_U64 ||
        src == dst ||
        x.kind == N_CAST &&
        x.type_id != dst ||
        src > dst &&
        (x.kind != N_CAST ||
            (x.flags & F_UNSIGNED) == 0) ||
        !perf_raw_sequence(p, n.left, src) ||
        !perf_place(p, n.left) { return; }
    perf_note(
        p,
        rows,
        p.nodes[push].token,
        "convert-push",
        "Every unsigned element conversion also updates the output length. For large stable inputs, benchmark one checked resize and indexed conversion against the extra initialization. Preserve conversion, aliasing and failure order."
    );
}

// Distinct local buffers, or independent storage fields of a single root.
// Exclude two arbitrary references and count expressions with calls.
fn perf_independent(
    p: const Program&,
    a: i64,
    b: i64
) -> bool {
    if a < 0 || b < 0 { return false; }
    let x = p.nodes[a];
    let y = p.nodes[b];
    if x.kind != y.kind ||
        x.symbol < 0 ||
        y.symbol < 0 ||
        x.symbol == y.symbol { return false; }
    if x.kind == N_NAME {
        return p.symbols[x.symbol].flags == S_MUTABLE &&
            p.symbols[y.symbol].flags == S_MUTABLE &&
            perf_grow(p, x.type_id) &&
            perf_grow(p, y.type_id);
    }
    if x.kind != N_MEMBER || !perf_same_place(p, x.left, y.left) { return false; }
    let owner = p.nodes[x.left].type_id;
    if owner < 0 ||
        p.types[owner].kind != TY_STRUCT ||
        p.types[owner].declaration < 0 { return false; }
    return (p.nodes[p.types[owner].declaration].flags & F_ROOT) != 0;
}

fn perf_fills(
    p: const Program&,
    n: Node,
    a: i64,
    b: i64,
    rows: LintRow[>..]&
) {
    if !perf_builtin(p, a, 24) ||
        !perf_builtin(p, b, 24) ||
        p.nodes[b].next >= 0 ||
        !perf_scalar(p, n.left) ||
        p.types[p.nodes[n.left].type_id].kind != TY_INT ||
        !perf_independent(p, p.nodes[a].first, p.nodes[b].first) { return; }
    for id in [a, b] {
        let v = perf_second(p, id);
        let ty = perf_receiver(p, p.nodes[id].first);
        if !perf_scalar(p, v) ||
            !perf_grow(p, ty) ||
            p.types[ty].element != p.nodes[v].type_id ||
            p.types[ty].element != TYPE_U8 &&
            !perf_number(p, v, 0) { return; }
    }
    perf_note(
        p,
        rows,
        p.nodes[a].token,
        "multiple-fills",
        "Two separate buffers receive invariant values with two length updates per iteration. Consider two bulk resizes for large counts if final sizes, overflow and the changed order of partial writes permit."
    );
}

fn perf_resize(
    p: const Program&,
    id: i64,
    rows: LintRow[>..]&
) {
    if !perf_builtin(p, id, 28) { return; }
    let n = p.nodes[id];
    let count = perf_second(p, id);
    if count < 0 ||
        !perf_grow(p, perf_receiver(p, n.first)) ||
        !perf_place(p, n.first) {
        return;
    }
    let x = p.nodes[count];
    if perf_number(p, count, 0) && x.next < 0 {
        perf_note(
            p,
            rows,
            n.token,
            "resize-zero",
            "The pinned Wasm resize emits general size and growth checks even for literal zero. Consider clear to reset length directly if storage and view lifetimes permit."
        );
        return;
    }
    if x.kind != N_BINARY ||
        x.right < 0 ||
        !perf_builtin(p, x.left, 21) ||
        !perf_same_place(p, n.first, p.nodes[x.left].first) { return; }
    if x.integer == T_MINUS &&
        x.next < 0 &&
        p.nodes[x.right].kind == N_INTEGER &&
        p.nodes[x.right].integer > 0 &&
        p.nodes[x.right].integer <= 2147483647 {
        perf_note(
            p,
            rows,
            n.token,
            "resize-tail",
            "Shrinking by a positive literal uses the general resize checks and growth branch. Consider pop_n for this count if underflow traps and view lifetimes permit."
        );
    } else if x.integer == T_PLUS &&
        perf_number(p, x.right, 1) &&
        perf_scalar(
            p,
            x.next
        ) {
        perf_note(
            p,
            rows,
            n.token,
            "resize-push",
            "Growing by exactly one scalar via resize emits general growth and fill code. Consider push if length overflow, capacity and failure behavior permit."
        );
    }
}
