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

fn perf_room(
    p: const Program&,
    prev: i64,
    target: i64,
    count: i64
) -> PerfEvidence {
    let dst = p.nodes[target];
    let none = PerfEvidence {};
    if prev < 0 ||
        dst.kind != N_NAME ||
        dst.symbol < 0 ||
        dst.type_id < 0 ||
        p.symbols[dst.symbol].flags != S_MUTABLE ||
        p.symbols[dst.symbol].type_id != dst.type_id { return none; }
    let declared = p.symbols[dst.symbol].node;
    if declared < 0 ||
        p.nodes[declared].kind != N_VARIABLE ||
        (p.nodes[declared].flags & (F_VAR | F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE | F_MULTI)) != F_VAR {
        return none;
    }
    let before = p.nodes[prev];
    let t = p.types[dst.type_id];
    var e = PerfEvidence {
        token: before.token,
        receiver: target,
        iterations: count,
        element_bytes: p.types[t.element].size
    };
    if perf_limited(p, dst.type_id) && t.count >= count {
        if declared == prev && before.right >= 0 {
            let init = p.nodes[before.right];
            if init.kind != N_ARRAY ||
                init.first >= 0 ||
                init.right >= 0 ||
                init.third >= 0 { return none; }
        } else if !perf_builtin(p, prev, 29) ||
            !perf_same_place(p, target, before.first) { return none; }
        e.fact = "empty limited array";
        e.room = t.count;
        return e;
    }
    if perf_plain_buffer(p, target) &&
        perf_builtin(p, prev, 27) &&
        perf_same_place(p, target, before.first) {
        let amount = perf_second(p, prev);
        if amount >= 0 &&
            p.nodes[amount].kind == N_INTEGER &&
            p.nodes[amount].type_id == TYPE_I64 &&
            p.nodes[amount].integer >= count {
            e.fact = "released buffer space";
            e.room = p.nodes[amount].integer;
            return e;
        }
    }
    return none;
}

fn perf_layout_gap(p: const Program&, i: i64) -> bool {
    let a = p.tokens[i];
    let b = p.tokens[i + 1];
    if a.source != b.source || a.end > b.start { return false; }
    for c in p.text[a.end..b.start] {
        if c != ' ' &&
            c != '\t' &&
            c != '\n' &&
            c != '\r' { return false; }
    }
    return true;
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
    if start < 0 ||
        open != start + 4 ||
        end != open + 8 ||
        end >= p.tokens.len ||
        p.tokens[start].kind != T_FOR ||
        p.tokens[start + 1].kind != T_IDENT ||
        p.tokens[start + 2].kind != T_IN ||
        p.tokens[open].kind != T_LCURLY ||
        p.nodes[call.first].token != open + 1 ||
        p.tokens[open + 1].kind != T_IDENT ||
        p.tokens[open + 2].kind != T_DOT ||
        call.token != open + 3 ||
        !token_is(p, call.token, "push") ||
        p.tokens[open + 4].kind != T_LPAREN ||
        p.tokens[open + 6].kind != T_RPAREN ||
        p.tokens[open + 7].kind != T_SEMI ||
        p.tokens[end].kind != T_RCURLY ||
        (end + 1 < p.tokens.len && p.tokens[end + 1].kind == T_SEMI) { return false; }
    return perf_flat_tokens(p, start, open) &&
        perf_layout_gap(p, open) &&
        perf_flat_tokens(p, open + 1, end - 1) &&
        perf_layout_gap(p, end - 1);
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
    let dst = p.nodes[op.first];
    if dst.type_id < 0 ||
        (!perf_limited(p, dst.type_id) && !perf_grow(p, dst.type_id)) { return false; }
    let elem = p.types[dst.type_id].element;
    let value = p.nodes[arg];
    let seq = p.nodes[n.left];
    let count = perf_iterations(p, n.left);
    if count < 8 ||
        count > 2147483647 ||
        seq.token != n.token + 3 ||
        value.type_id != elem ||
        value.token != body.token + 5 ||
        !perf_simple_push(
            p,
            n,
            body.token,
            op,
            body.token + 8
        ) { return false; }
    var e = perf_room(
        p,
        step.previous,
        op.first,
        count
    );
    if e.token < 0 { return false; }
    let end = body.token + 8;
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
    } else if seq.kind == N_NAME &&
        seq.symbol >= 0 &&
        seq.type_id >= 0 &&
        p.symbols[seq.symbol].flags == S_PARAMETER &&
        p.symbols[seq.symbol].type_id == seq.type_id &&
        p.types[seq.type_id].kind == TY_ARRAY &&
        p.types[seq.type_id].array_kind == A_FIXED &&
        p.types[seq.type_id].storage == 0 &&
        p.types[seq.type_id].element == elem &&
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
            "The entire fixed integer input fits in this separate local buffer. One append uses a bulk copy and one length update instead of one push per element.",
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
    let dst = token_text(p, open + 1);
    let seq = token_text(p, p.nodes[n.left].token);
    let fill = row.rule == "bounded-fill";
    out.append(dst);
    out.append(if fill { ".resize(" } else { ".append(" });
    let gap = p.text[p.tokens[open].end..p.tokens[open + 1].start];
    if contains(gap, '\n') {
        out.append(gap);
    }
    if fill && perf_grow(p, p.nodes[row.evidence.receiver].type_id) {
        out.append(dst);
        out.append(".len + ");
    }
    out.append(seq);
    if fill {
        out.append(", ");
        out.append(token_text(p, open + 5));
    }
    let closing_gap = p.text[p.tokens[open + 7].end..p.tokens[open + 8].start];
    if contains(closing_gap, '\n') {
        out.append(closing_gap);
    }
    out.append(");");
}
