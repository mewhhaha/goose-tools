// Performance contracts for the pinned Wasm lowering. Work on checked
// symbols, after lifetimes. These findings never enter the editor's rows.
import std;
import lsp.analysis;
import lsp.lookup;

const PERF_STD: const u8[:] = embed_file("../../build/lint-std.txt");

// Ordered from the outermost call to the operation being checked.
struct PerfPath {
    calls: i64[12] = [0; 12],
    count: i64 = 0,
}

// Performance rows require a same-source location. Only measurements
// proven by the checked tree are filled in. A loop's iterations are a
// static trip count on completion, never a claim about a sampled run.
struct PerfEvidence {
    token: i64 = -1,
    fact: const u8[:] = "",
    receiver: i64 = -1,
    input: i64 = -1,
    iterations: i64 = -1,
    element_bytes: i64 = -1,
    operations: i64 = -1,
    setup_max: i64 = -1,
    // Source payload if the run completes. Never a count of physical
    // writes, newly allocated bytes or bytes saved by a replacement.
    appended_bytes: i64 = -1,
    chunk_min: i64 = -1,
    chunk_max: i64 = -1,
    room: i64 = -1,
    extend: bool = false,
    paths: i64 = -1,
    minimum: i64 = -1,
    maximum: i64 = -1,
    threshold: i64 = -1,
    ceiling: i64 = -1,
    // +1 for find, -1 for rfind when a different test follows.
    search_direction: i64 = 0,
    metric: const u8[:] = "",
    skipped: const u8[:] = "",
    // Optional source token that blocked the edit, possibly in an importing caller.
    blocker: i64 = -1,
    ownership: const u8[:] = "",
    // Exact calls already accepted by perf_query. Never infer purity
    // of a different call from its spelling or its effect summary.
    query: i64 = -1,
    also: i64 = -1,
    // RHS of the sole scalar update. A live guard alone does not
    // establish that the loop's result is observed by the program.
    update_value: i64 = -1,
    disjoint: i64 = 0,
    store_calls: i64 = 0,
    // Half-open byte offsets relative to the same checked owner.
    read_start: i64 = -1,
    read_end: i64 = -1,
    store_start: i64 = -1,
    store_end: i64 = -1,
    // Checked displacement nodes, available only for one sparse store.
    store_term: i64 = -1,
    store_other: i64 = -1,
    back_edge: bool = false,
    // Set only for the checked, single-argument min and max helpers.
    extremum: bool = false,
    needle_min: i64 = -1,
    needle_max: i64 = -1,
}

struct LintRow {
    d: Diagnostic,
    rule: const u8[:] = "",
    detail: const u8[:] = "",
    advice: bool = false,
    reuse: i64 = -1,
    expression: i64 = -1,
    site: i64 = -1,
    negate: bool = false,
    evidence: PerfEvidence = PerfEvidence {},
}

fn perf_note(
    p: const Program&,
    rows: LintRow[>..]&,
    at: i64,
    rule: const u8[:],
    detail: const u8[:],
    advice: bool = true,
    reuse: i64 = -1,
    last: i64 = -1,
    expression: i64 = -1,
    negate: bool = false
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
        reuse: reuse,
        expression: expression,
        negate: negate
    });
}

// Calls name their specialization. Reject indirect calls, dispatch, default
// arguments with synthetic sites, and same-spelled user functions.
fn perf_direct_call(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    return n.kind == N_CALL &&
        n.symbol >= 0 &&
        n.token >= 0 &&
        n.third < 0 &&
        (n.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) == (F_CHECKED | F_REACHABLE);
}

// Rule matchers and formal-to-actual mapping require an argument.
// The caller index also has to record helpers taking no arguments.
fn perf_call(p: const Program&, id: i64) -> bool {
    return perf_direct_call(p, id) && p.nodes[id].first >= 0;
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
        t.element >= TYPE_BOOL &&
        t.element <= TYPE_F64;
}

fn perf_empty_declaration(p: const Program&, at: i64) -> bool {
    let n = p.nodes[at];
    if n.kind != N_VARIABLE ||
        n.right < 0 ||
        n.first >= 0 ||
        !perf_grow(p, n.type_id) ||
        (n.flags & (F_VAR | F_REFERENCE | F_LINEAR_MOVE | F_MULTI | F_SYNTHETIC | F_REUSABLE)) != F_VAR {
        return false;
    }
    let init = p.nodes[n.right];
    return init.kind == N_ARRAY &&
        init.first < 0 &&
        init.right < 0 &&
        init.third < 0 &&
        init.next < 0;
}

// The checker expresses implicit dereferences on field receivers with a
// synthetic unary *. Accept only a nonoptional, non-linear reference to
// exactly the checked type. Keep the receiver's full symbol and field path.
fn perf_unwrap(p: const Program&, id: i64) -> i64 {
    if id < 0 { return -1; }
    let n = p.nodes[id];
    if n.kind != N_UNARY ||
        n.integer != T_MUL ||
        (n.flags & F_SYNTHETIC) == 0 ||
        n.left < 0 { return id; }
    let ty = p.nodes[n.left].type_id;
    if ty < 0 { return -1; }
    let t = p.types[ty];
    if t.kind != TY_REF ||
        (t.flags & (TF_OPTIONAL | TF_LINEAR)) != 0 ||
        t.element != n.type_id { return -1; }
    return n.left;
}

// Collection builtins may take a named reference directly.
fn perf_receiver(p: const Program&, id: i64) -> i64 {
    if id < 0 { return -1; }
    let ty = p.nodes[id].type_id;
    if ty < 0 { return -1; }
    let t = p.types[ty];
    if t.kind != TY_REF { return ty; }
    if (t.flags & (TF_OPTIONAL | TF_LINEAR)) != 0 { return -1; }
    return t.element;
}

fn perf_same_place(
    p: const Program&,
    a: i64,
    b: i64
) -> bool {
    var i = perf_unwrap(p, a);
    var j = perf_unwrap(p, b);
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
        i = perf_unwrap(p, x.left);
        j = perf_unwrap(p, y.left);
    }
    return false;
}

// The receiver must be a stable place, not a call or an indexed expression.
fn perf_place(p: const Program&, id: i64) -> bool {
    var at = perf_unwrap(p, id);
    while at >= 0 && p.nodes[at].kind == N_MEMBER {
        at = perf_unwrap(p, p.nodes[at].left);
    }
    return at >= 0 && p.nodes[at].kind == N_NAME;
}

// An ordinary scalar value known independently of a push loop. A loop
// binding has flags 0 too, so require a variable declaration or parameter.
fn perf_scalar(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    if n.type_id < TYPE_BOOL ||
        n.type_id > TYPE_F64 ||
        (n.flags & (F_LINEAR_MOVE | F_SYNTHETIC)) != 0 { return false; }
    if n.kind == N_INTEGER || n.kind == N_FLOAT || n.kind == N_BOOL { return true; }
    if n.kind == N_UNARY && n.integer == T_MINUS && n.left >= 0 {
        return p.nodes[n.left].kind == N_INTEGER ||
            p.nodes[n.left].kind == N_FLOAT;
    }
    if n.kind != N_NAME || n.symbol < 0 { return false; }
    let s = p.symbols[n.symbol];
    if s.type_id != n.type_id || s.node < 0 { return false; }
    return s.flags == S_PARAMETER ||
        s.flags == 0 &&
        p.nodes[s.node].kind == N_VARIABLE &&
        (p.nodes[s.node].flags & (F_VAR | F_REFERENCE | F_REUSABLE)) == 0;
}

fn perf_equal_value(
    p: const Program&,
    i: i64,
    j: i64
) -> bool {
    if i < 0 || j < 0 { return false; }
    let a = p.nodes[i];
    let b = p.nodes[j];
    if a.type_id < 0 || a.type_id != b.type_id || a.kind != b.kind { return false; }
    if a.kind == N_INTEGER || a.kind == N_BOOL {
        return a.integer == b.integer;
    }
    return perf_same_place(p, i, j);
}

fn perf_raw_sequence(
    p: const Program&,
    id: i64,
    elem: i64
) -> bool {
    if id < 0 || p.nodes[id].type_id < 0 { return false; }
    let t = p.types[p.nodes[id].type_id];
    return (t.kind == TY_ARRAY ||
        t.kind == TY_SLICE) &&
        t.element == elem &&
        !t.holds_linear &&
        t.storage == 0;
}

fn perf_second(p: const Program&, id: i64) -> i64 {
    if id < 0 || p.nodes[id].first < 0 { return -1; }
    return p.nodes[p.nodes[id].first].next;
}

// An ordinary mutable parameter can add one checked implicit borrow.
fn perf_borrowed_place(p: const Program&, call: i64) -> i64 {
    let a = p.nodes[call].first;
    if a < 0 { return -1; }
    let n = p.nodes[a];
    if n.kind == N_UNARY &&
        n.integer == T_BITAND &&
        (n.flags & F_SYNTHETIC) != 0 { return n.left; }
    return a;
}

// The specialized direct-Wasm append path reserves once for a fixed
// literal of two to eight raw bytes (cg_raw_append_type, cg_append_small).
fn perf_byte_builder(p: const Program&, ty: i64) -> bool {
    return perf_grow(p, ty) &&
        p.types[ty].element == TYPE_U8 &&
        p.types[ty].length_storage < 0 &&
        p.types[ty].size == 6 * p.pointer_bytes;
}

fn perf_number(
    p: const Program&,
    id: i64,
    v: i64
) -> bool {
    return id >= 0 &&
        p.nodes[id].kind == N_INTEGER &&
        p.nodes[id].integer == v;
}

fn perf_binding(
    p: const Program&,
    id: i64,
    sym: i64
) -> bool {
    return id >= 0 &&
        sym >= 0 &&
        p.nodes[id].kind == N_NAME &&
        p.nodes[id].symbol == sym;
}

// An edit that discards tokens must never discard a comment, cross a
// source line or span tokens assembled by expansion. Never match text
// first. This is the final check on a range established from typed nodes.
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

fn perf_flat_tokens(
    p: const Program&,
    first: i64,
    last: i64
) -> bool {
    if first < 0 || last < first || last >= p.tokens.len { return false; }
    let source = p.tokens[first].source;
    let s = p.sources[source];
    if p.tokens[first].start < s.text_start ||
        p.tokens[last].end > s.text_start + s.text_len { return false; }
    for i in first..last {
        let a = p.tokens[i];
        let b = p.tokens[i + 1];
        if b.source != source || a.end > b.start { return false; }
        for ch in p.text[a.end..b.start] {
            if ch != ' ' && ch != '\t' { return false; }
        }
    }
    return true;
}

// A by-value loop binding is stable between two adjacent observations
// in the same iteration. This does not imply stability across iterations.
fn perf_value_binding(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let x = p.nodes[id];
    if x.kind != N_NAME ||
        x.symbol < 0 ||
        (x.flags & (F_SYNTHETIC | F_DISPATCH | F_LINEAR_MOVE)) != 0 { return false; }
    let s = p.symbols[x.symbol];
    return s.flags == 0 &&
        s.node >= 0 &&
        s.type_id == x.type_id &&
        p.nodes[s.node].kind == N_BINDING &&
        (p.nodes[s.node].flags & (F_VAR | F_REFERENCE)) == 0;
}
