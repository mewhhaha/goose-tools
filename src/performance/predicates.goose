// The standard filter and count specializations contain one for loop
// whose if-condition calls the specialized predicate. Follow that symbol
// to the actual checked body. Never classify callbacks from source text.
import performance.facts;

fn perf_callback_result(p: const Program&, fn_id: i64) -> i64 {
    if fn_id < 0 { return -1; }
    let f = p.nodes[fn_id];
    if f.kind != N_FUNCTION_VALUE ||
        f.first < 0 ||
        p.nodes[f.first].next >= 0 ||
        f.right < 0 ||
        (f.flags & (F_CHECKED | F_REACHABLE | F_NONLOCAL | F_CORO | F_CAPTURE)) != (F_CHECKED | F_REACHABLE) ||
        node_captures(p, fn_id) >= 0 { return -1; }
    let body = p.nodes[f.right];
    if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { return -1; }
    let ret = p.nodes[body.first];
    if ret.kind != N_RETURN ||
        ret.next >= 0 ||
        ret.first < 0 ||
        ret.symbol != f.symbol { return -1; }
    if p.nodes[ret.first].next >= 0 { return -1; }
    return ret.first;
}

fn perf_comparison(p: const Program&, fn_id: i64) -> bool {
    let result = perf_callback_result(p, fn_id);
    if result < 0 { return false; }
    let f = p.nodes[fn_id];
    let cmp = p.nodes[result];
    if cmp.kind != N_BINARY ||
        cmp.type_id != TYPE_BOOL ||
        cmp.next >= 0 ||
        cmp.left < 0 ||
        cmp.right < 0 ||
        (cmp.flags & (F_DISPATCH | F_SYNTHETIC | F_DIVERGES)) != 0 ||
        cmp.integer < T_EQ ||
        cmp.integer > T_GTEQ { return false; }
    var a = cmp.left;
    var b = cmp.right;
    if p.nodes[b].kind != N_INTEGER {
        a = cmp.right;
        b = cmp.left;
    }
    let raw = perf_unwrap(p, a);
    if raw < 0 ||
        p.nodes[raw].kind != N_NAME ||
        p.nodes[raw].symbol != p.nodes[f.first].symbol { return false; }
    let value = p.nodes[b];
    return value.kind == N_INTEGER &&
        value.type_id >= TYPE_I8 &&
        value.type_id <= TYPE_U64 &&
        p.nodes[a].type_id == value.type_id;
}

fn perf_predicate(p: const Program&, call: i64) -> bool {
    let source = p.symbols[p.nodes[call].symbol].node;
    if source < 0 || p.nodes[source].right < 0 { return false; }
    let init = p.nodes[p.nodes[source].right].first;
    if init < 0 ||
        p.nodes[init].kind != N_VARIABLE ||
        p.nodes[init].next < 0 { return false; }
    let loop_node = p.nodes[p.nodes[init].next];
    if loop_node.kind != N_FOR || loop_node.right < 0 { return false; }
    let test = p.nodes[loop_node.right].first;
    if test < 0 || p.nodes[test].kind != N_IF { return false; }
    let cond = p.nodes[test].left;
    if !perf_call(p, cond) { return false; }
    return perf_comparison(p, p.symbols[p.nodes[cond].symbol].node);
}

fn perf_count_test(
    p: const Program&,
    id: i64,
    parent: Node,
    rows: LintRow[>..]&
) {
    if parent.kind != N_BINARY || parent.left != id || parent.right < 0 { return; }
    let op = parent.integer;
    if (op == T_EQ || op == T_NEQ) &&
        perf_builtin(p, parent.right, 21) &&
        perf_same_place(p, p.nodes[id].first, p.nodes[parent.right].first) &&
        perf_predicate(
            p,
            id
        ) {
        perf_note(
            p,
            rows,
            p.nodes[id].token,
            "count-all",
            "count visits the entire input before comparison with its own length. The predicate is a scalar comparison. Consider all, negated for !=, if early exit preserves input stability."
        );
        return;
    }
    let x = p.nodes[parent.right];
    if x.kind != N_INTEGER ||
        x.integer != 0 ||
        op != T_EQ &&
        op != T_NEQ &&
        op != T_GT &&
        op != T_LTEQ { return; }
    if perf_predicate(p, id) {
        perf_note(
            p,
            rows,
            p.nodes[id].token,
            "count-existence",
            "count visits the entire input for a zero test. Its predicate is a scalar comparison. Consider any, negated for == or <=, if early exit preserves input stability."
        );
    }
}

// Transferring work from a materialization into a loop can invalidate a
// snapshot. Accept only simple scans with no user calls, element writes,
// reference stores, early exits or ownership transfers. This does not
// prove borrow compatibility of a proposed source edit.
recursive fn perf_read_loop(
    p: const Program&,
    id: i64,
    left: i64&
) -> bool {
    if id < 0 || left <= 0 { return false; }
    left--;
    let n = p.nodes[id];
    if (n.flags & (F_DISPATCH | F_SYNTHETIC | F_DIVERGES | F_LINEAR_MOVE | F_NONLOCAL)) != 0 {
        return false;
    }
    if n.kind == N_BLOCK ||
        perf_builtin(p, id, 0) ||
        perf_builtin(p, id, 21) {
        var item = n.first;
        while item >= 0 {
            if !perf_read_loop(p, item, left) { return false; }
            item = p.nodes[item].next;
        }
        return n.right < 0;
    }
    if n.kind == N_ASSIGN && n.left >= 0 {
        let dst = p.nodes[n.left];
        if dst.kind != N_NAME ||
            dst.symbol < 0 ||
            dst.type_id < TYPE_BOOL ||
            dst.type_id > TYPE_F64 { return false; }
        let local = p.symbols[dst.symbol];
        return local.flags == S_MUTABLE &&
            local.type_id == dst.type_id &&
            local.node >= 0 &&
            p.nodes[local.node].kind == N_VARIABLE &&
            perf_read_loop(p, n.right, left);
    }
    if n.kind == N_VARIABLE {
        return n.type_id >= TYPE_BOOL &&
            n.type_id <= TYPE_F64 &&
            perf_read_loop(p, n.right, left);
    }
    if n.kind == N_BINARY {
        return perf_read_loop(p, n.left, left) &&
            perf_read_loop(p, n.right, left);
    }
    if n.kind == N_CAST || n.kind == N_UNARY {
        return perf_read_loop(p, n.left, left);
    }
    return perf_scalar(p, id) ||
        n.kind == N_NAME &&
        n.symbol >= 0 &&
        n.type_id >= TYPE_BOOL &&
        n.type_id <= TYPE_STRING;
}

// The standard map loop pushes exactly F(x). Accept only a single
// capture-free scalar result without a user call or potentially trapping
// arithmetic. Follow specialization symbols, including the implicit *it.
fn perf_map(p: const Program&, call: i64) -> bool {
    let source = p.symbols[p.nodes[call].symbol].node;
    if source < 0 || p.nodes[source].right < 0 { return false; }
    let init = p.nodes[p.nodes[source].right].first;
    if init < 0 ||
        p.nodes[init].kind != N_VARIABLE ||
        p.nodes[init].next < 0 { return false; }
    let loop_node = p.nodes[p.nodes[init].next];
    if loop_node.kind != N_FOR || loop_node.right < 0 { return false; }
    let push = p.nodes[loop_node.right].first;
    if !perf_builtin(p, push, 24) { return false; }
    let transform = perf_second(p, push);
    if !perf_call(p, transform) { return false; }
    let fn_id = p.symbols[p.nodes[transform].symbol].node;
    let id = perf_callback_result(p, fn_id);
    if id < 0 { return false; }
    let n = p.nodes[id];
    let sym = p.nodes[p.nodes[fn_id].first].symbol;
    if n.type_id == TYPE_BOOL {
        return perf_comparison(p, fn_id);
    }
    if n.type_id < TYPE_I8 || n.type_id > TYPE_U64 { return false; }
    if perf_binding(p, perf_unwrap(p, id), sym) { return true; }
    if n.kind != N_BINARY ||
        n.left < 0 ||
        n.right < 0 ||
        (n.flags & (F_DISPATCH | F_SYNTHETIC | F_DIVERGES)) != 0 ||
        (n.integer != T_XOR &&
            n.integer != T_BITAND &&
            n.integer != T_BITOR) { return false; }
    return p.nodes[n.left].type_id == n.type_id &&
        p.nodes[n.right].type_id == n.type_id &&
        p.nodes[n.right].kind == N_INTEGER &&
        perf_binding(p, perf_unwrap(p, n.left), sym);
}
