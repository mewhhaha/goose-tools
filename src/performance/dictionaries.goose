// dictionary.goose is a separate optional contract. A local module or a
// --stdlib override with different probing or growth must not inherit it.
import performance.flow;

const PERF_DICTIONARY: const u8[:] = embed_file("../../build/lint-dictionary.txt");

fn perf_dict_place(p: const Program&, call: i64) -> i64 {
    let a = p.nodes[call].first;
    if a < 0 { return -1; }
    let n = p.nodes[a];
    if n.kind == N_UNARY &&
        n.integer == T_BITAND &&
        (n.flags & F_SYNTHETIC) != 0 { return n.left; }
    return a;
}

// The implementation of contains and get/remove must actually call the
// same specialization of dict_probe. Verify the call in the pinned body.
fn perf_probe(
    p: const Program&,
    dict: i64,
    id: i64
) -> i64 {
    let fn_node = p.symbols[p.nodes[id].symbol].node;
    if fn_node < 0 || p.nodes[fn_node].right < 0 { return -1; }
    let first = p.nodes[p.nodes[fn_node].right].first;
    if first < 0 { return -1; }
    let n = p.nodes[first];
    var probe: i64 = n.right;
    if n.kind == N_RETURN &&
        n.first >= 0 &&
        p.nodes[n.first].kind == N_BINARY {
        probe = p.nodes[n.first].left;
    } else if n.kind != N_VARIABLE { return -1; }
    if perf_std(p, dict, probe) != "dict_probe" { return -1; }
    return p.nodes[probe].symbol;
}

fn perf_lookup_pair(
    p: const Program&,
    dict: i64,
    test: i64,
    second: i64,
    missing: bool,
    rows: LintRow[>..]&
) {
    if perf_std(p, dict, test) != "contains" || second < 0 { return; }
    let stmt = p.nodes[second];
    let call = if stmt.kind == N_VARIABLE { stmt.right } else { second };
    let name = perf_std(p, dict, call);
    if name != "get" && name != "remove" && name != "insert" { return; }
    let key = perf_second(p, test);
    if key < 0 ||
        p.nodes[key].type_id < TYPE_I8 ||
        p.nodes[key].type_id > TYPE_U64 ||
        !perf_equal_value(p, key, perf_second(p, call)) || !perf_same_place(
            p,
            perf_dict_place(p, test),
            perf_dict_place(p, call)
        ) { return; }
    let probe = perf_probe(p, dict, test);
    if probe < 0 { return; }
    let t = p.nodes[call].token;
    if !missing && name == "get" && perf_probe(p, dict, call) == probe {
        perf_note(
            p,
            rows,
            t,
            "dictionary-get",
            "contains and get invoke the same dictionary probe on the same integer key. Consider testing the optional get result once if the reference can stay live."
        );
    } else if !missing && name == "remove" && perf_probe(p, dict, call) == probe {
        perf_note(
            p,
            rows,
            t,
            "dictionary-remove",
            "On a hit contains and remove probe the same dictionary key twice. Consider using the boolean result of remove if the branch needs no earlier observation."
        );
    } else if name == "insert" && stmt.kind == N_CALL && perf_scalar(
        p,
        p.nodes[perf_second(p, call)].next
    ) {
        if missing {
            perf_note(
                p,
                rows,
                t,
                "dictionary-insert-missing",
                "On a miss contains probes before insert searches for a slot for the same key. Consider get_or_insert if eager evaluation, growth on hits and reference lifetimes permit."
            );
        } else {
            perf_note(
                p,
                rows,
                t,
                "dictionary-replace",
                "On a hit contains probes before insert checks room and searches again. Consider assigning through get if value semantics, growth and reference lifetimes permit."
            );
        }
    }
}

fn perf_reserve(
    p: const Program&,
    dict: i64,
    init: Node,
    loop_id: i64,
    rows: LintRow[>..]&
) {
    if init.kind != N_VARIABLE ||
        init.symbol < 0 ||
        init.right < 0 ||
        (init.flags & (F_VAR | F_REFERENCE | F_REUSABLE)) != F_VAR { return; }
    let record = p.nodes[init.right];
    if record.kind != N_RECORD ||
        record.token < 0 ||
        record.token + 1 >= p.tokens.len ||
        p.tokens[record.token + 1].kind != T_RCURLY { return; }
    let n = p.nodes[loop_id];
    if n.kind != N_FOR ||
        n.first < 0 ||
        n.left < 0 ||
        n.right < 0 { return; }
    let count = p.nodes[n.left];
    // The pinned implementation starts at eight slots and grows at
    // load > 2/3. The sixth distinct insert needs another table size.
    if count.kind != N_INTEGER ||
        count.type_id != TYPE_I64 ||
        count.integer < 6 ||
        count.integer > 16777216 { return; }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.right >= 0 ||
        body.first < 0 ||
        p.nodes[body.first].next >= 0 ||
        perf_std(p, dict, body.first) != "insert" { return; }
    let dst = perf_dict_place(p, body.first);
    let key = perf_second(p, body.first);
    if dst < 0 ||
        p.nodes[dst].kind != N_NAME ||
        p.nodes[dst].symbol != init.symbol ||
        key < 0 ||
        p.nodes[key].kind != N_NAME ||
        p.nodes[key].type_id != TYPE_I64 ||
        p.nodes[key].symbol != p.nodes[n.first].symbol { return; }
    let value = p.nodes[key].next;
    if value < 0 || !perf_equal_value(p, key, value) && !perf_scalar(p, value) {
        return;
    }
    perf_note(
        p,
        rows,
        p.nodes[body.first].token,
        "dictionary-reserve",
        "An empty dictionary receives at least six distinct integer keys. The sixth insert grows its initial eight slots. Consider reserve before the loop if memory, failure timing and iteration order permit."
    );
}

fn perf_dictionary(
    p: const Program&,
    dict: i64,
    id: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[id];
    if n.kind == N_IF && n.left >= 0 && n.right >= 0 {
        let condition = p.nodes[n.left];
        let missing = condition.kind == N_UNARY && condition.integer == T_NOT;
        let test = if missing { condition.left } else { n.left };
        let body = p.nodes[n.right];
        if body.kind == N_BLOCK && body.first >= 0 {
            perf_lookup_pair(
                p,
                dict,
                test,
                body.first,
                missing,
                rows
            );
        }
    } else if n.kind == N_VARIABLE && n.next >= 0 {
        if p.nodes[n.next].kind == N_FOR {
            perf_reserve(
                p,
                dict,
                n,
                n.next,
                rows
            );
        } else if n.type_id == TYPE_BOOL && p.nodes[n.next].kind == N_VARIABLE {
            perf_lookup_pair(
                p,
                dict,
                n.right,
                n.next,
                false,
                rows
            );
        }
    }
}
