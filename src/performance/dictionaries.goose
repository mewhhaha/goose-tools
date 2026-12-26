// dictionary.goose is a separate optional contract. A local module or a
// --stdlib override with different probing or growth must not inherit it.
import performance.flow;

const PERF_DICTIONARY: const u8[:] = embed_file("../../build/lint-dictionary.txt");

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
        !perf_equal_value(p, key, perf_second(p, call)) ||
        !perf_same_place(
            p,
            perf_borrowed_place(p, test),
            perf_borrowed_place(p, call)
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
    } else if !missing &&
        name == "remove" &&
        perf_probe(p, dict, call) == probe {
        perf_note(
            p,
            rows,
            t,
            "dictionary-remove",
            "On a hit contains and remove probe the same dictionary key twice. Consider using the boolean result of remove if the branch needs no earlier observation."
        );
    } else if name == "insert" &&
        stmt.kind == N_CALL &&
        perf_scalar(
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
    let dst = perf_borrowed_place(p, body.first);
    let key = perf_second(p, body.first);
    if dst < 0 ||
        p.nodes[dst].kind != N_NAME ||
        p.nodes[dst].symbol != init.symbol ||
        key < 0 ||
        p.nodes[key].kind != N_NAME ||
        p.nodes[key].type_id != TYPE_I64 ||
        p.nodes[key].symbol != p.nodes[n.first].symbol { return; }
    let value = p.nodes[key].next;
    if value < 0 ||
        !perf_equal_value(p, key, value) &&
        !perf_scalar(p, value) {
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

// Both arms must reach the same specialized slot search after a room
// check. Inspect the resolved bodies. A same-spelled overload is insufficient.
fn perf_dict_slot(
    p: const Program&,
    lib: i64,
    dict: i64,
    call: i64
) -> i64 {
    let callee = p.symbols[p.nodes[call].symbol].node;
    if callee < 0 || p.nodes[callee].right < 0 { return -1; }
    let room = p.nodes[p.nodes[callee].right].first;
    if perf_std(p, dict, room) != "dict_room" { return -1; }
    let hash = p.nodes[room].next;
    if hash < 0 ||
        p.nodes[hash].kind != N_VARIABLE ||
        perf_std(p, lib, p.nodes[hash].right) != "hash" { return -1; }
    let slot = p.nodes[hash].next;
    if slot < 0 ||
        p.nodes[slot].kind != N_VARIABLE ||
        perf_std(p, dict, p.nodes[slot].right) != "dict_slot" { return -1; }
    return slot;
}

// Resolve F in update<K,V,F> to the checked function value. Only a
// single assignment to its mutable scalar parameter qualifies. In particular
// a read-modify-write or a callback with a second statement does not.
fn perf_dict_setter(
    p: const Program&,
    slot: i64,
    value: i64
) -> bool {
    let check = p.nodes[slot].next;
    if check < 0 || p.nodes[check].kind != N_IF { return false; }
    let call = p.nodes[check].next;
    if !perf_call(p, call) || p.nodes[call].next >= 0 { return false; }
    let id = p.symbols[p.nodes[call].symbol].node;
    if id < 0 { return false; }
    let f = p.nodes[id];
    if f.kind != N_FUNCTION_VALUE ||
        f.first < 0 ||
        f.right < 0 ||
        p.nodes[f.first].next >= 0 ||
        (f.flags & (F_CHECKED | F_REACHABLE | F_NONLOCAL | F_CORO | F_THREAD)) != (F_CHECKED | F_REACHABLE) {
        return false;
    }
    let param = p.nodes[f.first];
    if param.type_id < 0 || param.symbol < 0 { return false; }
    let t = p.types[param.type_id];
    if t.kind != TY_REF ||
        t.element != p.nodes[value].type_id ||
        (t.flags & (TF_CONST | TF_OPTIONAL | TF_LINEAR)) != 0 { return false; }
    let body = p.nodes[f.right];
    if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { return false; }
    let op = p.nodes[body.first];
    return op.kind == N_ASSIGN &&
        op.integer == T_ASSIGN &&
        op.first < 0 &&
        op.next < 0 &&
        (op.flags & (F_LINEAR_MOVE | F_DISPATCH)) == 0 &&
        perf_binding(p, op.left, param.symbol) &&
        perf_equal_value(p, op.right, value);
}

fn perf_upsert(
    p: const Program&,
    lib: i64,
    dict: i64,
    test: i64,
    hit: Node,
    alternate: i64,
    rows: LintRow[>..]&
) {
    if alternate < 0 ||
        hit.right >= 0 ||
        p.nodes[hit.first].next >= 0 ||
        perf_std(p, dict, test) != "contains" ||
        perf_std(p, dict, hit.first) != "update" { return; }
    let miss = p.nodes[alternate];
    if miss.kind != N_BLOCK ||
        miss.right >= 0 ||
        miss.first < 0 ||
        p.nodes[miss.first].next >= 0 ||
        perf_std(p, dict, miss.first) != "insert" { return; }
    let key = perf_second(p, test);
    if key < 0 ||
        p.nodes[key].type_id < TYPE_I8 ||
        p.nodes[key].type_id > TYPE_U64 ||
        perf_probe(p, dict, test) < 0 { return; }
    let receiver = perf_borrowed_place(p, test);
    var value = -1;
    var slot = -1;
    for call in [hit.first, miss.first] {
        let k = perf_second(p, call);
        if !perf_same_place(p, receiver, perf_borrowed_place(p, call)) ||
            !perf_equal_value(p, key, k) { return; }
        let v = p.nodes[k].next;
        if v < 0 ||
            p.nodes[v].next >= 0 ||
            p.nodes[v].type_id < TYPE_I8 ||
            p.nodes[v].type_id > TYPE_U64 { return; }
        let found = perf_dict_slot(
            p,
            lib,
            dict,
            call
        );
        if found < 0 { return; }
        if slot < 0 {
            slot = found;
            value = v;
        } else if !perf_equal_value(p, value, v) ||
            p.nodes[p.nodes[slot].right].symbol != p.nodes[p.nodes[found].right].symbol {
            return;
        }
    }
    if slot < 0 || !perf_dict_setter(p, slot, value) { return; }
    perf_note(
        p,
        rows,
        p.nodes[test].token,
        "dictionary-upsert",
        "contains probes the key before both branches search for its slot. The update callback only assigns the integer also passed to insert. Consider one insert, checking evaluation order, aliasing and growth."
    );
}

fn perf_dictionary(
    p: Program&,
    c: Checker&,
    lib: i64,
    dict: i64,
    id: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[id];
    if n.kind == N_IF && n.left >= 0 && n.right >= 0 {
        // The last operand of && is evaluated immediately before the
        // true arm. No such fact holds for || or the false arm.
        var last: i64 = n.left;
        let condition = p.nodes[n.left];
        if condition.kind == N_BINARY && condition.integer == T_ANDAND {
            if condition.right < 0 || perf_truth(p, c, condition.left) == 0 { return; }
            last = condition.right;
        }
        let check = p.nodes[last];
        let missing = check.kind == N_UNARY && check.integer == T_NOT;
        let test = if missing { check.left } else { last };
        let body = p.nodes[n.right];
        if body.kind == N_BLOCK && body.first >= 0 {
            if !missing && last == n.left {
                perf_upsert(
                    p,
                    lib,
                    dict,
                    test,
                    body,
                    n.third,
                    rows
                );
            }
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
