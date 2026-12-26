// A counted for evaluates its limit once. A discarded scalar pop
// only rewinds and decrements the same plain owner at each step.
import performance.shrink;
import performance.evidence;

fn perf_counted_pop(
    p: const Program&,
    step: PerfStep,
    rows: LintRow[>..]&
) -> bool {
    let n = p.nodes[step.id];
    if n.kind != N_FOR ||
        n.first < 0 ||
        n.left < 0 ||
        n.right < 0 ||
        p.nodes[n.first].next >= 0 ||
        (n.flags & (F_REFERENCE | F_DIVERGES | F_SYNTHETIC)) != 0 { return false; }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.right >= 0 ||
        !perf_builtin(p, body.first, 26) { return false; }
    let call = p.nodes[body.first];
    if call.next >= 0 || !perf_plain_buffer(p, call.first) { return false; }
    let seq = p.nodes[n.left];
    let begin = n.token;
    let open = body.token;
    let end = call.token + 4;
    if seq.type_id != TYPE_I64 ||
        (seq.flags & (F_INCLUSIVE | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != 0 ||
        begin < 0 ||
        open < begin + 4 ||
        call.token < open + 3 ||
        end >= p.tokens.len ||
        p.tokens[begin].kind != T_FOR ||
        p.tokens[begin + 1].kind != T_IDENT ||
        p.tokens[begin + 2].kind != T_IN ||
        p.tokens[open].kind != T_LCURLY ||
        p.tokens[call.token - 1].kind != T_DOT ||
        !token_is(p, call.token, "pop") ||
        p.tokens[end - 3].kind != T_LPAREN ||
        p.tokens[end - 2].kind != T_RPAREN ||
        p.tokens[end - 1].kind != T_SEMI ||
        p.tokens[end].kind != T_RCURLY ||
        (end + 1 < p.tokens.len && p.tokens[end + 1].kind == T_SEMI) ||
        !perf_flat_tokens(p, begin, open) ||
        !perf_layout_gap(p, open) ||
        !perf_flat_tokens(p, open + 1, end - 1) ||
        !perf_layout_gap(p, end - 1) { return false; }
    let path = perf_label(p, call.first, p.tokens[begin].source);
    if path.len == 0 ||
        path != p.text[p.tokens[open + 1].start..p.tokens[call.token - 2].end] {
        return false;
    }
    var proof = PerfEvidence {};
    if seq.kind == N_INTEGER {
        if seq.integer < 2 ||
            seq.integer > 2147483647 ||
            seq.token != begin + 3 ||
            open != begin + 4 ||
            p.tokens[seq.token].kind != T_INTLIT { return false; }
        proof = perf_has_tail(
            p,
            step,
            call.first,
            seq.integer
        );
        if proof.token < 0 { return false; }
        proof.iterations = seq.integer;
    } else {
        var limit = n.left;
        if seq.kind == N_RANGE {
            if seq.left < 0 || seq.right < 0 { return false; }
            let a = p.nodes[seq.left];
            if a.kind != N_INTEGER ||
                a.type_id != TYPE_I64 ||
                a.integer < 0 ||
                a.integer > 2147483647 ||
                a.token != begin + 3 ||
                p.tokens[a.token].kind != T_INTLIT { return false; }
            limit = seq.right;
        }
        if !perf_builtin(p, limit, 21) ||
            p.nodes[limit].type_id != TYPE_I64 ||
            !perf_same_place(p, call.first, p.nodes[limit].first) { return false; }
        proof.token = p.nodes[limit].token;
        proof.fact = "one length snapshot of the same buffer";
    }
    proof.receiver = call.first;
    proof.element_bytes = p.types[p.types[perf_receiver(p, call.first)].element].size;
    perf_note(
        p,
        rows,
        begin,
        "counted-pop",
        "Only discarded scalar pops run in this counted loop. The full removal fits. Rewind once and keep the original zero-trip path.",
        false,
        open,
        end,
        step.id
    );
    rows[rows.len - 1].evidence = proof;
    return true;
}

fn perf_counted_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    let n = p.nodes[row.expression];
    let seq = p.nodes[n.left];
    let open = row.reuse;
    let call = p.nodes[p.nodes[n.right].first];
    let name = perf_label(p, call.first, row.d.source);
    let before = p.text[p.tokens[open].end..p.tokens[open + 1].start];
    let after = p.text[p.tokens[call.token + 3].end..p.tokens[call.token + 4].start];
    if seq.kind == N_INTEGER {
        format(out, name, ".pop_n(");
        if contains(before, '\n') {
            out.append(before);
        }
        out.append(token_text(p, seq.token));
        if contains(after, '\n') {
            out.append(after);
        }
        out.append(");");
        return;
    }
    let cut = if seq.kind == N_RANGE {
        p.nodes[seq.left].integer
    } else { 0 };
    format(
        out,
        "if ",
        name,
        ".len > ",
        cut,
        " {",
        before,
        name
    );
    if cut == 0 {
        out.append(".clear();");
    } else {
        format(
            out,
            ".resize(",
            cut,
            ");"
        );
    }
    format(out, after, "}");
}
