// Performance contracts for the pinned Wasm lowering. Work on checked
// symbols, after lifetimes. These findings never enter the editor's rows.
import std;
import lsp.analysis;
import lsp.lookup;

const PERF_STD: const u8[:] = embed_file("../build/lint-std.txt");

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

// Exactly two direct parameters of this function. Byte slices are views,
// never owned array copies. No effectful argument, callback, capture, global,
// overloaded element comparison, narrowing or reference dereference.
fn perf_scan(
    p: const Program&,
    lib: i64,
    id: i64,
    owner: i64
) -> bool {
    let name = perf_std(p, lib, id);
    if name != "find" && name != "rfind" && name != "position" { return false; }
    let n = p.nodes[id];
    if n.type_id != TYPE_I64 { return false; }
    var arg = n.first;
    for i in 2 {
        if arg < 0 { return false; }
        let a = p.nodes[arg];
        if a.kind != N_NAME || a.symbol < 0 || a.type_id < 0 { return false; }
        let s = p.symbols[a.symbol];
        if s.owner != owner || s.flags != S_PARAMETER || s.type_id != a.type_id {
            return false;
        }
        let t = p.types[a.type_id];
        if i == 1 && name == "position" {
            if a.type_id != TYPE_U8 { return false; }
        } else if t.kind != TY_SLICE ||
            t.element != TYPE_U8 ||
            t.flags != TF_CONST { return false; }
        arg = a.next;
    }
    return arg < 0;
}

// Only the exact source form "let a = find(s, t);" can supply or
// receive an edit. In particular, no dropped comments or line changes.
fn perf_plain_let(p: const Program&, n: Node) -> bool {
    if n.kind != N_VARIABLE ||
        n.right < 0 ||
        n.symbol < 0 ||
        n.left >= 0 ||
        n.first >= 0 ||
        n.type_id != TYPE_I64 ||
        p.symbols[n.symbol].flags != 0 ||
        (n.flags & (F_VAR | F_CONST | F_SYNTHETIC)) != 0 { return false; }
    let k = n.token;
    let call = p.nodes[n.right];
    if k <= 0 ||
        k + 8 >= p.tokens.len ||
        call.token != k + 2 ||
        call.first < 0 ||
        token_is(p, k, "_") { return false; }
    let a = p.nodes[call.first];
    if a.next < 0 || a.token != k + 4 || p.nodes[a.next].token != k + 6 {
        return false;
    }
    for kind, j in [
        T_LET,
        T_IDENT,
        T_ASSIGN,
        T_IDENT,
        T_LPAREN,
        T_IDENT,
        T_COMMA,
        T_IDENT,
        T_RPAREN,
        T_SEMI
    ] {
        let t = p.tokens[k - 1 + j];
        if t.kind != kind || t.source != p.tokens[k].source { return false; }
        if j > 0 {
            let prev = p.tokens[k - 2 + j];
            if prev.end > t.start { return false; }
            for c in p.text[prev.end..t.start] {
                if c != ' ' && c != '\t' { return false; }
            }
        }
    }
    return true;
}

fn perf_pair(
    p: const Program&,
    lib: i64,
    owner: i64,
    first: Node,
    rows: LintRow[>..]&
) {
    if first.next < 0 || !perf_scan(
        p,
        lib,
        first.right,
        owner
    ) || !perf_plain_let(p, first) { return; }
    let second = p.nodes[first.next];
    if second.kind != N_VARIABLE || !perf_scan(
        p,
        lib,
        second.right,
        owner
    ) || !perf_plain_let(p, second) { return; }
    let a = p.nodes[first.right];
    let b = p.nodes[second.right];
    if first.token + 10 != second.token ||
        a.symbol != b.symbol ||
        p.nodes[a.first].symbol != p.nodes[b.first].symbol ||
        p.nodes[p.nodes[a.first].next].symbol != p.nodes[p.nodes[b.first].next].symbol {
        return;
    }
    perf_note(
        p,
        rows,
        b.token,
        "duplicate-scan",
        "Adjacent immutable bindings run the same byte search on the same parameters twice. Reuse the preceding i64 result.",
        false,
        first.token,
        b.token + 5
    );
}

fn perf_trim(
    p: const Program&,
    lib: i64,
    id: i64,
    rows: LintRow[>..]&
) {
    let outer = perf_std(p, lib, id);
    if outer != "trim" && outer != "trim_start" && outer != "trim_end" { return; }
    let n = p.nodes[id];
    let inner = perf_std(p, lib, n.first);
    if (inner != outer &&
            inner != "trim") ||
        p.nodes[n.first].type_id != n.type_id { return; }
    let src = p.nodes[p.nodes[n.first].first];
    if src.kind != N_NAME ||
        src.symbol < 0 ||
        p.symbols[src.symbol].flags != S_PARAMETER { return; }
    perf_note(
        p,
        rows,
        n.token,
        "repeat-trim",
        "The inner byte trim already covers this boundary. The outer trim repeats the boundary test. Keep the inner call alone.",
        false
    );
}

fn perf_length(
    p: const Program&,
    lib: i64,
    id: i64,
    rows: LintRow[>..]&
) {
    if !perf_builtin(p, id, 21) { return; }
    let child = p.nodes[id].first;
    if !perf_call(p, child) { return; }
    let n = p.nodes[child];
    let name = perf_std(p, lib, child);
    if name == "split" {
        perf_note(
            p,
            rows,
            n.token,
            "split-count",
            "split builds a growable array of views just to read its length. Consider counting with each_split, including empty fields."
        );
    } else if name == "words" {
        perf_note(
            p,
            rows,
            n.token,
            "word-count",
            "words builds a growable array of views just to read its length. Consider counting with each_word."
        );
    } else if name == "concat" && perf_grow(p, n.type_id) {
        perf_note(
            p,
            rows,
            n.token,
            "concat-length",
            "concat appends both inputs to a temporary array before len. Consider checked length addition if evaluation order, size limits and allocation failures permit."
        );
    } else if perf_builtin(p, child, 15) && perf_grow(p, n.type_id) {
        perf_note(
            p,
            rows,
            n.token,
            "copy-length",
            "copy constructs a separate growable array before len. Consider reading the original length if the copy and its possible failures are unnecessary."
        );
    }
}

// The receiver must be a stable place, not a call or an indexed expression.
fn perf_place(p: const Program&, id: i64) -> bool {
    var at = id;
    while at >= 0 && p.nodes[at].kind == N_MEMBER {
        at = p.nodes[at].left;
    }
    return at >= 0 && p.nodes[at].kind == N_NAME;
}

fn perf_loop(
    p: const Program&,
    lib: i64,
    loop_id: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[loop_id];
    if n.right < 0 || n.left < 0 { return; }
    let seq = p.nodes[n.left];
    if seq.kind == N_INTEGER &&
        seq.integer <= 1 ||
        seq.kind == N_BOOL &&
        seq.integer == 0 { return; }
    if n.kind == N_FOR {
        let name = perf_std(p, lib, n.left);
        if name == "split" {
            perf_note(
                p,
                rows,
                seq.token,
                "split-iteration",
                "split builds the entire array of views before iteration. Consider each_split if the body cannot change input, separator or control flow."
            );
        } else if name == "words" {
            perf_note(
                p,
                rows,
                seq.token,
                "word-iteration",
                "words stores all word views before iteration. Consider each_word if input stays stable and control flow permits streaming."
            );
        }
    }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        p.nodes[body.first].next >= 0 { return; }
    let call = p.nodes[body.first];
    let name = perf_std(p, lib, body.first);
    if name == "remove_at" || name == "insert_at" {
        let index = p.nodes[call.first].next;
        if index < 0 ||
            p.nodes[index].kind != N_INTEGER ||
            p.nodes[index].integer != 0 { return; }
        if name == "remove_at" {
            perf_note(
                p,
                rows,
                call.token,
                "front-removal",
                "Each remove_at at index zero shifts the remaining suffix. For repeated removals consider a head cursor or a queue if the intermediate array is unobserved."
            );
        } else {
            perf_note(
                p,
                rows,
                call.token,
                "front-insertion",
                "Each insert_at at zero shifts the existing elements. Consider batching in reverse order if intermediate states and failure order permit."
            );
        }
        return;
    }
    if n.kind != N_FOR || n.first < 0 || !perf_builtin(p, body.first, 24) { return; }
    let dst = p.nodes[call.first];
    if !perf_grow(p, dst.type_id) || dst.next < 0 || !perf_place(p, call.first) {
        return;
    }
    let x = p.nodes[dst.next];
    if x.kind != N_NAME ||
        x.symbol < 0 ||
        x.type_id != p.types[dst.type_id].element ||
        x.next >= 0 ||
        seq.type_id < 0 { return; }
    let ty = p.types[seq.type_id];
    if (ty.kind == TY_ARRAY ||
            ty.kind == TY_SLICE) &&
        ty.element == x.type_id &&
        p.nodes[n.first].symbol == x.symbol &&
        perf_place(p, n.left) &&
        (ty.kind == TY_SLICE ||
                ty.array_kind != A_FIXED ||
                ty.count > 1) {
        perf_note(
            p,
            rows,
            call.token,
            "push-loop",
            "The sole loop operation pushes each unchanged scalar with a length update per element. Consider append after checking overlap, capacity visibility and failure order."
        );
    } else if seq.kind == N_NAME &&
        ty.kind == TY_INT &&
        p.symbols[x.symbol].flags == S_PARAMETER {
        perf_note(
            p,
            rows,
            call.token,
            "fill-loop",
            "The loop pushes one unchanged scalar parameter per iteration. Consider a single resize with fill after checking count sign, new length overflow and growth semantics."
        );
    }
}

fn perf_accumulate(
    p: const Program&,
    lib: i64,
    owner: i64,
    decl: Node,
    rows: LintRow[>..]&
) {
    if decl.next < 0 ||
        decl.symbol < 0 ||
        decl.type_id != TYPE_I64 ||
        decl.right < 0 ||
        p.nodes[decl.right].kind != N_INTEGER { return; }
    let n = p.nodes[decl.next];
    if n.kind != N_FOR || n.left < 0 || n.right < 0 { return; }
    let seq = p.nodes[n.left];
    if seq.kind != N_NAME ||
        seq.type_id != TYPE_I64 ||
        seq.symbol < 0 ||
        p.symbols[seq.symbol].flags != S_PARAMETER { return; }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK || body.first < 0 { return; }
    let add = p.nodes[body.first];
    if add.next >= 0 ||
        add.kind != N_ASSIGN ||
        add.integer != T_PLUSEQ ||
        add.left < 0 ||
        p.nodes[add.left].kind != N_NAME ||
        p.nodes[add.left].symbol != decl.symbol ||
        !perf_scan(
            p,
            lib,
            add.right,
            owner
        ) { return; }
    perf_note(
        p,
        rows,
        p.nodes[add.right].token,
        "loop-scan",
        "Each iteration searches the same byte parameters. The only write adds to a fresh i64 local. Consider caching on the first iteration, preserving zero trips and the additions."
    );
}

fn perf_expression(
    p: const Program&,
    lib: i64,
    owner: i64,
    id: i64,
    single_thread: bool,
    advice: bool,
    rows: LintRow[>..]&
) {
    if id < 0 { return; }
    let n = p.nodes[id];
    if (n.flags & (F_CHECKED | F_REACHABLE | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) {
        return;
    }
    if n.kind == N_CALL {
        if single_thread {
            perf_trim(
                p,
                lib,
                id,
                rows
            );
        }
        if !advice { return; }
        perf_length(
            p,
            lib,
            id,
            rows
        );
        if perf_builtin(p, id, 25) {
            let src = p.nodes[n.first].next;
            if perf_std(p, lib, src) == "concat" && perf_grow(p, p.nodes[src].type_id) {
                perf_note(
                    p,
                    rows,
                    p.nodes[src].token,
                    "append-concat",
                    "concat builds a temporary array that append copies again. Consider two appends only if the destination cannot alias either input and evaluation and failure order permit."
                );
            }
        }
    } else if advice &&
        n.right >= 0 &&
        p.nodes[n.right].kind == N_INTEGER &&
        p.nodes[n.right].integer == 0 {
        if n.kind == N_BINARY &&
            (n.integer == T_EQ ||
                    n.integer == T_NEQ) &&
            perf_std(p, lib, n.left) == "find" && perf_scan(
                p,
                lib,
                n.left,
                owner
            ) {
            perf_note(
                p,
                rows,
                p.nodes[n.left].token,
                "prefix-search",
                "find can search beyond offset zero but the comparison only tests zero. Consider starts_with (negated for !=) after checking overloads and input limits."
            );
        } else if n.kind == N_INDEX && perf_std(p, lib, n.left) == "split" {
            perf_note(
                p,
                rows,
                p.nodes[n.left].token,
                "split-first",
                "split materializes every field before selecting index zero. Consider the first result of split_once if view lifetimes and allocation failure behavior permit."
            );
        }
    }
}

fn performance_checks(
    p: const Program&,
    scopes: const Scopes&,
    advice: bool,
    rows: LintRow[>..]&
) {
    var lib = -1;
    for s, i in p.sources {
        if s.library && s.text_len > 0 && source_text(p, i) == PERF_STD {
            lib = i;
            break;
        }
    }
    // Skip repeated instantiations: an edit affects every use of its tokens.
    var seen: u8[>..] = [];
    seen.resize(p.tokens.len, 0);
    var single_thread = !p.has_unsafe_ref_cast;
    for n in p.nodes {
        if n.kind == N_FUNCTION &&
            (n.flags & (F_THREAD | F_REACHABLE)) == (F_THREAD | F_REACHABLE) {
            single_thread = false;
        }
        if n.token >= 0 &&
            (n.flags & F_CHECKED) != 0 &&
            (n.kind == N_VARIABLE ||
                    n.kind == N_CALL ||
                    n.kind == N_FOR ||
                    n.kind == N_WHILE ||
                    n.kind == N_BINARY) {
            if seen[n.token] < 2 {
                seen[n.token]++;
            }
        }
    }
    // F_REACHABLE on an expression alone is insufficient: even "if false"
    // can contain checked calls. Stay at the top level of live bodies and
    // follow only the explicit, unconditional expression positions below.
    for sym, sid in p.symbols {
        let owner = sym.node;
        if (sym.flags & S_FUNCTION) == 0 || owner < 0 { continue; }
        let f = p.nodes[owner];
        if f.symbol != sid ||
            f.kind != N_FUNCTION ||
            f.right < 0 ||
            library_node(p, owner) ||
            (f.flags & (F_CHECKED | F_REACHABLE | F_CORO | F_GENERIC | F_TRUSTED | F_CHECKFREE)) != (F_CHECKED | F_REACHABLE) {
            continue;
        }
        let origin = node_origin(p, owner);
        if origin >= 0 && p.nodes[origin].third >= 0 { continue; }
        var stmt = p.nodes[f.right].first;
        while stmt >= 0 {
            let n = p.nodes[stmt];
            let id = stmt;
            stmt = n.next;
            if n.kind == N_RETURN {
                stmt = -1;
            }
            if n.token < 0 ||
                n.scope < 0 ||
                n.scope >= scopes.functions.len ||
                scopes.functions[n.scope] != owner ||
                (n.flags & (F_CHECKED | F_SYNTHETIC)) != F_CHECKED { continue; }
            if n.kind == N_VARIABLE && seen[n.token] == 1 {
                if single_thread {
                    if n.next >= 0 &&
                        p.nodes[n.next].token >= 0 &&
                        seen[p.nodes[n.next].token] == 1 {
                        perf_pair(
                            p,
                            lib,
                            owner,
                            n,
                            rows
                        );
                    }
                    if advice {
                        perf_accumulate(
                            p,
                            lib,
                            owner,
                            n,
                            rows
                        );
                    }
                }
                perf_expression(
                    p,
                    lib,
                    owner,
                    n.right,
                    single_thread,
                    advice,
                    rows
                );
            } else if n.kind == N_CALL || n.kind == N_RETURN {
                if n.kind == N_CALL {
                    perf_expression(
                        p,
                        lib,
                        owner,
                        id,
                        single_thread,
                        advice,
                        rows
                    );
                }
                if n.kind == N_RETURN || perf_builtin(p, id, 0) {
                    var arg = n.first;
                    while arg >= 0 {
                        perf_expression(
                            p,
                            lib,
                            owner,
                            arg,
                            single_thread,
                            advice,
                            rows
                        );
                        arg = p.nodes[arg].next;
                    }
                }
            } else if advice &&
                (n.kind == N_FOR ||
                        n.kind == N_WHILE) &&
                seen[n.token] == 1 &&
                (n.flags & F_REACHABLE) != 0 {
                perf_loop(
                    p,
                    lib,
                    id,
                    rows
                );
            }
        }
    }
}
