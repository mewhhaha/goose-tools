// Expose cg_try_wide_load only for a complete, little-endian word.
// Prove every index separately. A failed scalar load can have a different
// source location from a failing combined load, even for pure arithmetic.
import performance.shrink;

// Cheap necessary condition for the shared program census.
fn perf_word_candidate(p: const Program&, n: Node) -> bool {
    if n.kind != N_BINARY ||
        (n.integer != T_PLUS && n.integer != T_XOR) ||
        n.right < 0 ||
        n.left < 0 { return false; }
    let x = p.nodes[n.right];
    return x.kind == N_BINARY &&
        (x.integer == T_MUL || x.integer == T_SHL) &&
        x.right >= 0 &&
        p.nodes[x.right].kind == N_INTEGER &&
        x.left >= 0 &&
        p.nodes[x.left].kind == N_CAST &&
        p.nodes[x.left].left >= 0 &&
        p.nodes[p.nodes[x.left].left].kind == N_INDEX;
}

fn perf_word_type(ty: i64) -> const u8[:] {
    if ty == TYPE_I64 { return "i64"; }
    if ty == TYPE_U64 { return "u64"; }
    if ty == TYPE_U32 { return "u32"; }
    if ty == TYPE_I32 { return "i32"; }
    if ty == TYPE_U16 { return "u16"; }
    return "";
}

// The only nonconstant leaves are direct reads from a single byte
// sequence. Products must fit at their actual arithmetic width. No signed
// intermediate can enter its sign bit. Each addition/XOR joins disjoint bits.
fn perf_word_byte(
    p: const Program&,
    id: i64,
    ty: i64,
    lane: i64
) -> i64 {
    if id < 0 { return -1; }
    var at = id;
    let reject = F_DISPATCH | F_LINEAR_MOVE | F_FROM_END | F_DIVERGES | F_REFERENCE_CONTEXT;
    if lane > 0 {
        let term = p.nodes[at];
        if term.kind != N_BINARY ||
            term.type_id != ty ||
            term.left < 0 ||
            term.right < 0 ||
            (term.flags & (F_CHECKED | reject | F_SYNTHETIC)) != F_CHECKED ||
            (term.aux >= 0 && term.aux != ty) ||
            (term.integer != T_MUL && term.integer != T_SHL) { return -1; }
        let amount = p.nodes[term.right];
        let need = if term.integer == T_MUL { 1 << (lane * 8) } else { lane * 8 };
        if amount.kind != N_INTEGER ||
            amount.integer != need ||
            amount.token < 0 ||
            p.tokens[amount.token].kind != T_INTLIT { return -1; }
        at = term.left;
    }
    let value = p.nodes[at];
    if value.kind == N_CAST {
        if value.left < 0 ||
            value.type_id != ty ||
            (value.flags & (F_CHECKED | reject)) != F_CHECKED { return -1; }
        at = value.left;
    } else if lane > 0 { return -1; }
    let x = p.nodes[at];
    if x.kind != N_INDEX ||
        x.type_id != TYPE_U8 ||
        x.left < 0 ||
        x.right < 0 ||
        (x.flags & (F_CHECKED | reject | F_SYNTHETIC)) != F_CHECKED { return -1; }
    let offset = p.nodes[x.right];
    let base = p.nodes[x.left];
    if base.kind != N_NAME ||
        base.symbol < 0 ||
        base.token < 0 ||
        p.tokens[base.token].kind != T_IDENT ||
        base.type_id < 0 ||
        p.symbols[base.symbol].type_id != base.type_id ||
        (base.flags & (F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != 0 ||
        offset.kind != N_INTEGER ||
        offset.integer != lane ||
        offset.token < 0 ||
        p.tokens[offset.token].kind != T_INTLIT ||
        !perf_raw_sequence(p, x.left, TYPE_U8) { return -1; }
    return x.left;
}

// A false OR proves both sides false. Every operand to the right of
// the length test must be a read-only length check on the same sequence.
// No helper call or write can invalidate the saved lower bound.
fn perf_word_check(
    p: const Program&,
    id: i64,
    base: i64
) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    if n.kind != N_BINARY ||
        n.integer < T_EQ ||
        n.integer > T_GTEQ ||
        n.left < 0 ||
        n.right < 0 ||
        (n.flags & (F_DISPATCH | F_SYNTHETIC)) != 0 ||
        p.nodes[n.right].kind != N_INTEGER { return false; }
    var at = n.left;
    let term = p.nodes[at];
    if term.kind == N_BINARY &&
        term.integer == T_MOD &&
        term.right >= 0 &&
        (term.flags & (F_DISPATCH | F_SYNTHETIC)) == 0 &&
        p.nodes[term.right].kind == N_INTEGER &&
        p.nodes[term.right].integer > 0 {
        at = term.left;
    }
    return perf_builtin(p, at, 21) &&
        perf_same_place(p, base, p.nodes[at].first);
}

fn perf_word_proof(
    p: const Program&,
    step: PerfStep,
    base: i64,
    width: i64
) -> i64 {
    let n = p.nodes[base];
    let t = p.types[n.type_id];
    if t.kind == TY_ARRAY && t.array_kind == A_FIXED {
        if t.count >= width { return n.token; }
        return -1;
    }
    if t.kind != TY_SLICE && !perf_plain_buffer(p, base) { return -1; }
    if step.previous < 0 {
        if step.enclosing < 0 { return -1; }
        let branch = p.nodes[step.enclosing];
        if branch.kind == N_IF &&
            branch.right == step.parent &&
            perf_at_least(
                p,
                branch.left,
                base,
                width,
                true
            ) {
            return p.nodes[branch.left].token;
        }
        return -1;
    }
    let prev = p.nodes[step.previous];
    if prev.kind != N_IF ||
        prev.third >= 0 ||
        prev.left < 0 ||
        prev.right < 0 ||
        (p.nodes[prev.right].flags & F_DIVERGES) == 0 { return -1; }
    var test = prev.left;
    for depth in 4 {
        if perf_at_least(
            p,
            test,
            base,
            width,
            false
        ) {
            return p.nodes[test].token;
        }
        let x = p.nodes[test];
        if x.kind != N_BINARY ||
            x.integer != T_OROR ||
            x.left < 0 ||
            (x.flags & (F_DISPATCH | F_SYNTHETIC)) != 0 ||
            !perf_word_check(p, x.right, base) { return -1; }
        test = x.left;
    }
    return -1;
}

// Normalize only a nonnegative literal or a stable base plus such a
// literal. The base is a node ID, or -1 for an absolute position.
fn perf_byte_offset(p: const Program&, id: i64) -> i64, i64 {
    if id < 0 { return -1, 0; }
    let n = p.nodes[id];
    if n.kind == N_INTEGER && n.integer >= 0 { return -1, n.integer; }
    if n.kind == N_BINARY &&
        n.integer == T_PLUS &&
        n.left >= 0 &&
        n.right >= 0 &&
        (n.flags & F_DISPATCH) == 0 {
        let amount = p.nodes[n.right];
        if amount.kind == N_INTEGER && amount.integer >= 0 { return n.left, amount.integer; }
    }
    return id, 0;
}

// A wide load can be slower immediately after a smaller overlapping
// store. This is a reason to abstain, never a proof of independence.
// Return the written lane relative to the read, or eight for no match.
fn perf_written_lane(p: const Program&, store: i64, input: i64) -> i64 {
    if store < 0 || input < 0 { return 8; }
    let write = p.nodes[store];
    if write.kind != N_ASSIGN || write.left < 0 { return 8; }
    let index = p.nodes[write.left];
    if index.kind != N_INDEX ||
        index.type_id != TYPE_U8 ||
        index.right < 0 ||
        (index.flags & (F_FROM_END | F_DISPATCH)) != 0 { return 8; }
    let arg = p.nodes[input];
    let slice = arg.kind == N_SLICE;
    if slice && (arg.flags & (F_FROM_END | F_DISPATCH)) != 0 { return 8; }
    if !perf_same_place(p, index.left, if slice { arg.left } else { input }) { return 8; }
    let a, at = perf_byte_offset(p, index.right);
    let b, start = perf_byte_offset(p, if slice { arg.right } else { -1 });
    if at < start || ((a >= 0 || b >= 0) && !perf_same_place(p, a, b)) { return 8; }
    return min(8, at - start);
}

// A store in the caller can be next to the read after inlining. Remember
// the lowest overlapping lane for the actual parameter symbol. A single
// such use vetoes the edit for all callers, independent of walk order.
fn perf_word_caller(p: const Program&, step: PerfStep, owner: i64, lanes: u8[>..]&) {
    let parent = p.nodes[step.parent].kind;
    let store = if parent == N_BLOCK { step.previous } else { step.prior };
    if store < 0 ||
        p.nodes[store].kind != N_ASSIGN ||
        (parent != N_ASSIGN &&
            parent != N_VARIABLE &&
            parent != N_RETURN &&
            parent != N_BLOCK &&
            !(parent == N_CALL && p.nodes[step.parent].first == step.id)) ||
        !perf_call(p, step.id) { return; }
    let call = p.nodes[step.id];
    if p.nodes[call.first].next >= 0 { return; }
    let lane = perf_written_lane(p, store, call.first);
    if lane >= 8 { return; }
    let f = p.nodes[owner];
    if f.kind != N_FUNCTION || f.first < 0 || p.nodes[f.first].next >= 0 { return; }
    let param = p.nodes[f.first].symbol;
    if param < 0 { return; }
    if lanes.len == 0 { lanes.resize(p.symbols.len, 8); }
    if lane < lanes[param] { lanes[param] = lane as u8; }
}

// Exact statement boundaries keep a different precedence from capturing
// a neighbouring expression. Permit line breaks only at the term joins,
// and keep those gaps verbatim. Reject comments within the replaced bytes.
fn perf_word_end(
    p: const Program&,
    start: i64,
    base: i64,
    width: i64
) -> i64 {
    if start < 1 || start >= p.tokens.len { return -1; }
    var joins = 0;
    var reads = 0;
    let source = p.tokens[start - 1].source;
    let spelling = token_text(p, p.nodes[base].token);
    for i in start..min(start + 144, p.tokens.len) {
        let tok = p.tokens[i];
        if tok.source != source || tok.start < p.tokens[i - 1].end { return -1; }
        if tok.kind == T_SEMI {
            if joins == width - 1 && reads == width { return i - 1; }
            return -1;
        }
        let join = tok.kind == T_PLUS || tok.kind == T_XOR;
        if i > start {
            let prev = p.tokens[i - 1].kind;
            if join || prev == T_PLUS || prev == T_XOR {
                if !perf_layout_gap(p, i - 1) { return -1; }
            } else if !perf_flat_tokens(p, i - 1, i) { return -1; }
        }
        if join {
            joins++;
        } else if tok.kind == T_IDENT {
            if !token_is(p, i, spelling) { return -1; }
            reads++;
        } else if tok.kind != T_INTLIT &&
            tok.kind != T_LBRACKET &&
            tok.kind != T_RBRACKET &&
            tok.kind != T_LPAREN &&
            tok.kind != T_RPAREN &&
            tok.kind != T_AS &&
            tok.kind != T_TI64 &&
            tok.kind != T_TU64 &&
            tok.kind != T_TU32 &&
            tok.kind != T_TI32 &&
            tok.kind != T_TU16 &&
            tok.kind != T_MUL &&
            tok.kind != T_SHL { return -1; }
    }
    return -1;
}

fn perf_word(
    p: const Program&,
    step: PerfStep,
    seen: const u8[:],
    rows: LintRow[>..]&
) {
    let n = p.nodes[step.id];
    var value = n.right;
    var start = n.token + 1;
    if n.kind == N_VARIABLE {
        if !perf_let(p, n) ||
            start >= p.tokens.len ||
            p.tokens[start].kind != T_ASSIGN { return; }
        start++;
    } else if n.kind == N_RETURN {
        if (n.flags & F_IMPLICIT_RETURN) != 0 ||
            p.tokens[n.token].kind != T_RETURN { return; }
        value = n.first;
    } else if n.kind != N_ASSIGN ||
        n.integer != T_ASSIGN ||
        p.tokens[n.token].kind != T_ASSIGN ||
        !perf_place(p, n.left) { return; }
    if value < 0 { return; }
    let expression = p.nodes[value];
    if expression.next >= 0 ||
        expression.token < start ||
        seen[expression.token] != 1 ||
        !perf_word_candidate(p, expression) { return; }
    let ty = expression.type_id;
    if perf_word_type(ty).len == 0 { return; }
    var at = value;
    var parts: i64[8] = [0; 8];
    var width = 1;
    while perf_word_candidate(p, p.nodes[at]) {
        let term = p.nodes[at];
        if width >= 8 ||
            term.type_id != ty ||
            (term.aux >= 0 && term.aux != ty) ||
            (term.flags & (F_CHECKED | F_REACHABLE | F_SYNTHETIC | F_DISPATCH | F_LINEAR_MOVE | F_DIVERGES)) != (F_CHECKED | F_REACHABLE) {
            return;
        }
        parts[width] = term.right;
        width++;
        at = term.left;
    }
    let bits = p.types[ty].count;
    if (width != 2 && width != 4 && width != 8) ||
        width * 8 > bits ||
        (width * 8 == bits && (p.types[ty].flags & TF_UNSIGNED) == 0) { return; }
    let base = perf_word_byte(
        p,
        at,
        ty,
        0
    );
    if base < 0 { return; }
    for lane in 1..width {
        let input = perf_word_byte(
            p,
            parts[width - lane],
            ty,
            lane
        );
        if !perf_same_place(p, base, input) { return; }
    }
    let proof = perf_word_proof(
        p,
        step,
        base,
        width
    );
    if proof < 0 { return; }
    let write = if step.previous < 0 || p.nodes[step.previous].kind == N_IF { step.prior } else {
        step.previous
    };
    if perf_written_lane(p, write, base) < width { return; }
    let end = perf_word_end(
        p,
        start,
        base,
        width
    );
    if end < expression.token { return; }
    perf_note(
        p,
        rows,
        start,
        "wide-byte-load",
        "Separate byte loads assemble disjoint little-endian lanes. Every index is in bounds. Shift and OR the same bytes so direct Wasm can use a wide load in ordinary memory. An overlapping byte write just before the read can make it slower.",
        false,
        start,
        end,
        value
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: proof,
        fact: "proven byte extent",
        input: base,
        operations: width,
        element_bytes: 1
    };
}

fn perf_word_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    let name = token_text(p, p.nodes[row.evidence.input].token);
    let ty = perf_word_type(p.nodes[row.expression].type_id);
    format(out, name, "[0]");
    var next = row.reuse;
    for lane in 1..row.evidence.operations {
        while p.tokens[next].kind != T_PLUS && p.tokens[next].kind != T_XOR {
            next++;
        }
        let before = p.text[p.tokens[next - 1].end..p.tokens[next].start];
        let after = p.text[p.tokens[next].end..p.tokens[next + 1].start];
        out.append(if before.len > 0 { before } else { " " });
        out.push('|');
        out.append(if after.len > 0 { after } else { " " });
        format(
            out,
            "((",
            name,
            "[",
            lane,
            "] as ",
            ty,
            ") << ",
            lane * 8,
            ")"
        );
        next++;
    }
}
