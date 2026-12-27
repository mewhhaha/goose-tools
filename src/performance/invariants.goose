// The value query or condition is the only nontrivial computation before
// the one scalar update. A literal positive count makes the first execution
// unconditional. Moving that execution must not change its inputs or bind a
// new name anywhere outside the replacement block.
import performance.flow;

fn perf_fixed_trip(p: const Program&, loop_id: i64) -> bool {
    if loop_id < 0 { return false; }
    let n = p.nodes[perf_statement(p, loop_id)];
    if n.kind != N_FOR || n.left < 0 { return false; }
    let count = p.nodes[n.left];
    return count.kind == N_INTEGER &&
        count.type_id == TYPE_I64 &&
        count.integer >= 8 &&
        count.integer <= 2147483647;
}

// Require a plain call, so the very same parameter tokens are evaluated
// outside the loop. Never extract a name from a qualified or method call.
fn perf_invariant_close(
    p: const Program&,
    call: i64,
    name: const u8[:]
) -> i64 {
    let n = p.nodes[call];
    let start = n.token;
    let a = p.nodes[n.first];
    let close = start + (if a.next < 0 { 3 } else { 5 });
    if start < 1 ||
        !perf_flat_tokens(p, start, close) ||
        p.tokens[start].kind != T_IDENT ||
        !token_is(p, start, name) ||
        p.tokens[start + 1].kind != T_LPAREN ||
        a.token != start + 2 ||
        p.tokens[start + 2].kind != T_IDENT ||
        p.tokens[close].kind != T_RPAREN { return -1; }
    if a.next >= 0 &&
        (p.tokens[start + 3].kind != T_COMMA ||
            p.nodes[a.next].token != start + 4 ||
            p.tokens[start + 4].kind != T_IDENT) { return -1; }
    return close;
}

fn perf_invariant(
    p: const Program&,
    loop_id: i64,
    call: i64,
    name: const u8[:],
    predicate: bool,
    update_value: i64,
    rows: LintRow[>..]&
) -> bool {
    if name.len == 0 || name == "min" || name == "max" { return false; }
    let n = p.nodes[loop_id];
    let body = p.nodes[n.right];
    let start = n.token;
    let open = body.token;
    let k = p.nodes[call].token;
    let close = perf_invariant_close(p, call, name);
    if close < 0 ||
        start < 0 ||
        open != start + 4 ||
        k <= open ||
        k > open + 12 ||
        !perf_flat_tokens(p, start, open) ||
        p.tokens[start].kind != T_FOR ||
        p.tokens[start + 1].kind != T_IDENT ||
        p.tokens[start + 2].kind != T_IN ||
        p.tokens[start + 3].kind != T_INTLIT ||
        p.nodes[n.left].token != start + 3 ||
        p.tokens[open].kind != T_LCURLY ||
        p.nodes[n.first].next >= 0 ||
        token_is(p, start + 1, name) { return false; }
    if predicate {
        let branch = p.nodes[body.first];
        let head = branch.token;
        let end = p.nodes[branch.right].token;
        if head != open + 1 ||
            p.tokens[head].kind != T_IF ||
            end <= close ||
            end > close + 3 ||
            !perf_flat_tokens(p, head, end) ||
            p.tokens[end].kind != T_LCURLY ||
            !perf_layout_gap(p, open) { return false; }
        let test = p.nodes[branch.left];
        if test.kind == N_BINARY {
            if test.left != call ||
                k != head + 1 ||
                test.token != close + 1 ||
                test.right < 0 ||
                p.nodes[test.right].kind != N_INTEGER ||
                p.nodes[test.right].token != close + 2 ||
                p.tokens[close + 2].kind != T_INTLIT ||
                end != close + 3 { return false; }
        } else if end != close + 1 ||
            (test.kind == N_UNARY &&
                (k != head + 2 || p.tokens[head + 1].kind != T_NOT)) ||
            (test.kind == N_CALL && k != head + 1) { return false; }
        perf_note(
            p,
            rows,
            start,
            "invariant-guard",
            "Every iteration repeats the same read-only byte predicate before the sole scalar update. Test it once before this nonempty loop and keep every update in order.",
            false,
            open,
            end,
            end
        );
    } else {
        // Only a bare query or a direct operand next to the counter.
        // Look no further than this small block, never past nested braces.
        let preceding = p.tokens[k - 1].kind;
        if preceding != T_ASSIGN &&
            preceding != T_PLUSEQ &&
            preceding != T_MINUSEQ &&
            preceding != T_XOREQ &&
            preceding != T_PLUS &&
            preceding != T_MINUS &&
            preceding != T_XOR { return false; }
        var end = open + 1;
        while end < open + 24 &&
            end < p.tokens.len &&
            p.tokens[end].kind != T_RCURLY {
            if p.tokens[end].kind == T_LCURLY { return false; }
            end++;
        }
        if end >= open + 24 ||
            end >= p.tokens.len ||
            end <= close ||
            p.tokens[end - 1].kind != T_SEMI ||
            (end + 1 < p.tokens.len && p.tokens[end + 1].kind == T_SEMI) {
            return false;
        }
        for i in start..end {
            if !perf_layout_gap(p, i) ||
                (p.tokens[i].kind == T_IDENT && token_is(p, i, "cached_query")) {
                return false;
            }
        }
        perf_note(
            p,
            rows,
            start,
            "invariant-value",
            "Every iteration reads the same byte query. Only a fresh scalar changes. Cache the value once for this nonempty loop without combining or reordering the arithmetic.",
            false,
            open,
            end,
            close
        );
    }
    rows[rows.len - 1].evidence = PerfEvidence {
        fact: "invariant byte query",
        token: k,
        input: p.nodes[call].first,
        iterations: p.nodes[n.left].integer,
        update_value: update_value
    };
    return true;
}

fn perf_invariant_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    let open = row.reuse;
    let a = p.tokens[open - 4].start;
    let b = p.tokens[open].end;
    let end = p.tokens[row.expression].end;
    if row.rule == "invariant-guard" {
        let test = p.tokens[open + 1].start;
        format(
            out,
            p.text[test..end],
            p.text[b..test],
            p.text[a..b]
        );
        return;
    }
    let q = p.tokens[row.evidence.token].start;
    let stop = p.sources[row.d.source].text_start + row.d.end;
    format(
        out,
        "{ let cached_query = ",
        p.text[q..end],
        "; ",
        p.text[a..q],
        "cached_query",
        p.text[end..stop],
        " }"
    );
}
