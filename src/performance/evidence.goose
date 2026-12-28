// Supplement a checked diagnosis with concrete facts. Never use a
// printed label to decide identity or emit an edit.
import performance.flow;

// A dotted spelling can be copied only from a contiguous name chain.
// Whitespace, comments, indirection or expansion can defeat the label,
// without affecting the underlying symbol-based analysis.
fn perf_label(
    p: const Program&,
    id: i64,
    source: i64
) -> const u8[:] {
    var at = perf_unwrap(p, id);
    if at < 0 { return ""; }
    let last = p.nodes[at].token;
    if last < 0 ||
        p.tokens[last].source != source ||
        p.tokens[last].kind != T_IDENT { return ""; }
    var start = last;
    while p.nodes[at].kind == N_MEMBER {
        let x = p.nodes[at];
        at = perf_unwrap(p, x.left);
        if at < 0 ||
            start < 2 ||
            p.nodes[at].token != start - 2 ||
            p.tokens[start - 2].source != source ||
            p.tokens[start - 2].kind != T_IDENT ||
            p.tokens[start - 1].kind != T_DOT ||
            p.tokens[start - 2].end != p.tokens[start - 1].start ||
            p.tokens[start - 1].end != p.tokens[start].start { return ""; }
        start -= 2;
    }
    if p.nodes[at].kind != N_NAME { return ""; }
    return p.text[p.tokens[start].start..p.tokens[last].end];
}

// A known count on the successful path only. Count neither a variable
// array's current length nor a signed range whose difference might wrap.
fn perf_iterations(p: const Program&, seq: i64) -> i64 {
    let n = p.nodes[seq];
    if n.kind == N_INTEGER && n.integer > 0 { return n.integer; }
    if n.kind == N_RANGE && n.left >= 0 && n.right >= 0 {
        let a = p.nodes[n.left];
        let b = p.nodes[n.right];
        if a.kind == N_INTEGER &&
            b.kind == N_INTEGER &&
            a.integer >= 0 &&
            b.integer >= a.integer &&
            b.integer <= 2147483647 {
            return b.integer - a.integer + (if (n.flags & F_INCLUSIVE) != 0 { 1 } else {
                    0
                });
        }
        return -1;
    }
    let ty = if perf_builtin(p, seq, 21) {
        perf_receiver(p, n.first)
    } else { n.type_id };
    if ty >= 0 &&
        p.types[ty].kind == TY_ARRAY &&
        p.types[ty].array_kind == A_FIXED {
        return p.types[ty].count;
    }
    return -1;
}

// perf_loop accepted one builtin mutation, two fills, or a forwarded
// read followed by a push. Describe the actual operation and source.
fn perf_loop_evidence(
    p: const Program&,
    id: i64,
    first: i64,
    rows: LintRow[>..]&
) {
    if rows.len == first { return; }
    let n = p.nodes[id];
    let head = p.nodes[p.nodes[n.right].first];
    let call = if head.kind == N_VARIABLE { p.nodes[head.next] } else { head };
    let ty = perf_receiver(p, call.first);
    if !perf_grow(p, ty) { return; }
    let seq = p.nodes[n.left];
    var e = PerfEvidence {
        token: n.token,
        fact: "loop",
        receiver: call.first,
        element_bytes: p.types[p.types[ty].element].size
    };
    if n.kind == N_FOR {
        e.iterations = perf_iterations(p, n.left);
        if seq.type_id >= 0 &&
            (p.types[seq.type_id].kind == TY_ARRAY ||
                p.types[seq.type_id].kind == TY_SLICE) {
            e.input = n.left;
        }
        var x = if head.kind == N_VARIABLE { head.right } else {
            p.nodes[call.first].next
        };
        if x >= 0 && p.nodes[x].kind == N_CAST {
            x = p.nodes[x].left;
        }
        if x >= 0 && p.nodes[x].kind == N_INDEX {
            e.input = p.nodes[x].left;
        }
    }
    for k in first..rows.len {
        if rows[k].rule == "multiple-fills" {
            // Different element widths are possible. Avoid describing
            // both writes with only one destination's attributes.
            e.receiver = -1;
            e.element_bytes = -1;
        }
        rows[k].evidence = e;
    }
}
