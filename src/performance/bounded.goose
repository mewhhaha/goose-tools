// Bulk operations need a real space proof. A growable array is not known
// to have space just because its length is zero. Limited arrays have a
// static capacity. A pop_n that just succeeded also proves that the same
// ordinary owner previously held at least that many additional elements.
import performance.shrink;
import performance.evidence;

fn perf_limited(p: const Program&, ty: i64) -> bool {
    if ty < 0 { return false; }
    let t = p.types[ty];
    return t.kind == TY_ARRAY &&
        t.array_kind == A_LIMITED &&
        !t.length_explicit &&
        t.storage == 0 &&
        !t.holds_linear &&
        t.element >= TYPE_I8 &&
        t.element <= TYPE_U64 &&
        t.count > 0 &&
        t.count <= 2147483647;
}

fn perf_small_count(p: const Program&, id: i64) -> i64 {
    if id < 0 { return -1; }
    let n = p.nodes[id];
    if n.kind != N_INTEGER ||
        n.type_id != TYPE_I64 ||
        n.integer < 0 ||
        n.integer > 2147483647 ||
        (n.flags & (F_CHECKED | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != F_CHECKED { return -1; }
    return n.integer;
}

fn perf_dynamic_limit(p: const Program&, ty: i64) -> bool {
    if ty < 0 { return false; }
    let t = p.types[ty];
    return t.kind == TY_ARRAY &&
        t.array_kind == A_LIMITED &&
        t.count < 0 &&
        t.size == 6 * p.pointer_bytes &&
        !t.length_explicit &&
        t.storage == 0 &&
        !t.holds_linear &&
        t.element >= TYPE_I8 &&
        t.element <= TYPE_U64;
}

// [..N] has zero live elements. On the direct backend the constructor
// has already checked N * stride and reserved those bytes before the
// next statement. A runtime expression for N is not a literal bound.
fn perf_reserved(p: const Program&, decl: i64, target: i64) -> i64 {
    let dst = p.nodes[target];
    let d = p.nodes[decl];
    if d.right < 0 ||
        d.symbol != dst.symbol ||
        d.type_id != dst.type_id ||
        (!perf_dynamic_limit(p, dst.type_id) && !perf_plain_buffer(p, target)) { return -1; }
    let a = p.nodes[d.right];
    if a.kind != N_ARRAY ||
        a.first >= 0 ||
        a.right >= 0 ||
        a.next >= 0 ||
        a.type_id != dst.type_id ||
        a.third < 0 ||
        (a.flags & (F_REUSABLE | F_LINEAR_MOVE)) != 0 {
        return -1;
    }
    return perf_small_count(p, a.third);
}

fn perf_room(
    p: const Program&,
    step: PerfStep,
    target: i64,
    count: i64
) -> PerfEvidence {
    let prev = step.previous;
    let dst = p.nodes[target];
    let none = PerfEvidence {};
    let kind = perf_receiver(p, target);
    if prev < 0 || kind < 0 || !perf_place(p, target) || !perf_same_place(p, target, target) {
        return none;
    }
    // A preceding operation on a stable place can prove space on
    // either a local or a direct array reference. Use the actual field
    // declaration, not just its name or the outer record's type.
    let member = dst.kind == N_MEMBER;
    let base = if member { perf_unwrap(p, dst.left) } else { target };
    if base < 0 || p.nodes[base].kind != N_NAME || p.nodes[base].symbol < 0 { return none; }
    let variable = p.nodes[base];
    let s = p.symbols[variable.symbol];
    if s.node < 0 || s.type_id != variable.type_id || s.type_id < 0 { return none; }
    if member {
        if dst.symbol < 0 || dst.type_id != kind { return none; }
        let field = p.nodes[dst.symbol];
        if field.kind != N_FIELD ||
            field.type_id != kind ||
            (field.flags & (F_REFERENCE | F_PAD | F_REUSABLE)) != 0 { return none; }
    }
    let decl = p.nodes[s.node];
    if s.flags == S_PARAMETER {
        if decl.kind != N_PARAM ||
            p.types[s.type_id].kind != TY_REF ||
            (p.types[s.type_id].flags & (TF_CONST | TF_OPTIONAL | TF_LINEAR)) != 0 { return none; }
    } else if s.flags != S_MUTABLE ||
        decl.kind != N_VARIABLE ||
        (decl.flags & (F_VAR | F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE | F_MULTI)) != F_VAR {
        return none;
    }
    let declared = if member || s.flags == S_PARAMETER { -1 } else { s.node };
    let before = p.nodes[prev];
    let t = p.types[kind];
    var e = PerfEvidence {
        token: before.token,
        receiver: target,
        iterations: count,
        element_bytes: p.types[t.element].size
    };
    let limited = perf_limited(p, kind);
    if declared == prev && before.right >= 0 {
        let init = p.nodes[before.right];
        if init.kind != N_ARRAY || init.first >= 0 || init.right >= 0 { return none; }
        if limited && init.third < 0 && t.count >= count {
            e.fact = "empty limited array";
            e.room = t.count;
            return e;
        }
        let room = perf_reserved(p, declared, target);
        if room < count { return none; }
        e.fact = "empty array with reserved capacity";
        e.token = p.nodes[init.third].token;
        e.room = room;
        return e;
    }
    if before.kind != N_CALL || !perf_same_place(p, target, before.first) { return none; }
    let grow = perf_plain_buffer(p, target);
    let prior = step.prior;
    let adjacent = prior >= 0 && p.nodes[prior].next == prev;
    if perf_builtin(p, prev, 29) {
        if limited && t.count >= count {
            e.fact = "empty limited array";
            e.room = t.count;
            return e;
        }
        // Clearing alone proves nothing about growable capacity. A
        // completed resize immediately before the clear establishes
        // the earlier extent. Neither operation drops the reservation.
        if !grow ||
            !adjacent ||
            !perf_builtin(p, prior, 28) ||
            !perf_same_place(p, target, p.nodes[prior].first) { return none; }
        let room = perf_small_count(p, perf_second(p, prior));
        if room < count { return none; }
        e.fact = "previous live length before clear";
        e.token = p.nodes[prior].token;
        e.room = room;
        return e;
    }
    // A nonempty limited array needs an upper bound on the used slots.
    // Keep the resize and all its effects, including a possible failure.
    if perf_builtin(p, prev, 28) {
        let size = perf_second(p, prev);
        if size < 0 || p.nodes[size].next >= 0 && !perf_scalar(p, p.nodes[size].next) { return none; }
        let used = perf_small_count(p, size);
        let cap = if limited { t.count } else if adjacent && prior == declared {
            perf_reserved(p, declared, target)
        } else { -1 };
        if used < 0 || cap - used < count { return none; }
        e.room = cap - used;
        e.fact = "reserved capacity minus established length";
        e.extend = used > 0;
        return e;
    }
    if !grow { return none; }
    // One following literal push consumes one of the slots. Never
    // carry free space past an argument that could touch this buffer.
    var released = prev;
    var spent = 0;
    if perf_builtin(p, prev, 24) && adjacent {
        let item = perf_second(p, prev);
        if item < 0 || p.nodes[item].kind != N_INTEGER || p.nodes[item].next >= 0 { return none; }
        released = prior;
        spent = 1;
    }
    if !perf_builtin(p, released, 27) ||
        !perf_same_place(p, target, p.nodes[released].first) { return none; }
    let slots = perf_small_count(p, perf_second(p, released));
    if slots - spent < count { return none; }
    e.token = p.nodes[released].token;
    e.fact = if spent == 0 { "released buffer space" } else {
        "released buffer space minus one push"
    };
    e.room = slots - spent;
    e.extend = true;
    return e;
}

// The public fix keeps both gaps inside the braces, including CRLF.
// Only discard a flat, comment-free header and one flat method call.
fn perf_simple_push(
    p: const Program&,
    loop_node: Node,
    open: i64,
    call: Node,
    end: i64
) -> bool {
    let start = loop_node.token;
    let push = call.token;
    if start < 0 ||
        open != start + 4 ||
        push < open + 3 ||
        end != push + 5 ||
        end >= p.tokens.len ||
        p.tokens[start].kind != T_FOR ||
        p.tokens[start + 1].kind != T_IDENT ||
        p.tokens[start + 2].kind != T_IN ||
        p.tokens[open].kind != T_LCURLY ||
        p.tokens[push - 1].kind != T_DOT ||
        !token_is(p, push, "push") ||
        p.tokens[push + 1].kind != T_LPAREN ||
        p.tokens[push + 3].kind != T_RPAREN ||
        p.tokens[end - 1].kind != T_SEMI ||
        p.tokens[end].kind != T_RCURLY ||
        (end + 1 < p.tokens.len && p.tokens[end + 1].kind == T_SEMI) ||
        !perf_flat_tokens(p, start, open) ||
        !perf_layout_gap(p, open) ||
        !perf_flat_tokens(p, open + 1, end - 1) ||
        !perf_layout_gap(p, end - 1) {
        return false;
    }
    let dst = perf_label(p, call.first, p.tokens[open].source);
    return dst.len > 0 && dst == p.text[p.tokens[open + 1].start..p.tokens[push - 2].end];
}

fn perf_fixed_source(p: const Program&, seq: Node, elem: i64) -> bool {
    if seq.kind != N_NAME || seq.symbol < 0 || seq.type_id < 0 { return false; }
    let s = p.symbols[seq.symbol];
    let ty = p.types[seq.type_id];
    if s.type_id != seq.type_id ||
        s.node < 0 ||
        ty.kind != TY_ARRAY ||
        ty.array_kind != A_FIXED ||
        ty.storage != 0 ||
        ty.holds_linear ||
        ty.element != elem { return false; }
    if s.flags == S_PARAMETER { return true; }
    let d = p.nodes[s.node];
    if (s.flags & ~S_MUTABLE) != 0 ||
        d.kind != N_VARIABLE ||
        d.symbol != seq.symbol ||
        d.first >= 0 ||
        d.right < 0 ||
        (d.flags & (F_REFERENCE | F_LINEAR_MOVE |
            F_REUSABLE | F_MULTI | F_SYNTHETIC)) != 0 { return false; }
    let init = p.nodes[d.right];
    return init.kind == N_ARRAY || init.kind == N_FILL;
}

fn perf_bounded(
    p: const Program&,
    step: PerfStep,
    rows: LintRow[>..]&
) -> bool {
    let n = p.nodes[step.id];
    if step.previous < 0 ||
        n.kind != N_FOR ||
        n.first < 0 ||
        n.left < 0 ||
        n.right < 0 ||
        p.nodes[n.first].next >= 0 ||
        (n.flags & (F_REFERENCE | F_DIVERGES)) != 0 { return false; }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.right >= 0 ||
        !perf_builtin(p, body.first, 24) { return false; }
    let op = p.nodes[body.first];
    let arg = perf_second(p, body.first);
    if op.next >= 0 || arg < 0 || p.nodes[arg].next >= 0 { return false; }
    let ty = perf_receiver(p, op.first);
    if ty < 0 || (!perf_limited(p, ty) && !perf_dynamic_limit(p, ty) && !perf_grow(p, ty)) {
        return false;
    }
    let elem = p.types[ty].element;
    let value = p.nodes[arg];
    let seq = p.nodes[n.left];
    let count = perf_iterations(p, n.left);
    if count < 8 ||
        count > 2147483647 ||
        seq.token != n.token + 3 ||
        value.type_id != elem ||
        value.token != op.token + 2 ||
        !perf_simple_push(
            p,
            n,
            body.token,
            op,
            op.token + 5
        ) { return false; }
    var e = perf_room(
        p,
        step,
        op.first,
        count
    );
    if e.token < 0 { return false; }
    let end = op.token + 5;
    if seq.kind == N_INTEGER &&
        seq.type_id == TYPE_I64 &&
        p.tokens[seq.token].kind == T_INTLIT &&
        value.kind == N_INTEGER &&
        p.tokens[value.token].kind == T_INTLIT &&
        elem >= TYPE_I8 &&
        elem <= TYPE_U64 {
        perf_note(
            p,
            rows,
            n.token,
            "bounded-fill",
            "Every push writes the same integer literal and publishes length. Space for the full loop is proven. Resize with that fill to publish one final length.",
            false,
            body.token,
            end,
            step.id
        );
    } else if perf_fixed_source(p, seq, elem) &&
        elem >= TYPE_I8 &&
        elem <= TYPE_U64 &&
        perf_binding(p, arg, p.nodes[n.first].symbol) &&
        p.tokens[value.token].kind == T_IDENT &&
        p.tokens[seq.token].kind == T_IDENT {
        e.input = n.left;
        perf_note(
            p,
            rows,
            n.token,
            "bounded-append",
            "The entire fixed integer input fits in the separate destination buffer. One append uses a bulk copy and one length update instead of one push per element.",
            false,
            body.token,
            end,
            step.id
        );
    } else { return false; }
    rows[rows.len - 1].evidence = e;
    return true;
}

fn perf_bulk_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    let n = p.nodes[row.expression];
    let open = row.reuse;
    let op = p.nodes[p.nodes[n.right].first];
    let end = op.token + 5;
    let dst = perf_label(p, op.first, p.tokens[open].source);
    let seq = token_text(p, p.nodes[n.left].token);
    let fill = row.rule == "bounded-fill";
    out.append(dst);
    out.append(if fill { ".resize(" } else { ".append(" });
    let gap = p.text[p.tokens[open].end..p.tokens[open + 1].start];
    if contains(gap, '\n') {
        out.append(gap);
    }
    if fill && row.evidence.extend {
        out.append(dst);
        out.append(".len + ");
    }
    out.append(seq);
    if fill {
        out.append(", ");
        out.append(token_text(p, op.token + 2));
    }
    let closing_gap = p.text[p.tokens[end - 1].end..p.tokens[end].start];
    if contains(closing_gap, '\n') {
        out.append(closing_gap);
    }
    out.append(");");
}
