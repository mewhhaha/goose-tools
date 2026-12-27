import performance.queries;
import performance.flow;

// A fact belongs to one contiguous stretch of the same block. The test
// codes distinguish an index, a membership predicate and an offset-zero
// predicate. Negative predicates invert their corresponding result.
let PERF_HIT: i64 = 1;
let PERF_HEAD: i64 = 2;

fn perf_index_test(p: const Program&, n: Node) -> i64 {
    if n.kind != N_BINARY ||
        n.type_id != TYPE_BOOL ||
        n.left < 0 ||
        p.nodes[n.left].type_id != TYPE_I64 ||
        n.right < 0 ||
        p.nodes[n.right].type_id != TYPE_I64 ||
        (n.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != (F_CHECKED | F_REACHABLE) {
        return 0;
    }
    let rhs = p.nodes[n.right];
    if rhs.kind == N_INTEGER && rhs.integer == 0 {
        if n.integer == T_GTEQ { return PERF_HIT; }
        if n.integer == T_LT { return -PERF_HIT; }
        if n.integer == T_EQ { return PERF_HEAD; }
        if n.integer == T_NEQ { return -PERF_HEAD; }
    }
    if rhs.kind == N_UNARY &&
        rhs.integer == T_MINUS &&
        rhs.left >= 0 &&
        p.nodes[rhs.left].kind == N_INTEGER &&
        p.nodes[rhs.left].integer == 1 {
        if n.integer == T_NEQ || n.integer == T_GT { return PERF_HIT; }
        if n.integer == T_EQ || n.integer == T_LTEQ { return -PERF_HIT; }
    }
    return 0;
}

// No name lookup in the replacement. Both parameters have already
// passed perf_query and the expression is the complete boolean at its
// use site, so the new short-circuit operator cannot capture a sibling.
fn perf_head_note(
    p: const Program&,
    name: const u8[:],
    test: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[test];
    let b = p.nodes[n.left];
    let first = p.nodes[b.first].token;
    let end = p.nodes[n.right].token;
    if name == "position" {
        perf_note(
            p,
            rows,
            b.token,
            "first-byte-test",
            "position can visit every byte even though only offset zero is tested. Check the length and compare just the first byte on a nonempty slice.",
            false,
            first,
            end,
            test
        );
    } else if name == "find" {
        perf_note(
            p,
            rows,
            b.token,
            "prefix-test",
            "find must try at least five positions on the checked calls. Only offset zero matters. Keep the empty check and first-byte rejection before comparing one prefix.",
            false,
            first,
            end,
            test
        );
    } else { return; }
    rows[rows.len - 1].evidence = PerfEvidence {
        token: end,
        fact: "search result compared with offset zero",
        input: b.first,
        query: n.left
    };
}

fn perf_head_context(
    p: const Program&,
    step: PerfStep,
    seen: const u8[:]
) -> bool {
    let n = p.nodes[step.id];
    let q = perf_index_test(p, n);
    if q != PERF_HEAD && q != -PERF_HEAD { return false; }
    let parent = p.nodes[step.parent];
    let returned = parent.kind == N_RETURN &&
        parent.first == step.id &&
        n.next < 0 &&
        (parent.flags & F_IMPLICIT_RETURN) == 0;
    let conditional = (parent.kind == N_IF || parent.kind == N_WHILE) &&
        parent.left == step.id;
    if !returned && !conditional { return false; }
    let b = p.nodes[n.left];
    let k = b.token;
    if k <= 0 ||
        k + 8 >= p.tokens.len ||
        seen[k] != 1 ||
        parent.token != k - 1 ||
        n.token != k + 6 ||
        p.nodes[n.right].token != k + 7 ||
        p.tokens[k + 7].kind != T_INTLIT ||
        p.tokens[k + 6].kind != n.integer ||
        p.tokens[k + 8].kind != (if returned { T_SEMI } else { T_LCURLY }) ||
        !perf_flat_tokens(p, k, k + 7) { return false; }
    let kinds = [
        T_IDENT,
        T_LPAREN,
        T_IDENT,
        T_COMMA,
        T_IDENT,
        T_RPAREN
    ];
    for kind, i in kinds {
        if p.tokens[k + i].kind != kind { return false; }
    }
    let a = p.nodes[b.first];
    return a.token == k + 2 && a.next >= 0 && p.nodes[a.next].token == k + 4;
}

fn perf_prefix(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    owner: i64,
    step: PerfStep,
    seen: const u8[:],
    single_thread: bool,
    advice: bool,
    rows: LintRow[>..]&
) {
    let n = p.nodes[step.id];
    if n.kind != N_BINARY ||
        (n.integer != T_EQ && n.integer != T_NEQ) ||
        !perf_number(p, n.right, 0) ||
        n.left < 0 ||
        p.nodes[n.left].kind != N_CALL { return; }
    let name = perf_query(
        p,
        scopes,
        lib,
        n.left,
        owner
    );
    if name != "find" && name != "position" { return; }
    if single_thread && perf_head_context(p, step, seen) {
        perf_head_note(
            p,
            name,
            step.id,
            rows
        );
        return;
    }
    if !advice { return; }
    if name == "find" {
        perf_note(
            p,
            rows,
            p.nodes[n.left].token,
            "prefix-search",
            "find must try at least five positions on the checked calls. Only offset zero matters. Measure a length and first-byte guard before comparing one prefix. Preserve the empty-needle case."
        );
    } else {
        perf_note(
            p,
            rows,
            p.nodes[n.left].token,
            "first-byte-search",
            "position can scan the whole byte input but the comparison only tests offset zero. Consider a nonempty check and first-byte comparison, negating the whole test for !=."
        );
    }
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[n.right].token,
        fact: "search result compared with offset zero",
        input: p.nodes[n.left].first,
        query: n.left
    };
}
