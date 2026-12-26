// Performance contracts for the pinned Wasm lowering. Work on checked
// symbols, after lifetimes. These findings never enter the editor's rows.
import std;
import lsp.analysis;
import lsp.lookup;

const PERF_STD: const u8[:] = embed_file("../../build/lint-std.txt");

struct LintRow {
    d: Diagnostic,
    rule: const u8[:] = "",
    detail: const u8[:] = "",
    advice: bool = false,
    reuse: i64 = -1,
}

fn perf_note(
    p: const Program&,
    rows: LintRow[>..]&,
    at: i64,
    rule: const u8[:],
    detail: const u8[:],
    advice: bool = true,
    reuse: i64 = -1,
    last: i64 = -1
) {
    let t = p.tokens[at];
    let d = Diagnostic {
        source: t.source,
        start: t.start,
        end: if last >= 0 { p.tokens[last].end } else { t.end },
        severity: 0
    };
    rows.push(LintRow {
        d: d,
        rule: rule,
        detail: detail,
        advice: advice,
        reuse: reuse
    });
}

// Calls name their specialization. Reject indirect calls, dispatch, default
// arguments with synthetic sites, and same-spelled user functions.
fn perf_call(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    return n.kind == N_CALL &&
        n.symbol >= 0 &&
        n.token >= 0 &&
        n.first >= 0 &&
        n.third < 0 &&
        (n.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) == (F_CHECKED | F_REACHABLE);
}

fn perf_builtin(
    p: const Program&,
    id: i64,
    index: i64
) -> bool {
    if !perf_call(p, id) { return false; }
    let s = p.symbols[p.nodes[id].symbol];
    return (s.flags & S_BUILTIN) != 0 && s.index == index;
}

fn perf_std(
    p: const Program&,
    lib: i64,
    id: i64
) -> const u8[:] {
    if lib < 0 || !perf_call(p, id) { return ""; }
    let s = p.symbols[p.nodes[id].symbol];
    if s.node < 0 ||
        (s.flags & (S_BUILTIN | S_FUNCTION | S_EXTERN)) != S_FUNCTION { return ""; }
    let fn_node = p.nodes[s.node];
    if fn_node.kind != N_FUNCTION ||
        fn_node.token < 0 ||
        p.tokens[fn_node.token].source != lib { return ""; }
    return token_text(p, fn_node.token);
}

fn perf_grow(p: const Program&, ty: i64) -> bool {
    if ty < 0 { return false; }
    let t = p.types[ty];
    return t.kind == TY_ARRAY &&
        t.array_kind == A_GROW &&
        t.storage == 0 &&
        !t.holds_linear &&
        t.element >= TYPE_I8 &&
        t.element <= TYPE_F64;
}

// Preserve complete field identity, including the receiver, for adjacent
// operations. Reject dereferences, indexing and effectful receivers.
fn perf_same_place(
    p: const Program&,
    a: i64,
    b: i64
) -> bool {
    var i = a;
    var j = b;
    while i >= 0 && j >= 0 {
        let x = p.nodes[i];
        let y = p.nodes[j];
        if x.kind != y.kind ||
            x.type_id < 0 ||
            x.type_id != y.type_id ||
            x.symbol < 0 ||
            x.symbol != y.symbol { return false; }
        if x.kind != N_MEMBER {
            return x.kind == N_NAME;
        }
        i = x.left;
        j = y.left;
    }
    return false;
}
