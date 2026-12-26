// A descending copy to higher indices must preserve the counter, bounds
// failures and any stores made before a failure. The first transfer stays
// intact. It proves that the upper end of both views is in bounds.
import performance.bounded;

fn perf_right_candidate(p: const Program&, n: Node) -> bool {
    if n.kind != N_WHILE || n.left < 0 || n.right < 0 || n.third >= 0 { return false; }
    let test = p.nodes[n.left];
    let body = p.nodes[n.right];
    if test.kind != N_BINARY ||
        test.integer != T_GT ||
        body.kind != N_BLOCK ||
        body.first < 0 ||
        body.right >= 0 { return false; }
    let copy = p.nodes[body.first];
    if copy.kind != N_ASSIGN ||
        copy.integer != T_ASSIGN ||
        copy.left < 0 ||
        copy.right < 0 ||
        copy.next < 0 { return false; }
    let step = p.nodes[copy.next];
    return step.kind == N_ASSIGN &&
        step.integer == T_MINUSEQ &&
        step.next < 0 &&
        step.left >= 0 &&
        step.right >= 0 &&
        p.nodes[copy.left].kind == N_INDEX &&
        p.nodes[copy.right].kind == N_INDEX;
}

// An ordinary integer or a packed plain record whose entire representation
// consists of integer and boolean fields. Reject padding, references, pool
// indices, nested storage and fields with any unaccounted-for representation.
fn perf_movable_element(p: const Program&, id: i64) -> bool {
    if id >= TYPE_I8 && id <= TYPE_U64 { return true; }
    if id < 0 { return false; }
    let t = p.types[id];
    // A wide record can favor the compiler's copy of each individual
    // slot even on long runs. Keep the edit to records up to 32 bytes.
    if t.kind != TY_STRUCT ||
        t.size > 32 ||
        t.declaration < 0 ||
        t.first < 0 ||
        t.flags != 0 ||
        t.storage != 0 ||
        t.holds_linear ||
        t.is_coro_state ||
        t.has_frame ||
        p.nodes[t.declaration].kind != N_STRUCT ||
        (p.nodes[t.declaration].flags & (F_ROOT | F_VARIABLE_MODE)) != 0 { return false; }
    var cursor = 0;
    var at = t.first;
    var budget = 64;
    while at >= 0 {
        let f = p.nodes[at];
        if budget <= 0 ||
            f.kind != N_FIELD ||
            f.integer != cursor ||
            (f.flags & (F_PAD | F_REFERENCE | F_REUSABLE)) != 0 ||
            f.type_id < TYPE_BOOL ||
            f.type_id > TYPE_U64 { return false; }
        cursor += p.types[f.type_id].size;
        budget--;
        at = f.next;
    }
    return cursor == t.size && cursor > 0;
}

// A signed variable may be negative. Keep the original scalar loop on
// that path, including the first failing assignment. A literal or saved
// length permits replacing the outer while by a single if.
fn perf_right_limit(p: const Program&, id: i64) -> bool {
    let n = p.nodes[id];
    if n.kind == N_INTEGER { return n.integer >= 0; }
    let decl = p.symbols[n.symbol].node;
    return decl >= 0 &&
        perf_let(p, p.nodes[decl]) &&
        perf_count_seed(p, p.nodes[decl].right);
}

// Suppress the rule if the entire useful path is statically excluded.
// Use only the checker's closed expressions and adjacent initializers.
// These facts can veto a suggestion. The fix never depends on them.
fn perf_right_useful(
    p: Program&,
    c: Checker&,
    site: PerfStep,
    ty: i64
) -> bool {
    let test = p.nodes[p.nodes[site.id].left];
    let limit = p.nodes[test.right];
    let counter = p.symbols[p.nodes[test.left].symbol].node;
    var bound = perf_constant(p, c, test.right);
    if !bound.valid && limit.kind == N_NAME && perf_cursor_local(p, limit.symbol) {
        let local = p.symbols[limit.symbol].node;
        if local == site.previous || (local == site.prior && counter == site.previous) {
            bound = perf_constant(p, c, p.nodes[local].right);
        }
    }
    let floor = if bound.valid { bound.value } else { 0 };
    if floor < 0 { return false; }
    let t = p.types[ty];
    // A single transfer leaves no bulk work. With byte slots, the
    // fixed and growable trials only consistently favored a move from
    // twelve positions onward. Unknown lengths still need profiling.
    let cutoff = if p.types[t.element].size == 1 { 11 } else { 1 };
    if t.array_kind == A_FIXED && floor >= t.count - 1 - cutoff { return false; }
    if site.previous != counter { return true; }
    let initial = p.nodes[counter].right;
    if perf_equal_value(p, initial, test.right) { return false; }
    let high = perf_constant(p, c, initial);
    if !high.valid { return true; }
    if t.array_kind == A_FIXED && high.value >= t.count { return false; }
    return high.value > floor && high.value - floor > cutoff;
}

fn perf_shift_right(
    p: Program&,
    c: Checker&,
    site: PerfStep,
    rows: LintRow[>..]&
) -> bool {
    let id = site.id;
    let n = p.nodes[id];
    if !perf_right_candidate(p, n) { return false; }
    let test = p.nodes[n.left];
    let body = p.nodes[n.right];
    let copy = p.nodes[body.first];
    let step = p.nodes[copy.next];
    let dst = p.nodes[copy.left];
    let src = p.nodes[copy.right];
    if test.left < 0 ||
        test.right < 0 ||
        test.type_id != TYPE_BOOL ||
        dst.right < 0 ||
        src.right < 0 ||
        copy.first >= 0 ||
        step.first >= 0 ||
        p.nodes[step.right].next >= 0 ||
        src.next >= 0 ||
        (n.flags & F_CHECKED) == 0 { return false; }
    let counter = p.nodes[test.left];
    let low = p.nodes[test.right];
    let ix = p.nodes[src.right];
    let reject = F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE | F_FROM_END;
    if ((test.flags | copy.flags | step.flags | dst.flags | src.flags | ix.flags | counter.flags | low.flags) & reject) != 0 ||
        counter.kind != N_NAME ||
        counter.type_id != TYPE_I64 ||
        !perf_cursor_local(p, counter.symbol) ||
        low.type_id != TYPE_I64 ||
        !((low.kind == N_INTEGER && low.integer >= 0 && low.integer <= 2147483647) ||
            (low.kind == N_NAME &&
                low.symbol != counter.symbol &&
                (perf_scalar(p, test.right) || perf_cursor_local(p, low.symbol)))) ||
        !perf_binding(p, step.left, counter.symbol) ||
        !perf_number(p, step.right, 1) ||
        !perf_binding(p, dst.right, counter.symbol) ||
        ix.kind != N_BINARY ||
        ix.integer != T_MINUS ||
        ix.type_id != TYPE_I64 ||
        !perf_binding(p, ix.left, counter.symbol) ||
        !perf_number(p, ix.right, 1) ||
        dst.type_id != src.type_id ||
        !perf_same_place(p, dst.left, src.left) { return false; }
    let ty = perf_receiver(p, dst.left);
    if ty < 0 { return false; }
    let t = p.types[ty];
    if t.kind != TY_ARRAY ||
        t.storage != 0 ||
        t.holds_linear ||
        t.length_explicit ||
        t.element != dst.type_id ||
        !perf_movable_element(p, t.element) ||
        !(t.array_kind == A_GROW &&
            t.length_storage < 0 &&
            t.size == 6 * p.pointer_bytes ||
            t.array_kind == A_FIXED &&
            t.count >= 8) { return false; }
    if !perf_right_useful(p, c, site, ty) { return false; }
    // Typed matching above is independent of spelling. Check the exact
    // ranges whose text the renderer copies, preserves or replaces.
    let begin = n.token;
    let open = body.token;
    let change = p.nodes[step.left].token;
    let end = change + 4;
    if begin < 0 ||
        open != begin + 4 ||
        end >= p.tokens.len ||
        counter.token != begin + 1 ||
        low.token != begin + 3 ||
        dst.token <= open + 1 ||
        dst.token >= src.token ||
        src.token + 6 != change ||
        step.token != change + 1 ||
        p.nodes[step.right].token != change + 2 ||
        p.tokens[begin].kind != T_WHILE ||
        p.tokens[begin + 1].kind != T_IDENT ||
        p.tokens[begin + 2].kind != T_GT ||
        p.tokens[begin + 3].kind != (if low.kind == N_NAME { T_IDENT } else { T_INTLIT }) ||
        p.tokens[open].kind != T_LCURLY ||
        p.tokens[dst.token].kind != T_LBRACKET ||
        p.tokens[change - 1].kind != T_SEMI ||
        p.tokens[change].kind != T_IDENT ||
        p.tokens[change + 1].kind != T_MINUSEQ ||
        p.tokens[change + 2].kind != T_INTLIT ||
        p.tokens[change + 3].kind != T_SEMI ||
        p.tokens[end].kind != T_RCURLY ||
        (end + 1 < p.tokens.len && p.tokens[end + 1].kind == T_SEMI) ||
        !perf_flat_tokens(p, begin, open) ||
        !perf_flat_tokens(p, change, change + 3) ||
        !perf_layout_gap(p, end - 1) { return false; }
    let source = p.tokens[begin].source;
    // The full first assignment is retained verbatim, including comments.
    for i in open..change {
        if p.tokens[i + 1].source != source || p.tokens[i + 1].start < p.tokens[i].end {
            return false;
        }
    }
    let path = perf_label(p, dst.left, source);
    if path.len == 0 ||
        path != p.text[p.tokens[open + 1].start..p.tokens[dst.token - 1].end] { return false; }
    let known = perf_right_limit(p, test.right);
    perf_note(
        p,
        rows,
        begin,
        "shift-right",
        if known {
            "The descending loop copies one element and updates a counter per position. Keep the first checked assignment, then move the overlapping range and set the counter once. The move can cost more on short shifts."
        } else {
            "The descending loop copies one element and updates a counter per position. Keep the first checked assignment and the negative-limit path. A nonnegative limit permits one overlapping move for the rest. The move can cost more on short shifts."
        },
        false,
        change,
        end,
        id
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: ix.token,
        fact: "descending copy from the preceding index",
        receiver: dst.left,
        element_bytes: p.types[t.element].size
    };
    return true;
}

fn perf_right_replacement(p: const Program&, row: LintRow, out: u8[>..]&) {
    let loop_node = p.nodes[row.expression];
    let condition = p.nodes[loop_node.left];
    let known = perf_right_limit(p, condition.right);
    let path = perf_label(p, row.evidence.receiver, row.d.source);
    let high = token_text(p, p.nodes[condition.left].token);
    let low = token_text(p, p.nodes[condition.right].token);
    let first = p.tokens[loop_node.token];
    let change = p.tokens[row.reuse];
    let semi = p.tokens[row.reuse + 3];
    out.append(if known { "if" } else { "while" });
    out.append(p.text[first.end..change.start]);
    if !known {
        format(out, "if ", low, " >= 0 { ");
    }
    format(out, path, "[");
    let limit = p.nodes[condition.right];
    if limit.kind == N_INTEGER { format(out, limit.integer + 1); }
    else { format(out, low, " + 1"); }
    format(
        out,
        "..",
        high,
        "].move_from(",
        path,
        "[",
        low,
        "..",
        high,
        " - 1]); ",
        high,
        " = ",
        low,
        ";"
    );
    if !known {
        format(out, " } else { ", p.text[change.start..semi.end], " }");
    }
    out.append(p.text[semi.end..p.tokens[row.reuse + 4].end]);
}
