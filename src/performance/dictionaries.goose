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
    let mark = rows.len;
    if !missing && name == "get" && perf_probe(p, dict, call) == probe {
        perf_note(
            p,
            rows,
            t,
            "dictionary-get",
            "On a hit contains and get execute the same probe twice. On a miss there is only one probe. Measure the hit rate and check the optional reference lifetime before sharing a result."
        );
    } else if !missing &&
        name == "remove" &&
        perf_probe(p, dict, call) == probe {
        perf_note(
            p,
            rows,
            t,
            "dictionary-remove",
            "On a hit contains and remove probe the key twice. On a miss the guarded form avoids calling remove and can be faster. Measure misses and preserve earlier branch observations."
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
                "On a miss contains probes before insert searches for a slot. On a hit get_or_insert still checks room and can grow the table or invalidate references. Measure misses and growth before changing this guard."
            );
        } else {
            perf_note(
                p,
                rows,
                t,
                "dictionary-replace",
                "On a hit contains probes before insert checks room and searches again. Assignment through get can skip growth, changing slot layout and iteration order. Measure hits and check value and reference semantics."
            );
        }
    }
    if rows.len > mark {
        rows[mark].evidence = PerfEvidence {
            token: p.nodes[test].token,
            fact: "membership check on the same key",
            receiver: perf_borrowed_place(p, test),
            input: key
        };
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
    rows[rows.len - 1].evidence = PerfEvidence {
        token: count.token,
        fact: "consecutive loop index keys",
        receiver: dst,
        input: key,
        iterations: count.integer
    };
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
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[hit.first].token,
        fact: "hit writes the same value inserted on a miss",
        receiver: receiver,
        input: key
    };
}

fn perf_dictionary(
    p: Program&,
    scopes: const Scopes&,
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
                perf_seen_key(
                    p,
                    lib,
                    dict,
                    n,
                    body,
                    rows
                );
                perf_probe_helper(
                    p,
                    scopes,
                    lib,
                    dict,
                    test,
                    body.first,
                    rows
                );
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
        if p.nodes[n.next].kind == N_IF {
            perf_dict_accumulate(
                p,
                lib,
                dict,
                n,
                rows
            );
        } else if p.nodes[n.next].kind == N_FOR {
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

// An early return or continue rejects existing keys. For a common set
// idiom both arguments are inert, but an insert on a hit may still change
// the payload, grow, or reorder the table. This remains advice.
fn perf_seen_key(
    p: const Program&,
    lib: i64,
    dict: i64,
    n: Node,
    body: Node,
    rows: LintRow[>..]&
) {
    if n.third >= 0 ||
        n.next < 0 ||
        body.right >= 0 ||
        perf_std(p, dict, n.left) != "contains" ||
        perf_std(p, dict, n.next) != "insert" { return; }
    let exit = p.nodes[body.first];
    if exit.next >= 0 || (exit.kind != N_CONTINUE && exit.kind != N_RETURN) { return; }
    if exit.kind == N_RETURN &&
        exit.first >= 0 &&
        (!perf_scalar(p, exit.first) || p.nodes[exit.first].next >= 0) { return; }
    let k = perf_second(p, n.left);
    let other = perf_second(p, n.next);
    if k < 0 ||
        other < 0 ||
        p.nodes[k].type_id < TYPE_I8 ||
        p.nodes[k].type_id > TYPE_U64 ||
        !perf_equal_value(p, k, other) ||
        !perf_same_place(
            p,
            perf_borrowed_place(p, n.left),
            perf_borrowed_place(p, n.next)
        ) ||
        perf_probe(p, dict, n.left) < 0 ||
        perf_dict_slot(
            p,
            lib,
            dict,
            n.next
        ) < 0 { return; }
    let value = p.nodes[other].next;
    if value < 0 ||
        (p.nodes[value].kind != N_INTEGER && p.nodes[value].kind != N_BOOL) { return; }
    perf_note(
        p,
        rows,
        p.nodes[n.next].token,
        "dictionary-seen",
        "On a miss in a nonempty table contains probes before insert searches again. Unconditional insert can be slower on hits, overwrite a marker and grow the table before finding an existing key. Measure the miss rate and slot growth."
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[n.left].token,
        fact: "earlier membership test",
        receiver: perf_borrowed_place(p, n.left),
        input: k
    };
}

// A get, an optional addition to a separate local, then insert of that
// local. The checked slot search and the old probe both do key work.
// A callback changes the relative order of growth and arithmetic.
fn perf_dict_accumulate(
    p: const Program&,
    lib: i64,
    dict: i64,
    n: Node,
    rows: LintRow[>..]&
) {
    if n.symbol < 0 ||
        n.next < 0 ||
        n.first >= 0 ||
        perf_std(p, dict, n.right) != "get" { return; }
    let branch = p.nodes[n.next];
    if branch.kind != N_IF ||
        !perf_binding(p, branch.left, n.symbol) ||
        branch.third >= 0 ||
        branch.right < 0 ||
        perf_std(p, dict, branch.next) != "insert" { return; }
    let arm = p.nodes[branch.right];
    if arm.kind != N_BLOCK || arm.first < 0 || arm.right >= 0 { return; }
    let op = p.nodes[arm.first];
    if op.kind != N_ASSIGN ||
        op.integer != T_PLUSEQ ||
        op.next >= 0 ||
        op.left < 0 ||
        op.right < 0 ||
        (op.flags & (F_DISPATCH | F_LINEAR_MOVE | F_SYNTHETIC)) != 0 ||
        !perf_binding(p, perf_unwrap(p, op.right), n.symbol) { return; }
    let local = p.nodes[op.left];
    if local.kind != N_NAME ||
        local.symbol < 0 ||
        local.type_id < TYPE_I8 ||
        local.type_id > TYPE_U64 ||
        p.symbols[local.symbol].flags != S_MUTABLE ||
        p.symbols[local.symbol].type_id != local.type_id { return; }
    let key = perf_second(p, n.right);
    let other = perf_second(p, branch.next);
    if key < 0 ||
        other < 0 ||
        p.nodes[key].type_id < TYPE_I8 ||
        p.nodes[key].type_id > TYPE_U64 ||
        p.nodes[key].symbol == local.symbol ||
        !perf_equal_value(p, key, other) ||
        !perf_binding(p, p.nodes[other].next, local.symbol) ||
        !perf_same_place(
            p,
            perf_borrowed_place(p, n.right),
            perf_borrowed_place(p, branch.next)
        ) ||
        perf_probe(p, dict, n.right) < 0 ||
        perf_dict_slot(
            p,
            lib,
            dict,
            branch.next
        ) < 0 { return; }
    perf_note(
        p,
        rows,
        p.nodes[branch.next].token,
        "dictionary-accumulate",
        "The value read by get is added to a local before insert searches the same key again. Consider update with a zero initial value if the local is not needed later and overflow, growth order and callback borrowing permit."
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[n.right].token,
        fact: "earlier value lookup",
        receiver: perf_borrowed_place(p, n.right),
        input: key
    };
}

// Follow one *resolved* helper edge. Its first statement must call get
// with its own first two parameters. No effectful argument is permitted
// between the membership test and the helper's first observation.
fn perf_probe_helper(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    dict: i64,
    test: i64,
    first: i64,
    rows: LintRow[>..]&
) {
    if perf_std(p, dict, test) != "contains" || first < 0 { return; }
    let stmt = p.nodes[first];
    if stmt.kind != N_VARIABLE || !perf_call(p, stmt.right) { return; }
    let call = p.nodes[stmt.right];
    let sym = p.symbols[call.symbol];
    if sym.node < 0 ||
        (sym.flags & (S_BUILTIN | S_FUNCTION | S_EXTERN)) != S_FUNCTION { return; }
    let f = p.nodes[sym.node];
    if f.kind != N_FUNCTION ||
        f.first < 0 ||
        f.right < 0 ||
        library_node(p, sym.node) ||
        (f.flags & (F_CORO | F_THREAD | F_CAPTURE | F_NONLOCAL | F_SYNTHETIC)) != 0 {
        return;
    }
    let key = perf_second(p, test);
    let actual = perf_second(p, stmt.right);
    if key < 0 ||
        actual < 0 ||
        p.nodes[key].type_id < TYPE_I8 ||
        p.nodes[key].type_id > TYPE_U64 ||
        !perf_equal_value(p, key, actual) ||
        !perf_same_place(
            p,
            perf_borrowed_place(p, test),
            perf_borrowed_place(p, stmt.right)
        ) { return; }
    var at = p.nodes[actual].next;
    while at >= 0 {
        let v = p.nodes[at];
        if !perf_scalar(p, at) &&
            !(v.kind == N_NAME &&
                v.symbol >= 0 &&
                p.symbols[v.symbol].flags == S_GLOBAL &&
                p.symbols[v.symbol].type_id == v.type_id &&
                v.type_id >= TYPE_I8 &&
                v.type_id <= TYPE_U64) { return; }
        at = v.next;
    }
    let body = p.nodes[f.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        p.nodes[body.first].kind != N_VARIABLE { return; }
    let get = p.nodes[body.first].right;
    let a = p.nodes[f.first];
    if a.next < 0 ||
        perf_std(p, dict, get) != "get" ||
        !perf_binding(p, perf_borrowed_place(p, get), a.symbol) ||
        !perf_binding(p, perf_second(p, get), p.nodes[a.next].symbol) { return; }
    let probe = perf_probe(p, dict, test);
    let again = perf_probe(p, dict, get);
    if probe < 0 ||
        again < 0 ||
        a.type_id < 0 ||
        p.types[a.type_id].kind != TY_REF ||
        p.nodes[a.next].type_id != p.nodes[key].type_id { return; }
    // A const dictionary reference can have its own specialization. Both
    // calls must still instantiate the same pinned generic and integer key.
    let x = p.symbols[probe].node;
    let y = p.symbols[again].node;
    if x < 0 ||
        y < 0 ||
        p.nodes[x].token != p.nodes[y].token ||
        !perf_readonly(
            p,
            scopes,
            lib,
            x,
            dict
        ) ||
        !perf_readonly(
            p,
            scopes,
            lib,
            y,
            dict
        ) { return; }
    for callee in [x, y] {
        let d = p.nodes[callee].first;
        if d < 0 ||
            p.nodes[d].next < 0 ||
            p.nodes[p.nodes[d].next].type_id != p.nodes[key].type_id { return; }
    }
    perf_note(
        p,
        rows,
        call.token,
        "dictionary-helper",
        "On a hit the helper starts with get on the key just probed by contains. Both call the same read-only dict_probe. Measure the hit rate and check later effects and reference lifetimes before passing a result through."
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[test].token,
        fact: "earlier membership test",
        receiver: perf_borrowed_place(p, test),
        input: key
    };
}
