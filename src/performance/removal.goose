import performance.dictionaries;
import performance.queries;

// contains and remove on an integer key call the same read-only probe.
// A miss returns false before remove writes anything. On a hit, removing
// the duplicate probe leaves the backward-shift deletion exactly as written.
// Preserve the block scope for an else arm, a binding, or a multiline body.
fn perf_key_step(
    p: const Program&,
    update: i64,
    key: i64
) -> bool {
    if key < 0 || update < 0 { return false; }
    let k = p.nodes[key];
    if k.kind != N_NAME || k.symbol < 0 || k.type_id != TYPE_I64 { return false; }
    let s = p.symbols[k.symbol];
    if s.flags != S_MUTABLE ||
        s.node < 0 ||
        p.nodes[s.node].kind != N_VARIABLE ||
        s.type_id != k.type_id { return false; }
    let op = p.nodes[update];
    return op.kind == N_ASSIGN &&
        op.first < 0 &&
        op.next < 0 &&
        (op.integer == T_PLUSEQ || op.integer == T_MINUSEQ) &&
        (op.flags & (F_CHECKED | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) == F_CHECKED &&
        perf_binding(p, op.left, k.symbol) &&
        perf_number(p, op.right, 1);
}

fn perf_remove_once(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    dict: i64,
    step: PerfStep,
    rows: LintRow[>..]&
) -> bool {
    let n = p.nodes[step.id];
    let parent = p.nodes[step.parent];
    let alternate = parent.kind == N_IF && parent.third == step.id;
    let repeated = n.kind == N_WHILE;
    if (!repeated && n.kind != N_IF) ||
        n.third >= 0 ||
        n.right < 0 ||
        p.tokens[n.token].kind != (if repeated { T_WHILE } else { T_IF }) ||
        (!alternate && parent.kind != N_BLOCK) ||
        perf_std(p, dict, n.left) != "contains" { return false; }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        body.right >= 0 ||
        !repeated &&
        p.nodes[body.first].next >= 0 { return false; }
    let stmt = p.nodes[body.first];
    let bound = stmt.kind == N_VARIABLE;
    if bound &&
        (stmt.symbol < 0 ||
            stmt.first >= 0 ||
            stmt.left >= 0 ||
            stmt.type_id != TYPE_BOOL ||
            stmt.right < 0 ||
            p.nodes[stmt.right].next >= 0 ||
            (stmt.flags & (F_VAR | F_CONST | F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE | F_MULTI | F_SYNTHETIC)) != 0) {
        return false;
    }
    let call = if bound { stmt.right } else { body.first };
    if perf_std(p, dict, call) != "remove" { return false; }
    let key = perf_second(p, n.left);
    let other = perf_second(p, call);
    if repeated {
        if bound || !perf_key_step(p, stmt.next, key) { return false; }
    } else if (!perf_scalar(p, key) && !perf_value_binding(p, key)) ||
        (!perf_scalar(p, other) && !perf_value_binding(p, other)) { return false; }
    if p.nodes[key].type_id < TYPE_I8 ||
        p.nodes[key].type_id > TYPE_U64 ||
        !perf_equal_value(p, key, other) ||
        !perf_same_place(
            p,
            perf_borrowed_place(p, n.left),
            perf_borrowed_place(p, call)
        ) { return false; }
    let probe = perf_probe(p, dict, n.left);
    if probe < 0 ||
        perf_probe(p, dict, call) != probe ||
        !perf_readonly(
            p,
            scopes,
            lib,
            p.symbols[probe].node,
            dict
        ) { return false; }
    // Require a direct member call on a named path, with a single
    // literal or name for the key. Drop no comments or source lines.
    let open = body.token;
    let close = p.nodes[call].token + 5;
    if open <= n.token ||
        close <= open ||
        close >= p.tokens.len ||
        p.tokens[open].kind != T_LCURLY ||
        !repeated &&
        p.tokens[close].kind != T_RCURLY ||
        p.tokens[close].source != p.tokens[n.token].source ||
        p.tokens[close].end <= p.tokens[open].start ||
        p.nodes[n.left].token != open - 4 ||
        p.nodes[key].token != open - 2 ||
        p.nodes[other].token != close - 3 ||
        !perf_flat_tokens(p, n.token, open) { return false; }
    for end in [open, close - 1] {
        if end < 5 ||
            p.tokens[end - 5].kind != T_DOT ||
            p.tokens[end - 3].kind != T_LPAREN ||
            p.tokens[end - 1].kind != T_RPAREN ||
            (p.tokens[end - 2].kind != T_IDENT && p.tokens[end - 2].kind != T_INTLIT) {
            return false;
        }
    }
    if p.tokens[close - 1].kind != T_SEMI { return false; }
    if repeated {
        if !perf_flat_tokens(p, open + 1, close - 1) ||
            p.tokens[open + 1].source != p.tokens[open].source ||
            p.tokens[open + 1].start < p.tokens[open].end { return false; }
        // Preserve the key step, all line boundaries, and the terminating
        // miss. No declaration or other observation precedes the removal.
        perf_note(
            p,
            rows,
            n.token,
            "remove-loop",
            "Every successful iteration runs the same integer-key probe twice. Break on a failed remove to keep the terminating probe and advance the key only on hits.",
            false,
            open,
            close - 1,
            close - 1
        );
    } else {
        let let_prefix = bound &&
            open + 3 < close &&
            p.tokens[open + 1].kind == T_LET &&
            p.tokens[open + 2].kind == T_IDENT &&
            p.tokens[open + 3].kind == T_ASSIGN;
        let flat = !alternate &&
            (!bound || let_prefix) &&
            (close + 1 >= p.tokens.len || p.tokens[close + 1].kind != T_SEMI) &&
            perf_flat_tokens(p, open, close);
        // Copy bytes from the original remove call instead of spelling a new
        // lookup. Where needed the original braces retain the lexical scope.
        perf_note(
            p,
            rows,
            n.token,
            "remove-once",
            "Both calls use the same read-only dictionary probe on one integer key. On a hit the pair probes twice. A single remove returns on a miss before writing.",
            false,
            if flat {
                if bound { open + 4 } else { open + 1 }
            } else { open },
            close,
            if flat { close - 1 } else { close }
        );
    }
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[call].token,
        fact: "same integer-key probe",
        receiver: perf_borrowed_place(p, call),
        input: other
    };
    return true;
}
