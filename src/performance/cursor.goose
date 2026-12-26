// A deliberately small lower-bound analysis for truncation. No assumption
// that a signed counter is a size just because it is used as an index.
import performance.flow;
import performance.reuse;

fn perf_count_seed(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    if n.type_id != TYPE_I64 ||
        (n.flags & (F_DISPATCH | F_LINEAR_MOVE)) != 0 { return false; }
    // The checker's expression-only proofs survive the checking scope.
    // Never ask a fresh Checker to reconstruct its local variable table.
    if n.kind == N_INTEGER {
        if (n.flags & (F_UNSIGNED | F_SYNTHETIC)) != 0 { return false; }
    } else if (!perf_builtin(p, id, 21) && !perf_builtin(p, id, 22)) ||
        !perf_place(p, n.first) { return false; }
    var c = Checker {};
    return check_nonnegative_get(p, c, id) == -1;
}

// Only scalar names, literals, checked indexing, builtin lengths, integer
// comparisons and conjunctions. There is no address-taking or opaque call.
recursive fn perf_cursor_read(
    p: const Program&,
    id: i64,
    fuel: i64&
) -> bool {
    if id < 0 || fuel <= 0 { return false; }
    fuel--;
    let n = p.nodes[id];
    // check_expect replaces an in-range integer with a checked constant
    // of the comparison width, including 128 when compared with a u8.
    if n.kind == N_INTEGER &&
        n.type_id >= TYPE_I8 &&
        n.type_id <= TYPE_U64 &&
        (n.flags & F_CHECKED) != 0 &&
        n.token >= 0 &&
        p.tokens[n.token].kind == T_INTLIT {
        return true;
    }
    if n.type_id < TYPE_BOOL ||
        n.type_id > TYPE_U64 ||
        (n.flags & (F_DISPATCH | F_LINEAR_MOVE | F_SYNTHETIC | F_REFERENCE_CONTEXT | F_FROM_END)) != 0 {
        return false;
    }
    if n.kind == N_NAME || n.kind == N_INTEGER { return true; }
    if n.kind == N_MEMBER {
        // A field of a record read at a direct index cannot run a
        // callback. Still check the entire index expression for effects.
        let record = perf_unwrap(p, n.left);
        if record < 0 || n.symbol < 0 { return false; }
        let x = p.nodes[record];
        if x.kind != N_INDEX {
            return perf_place(p, record);
        }
        return (x.flags & (F_DISPATCH | F_LINEAR_MOVE | F_FROM_END)) == 0 &&
            perf_place(p, x.left) &&
            perf_cursor_read(p, x.right, fuel);
    }
    if n.kind == N_INDEX {
        return perf_place(p, n.left) && perf_cursor_read(p, n.right, fuel);
    }
    if perf_builtin(p, id, 21) {
        return perf_place(p, n.first);
    }
    return n.kind == N_BINARY &&
        n.type_id == TYPE_BOOL &&
        (n.integer == T_ANDAND || n.integer >= T_EQ && n.integer <= T_GTEQ) &&
        perf_cursor_read(p, n.left, fuel) &&
        perf_cursor_read(p, n.right, fuel);
}

// A strict upper bound of type i64 implies room for exactly one +1.
// The proof is local to this successful branch or loop iteration.
fn perf_cursor_room(
    p: const Program&,
    id: i64,
    sym: i64
) -> bool {
    var test = p.nodes[id];
    while test.kind == N_BINARY && test.integer == T_ANDAND {
        test = p.nodes[test.left];
    }
    return test.kind == N_BINARY &&
        test.integer == T_LT &&
        perf_binding(p, test.left, sym) &&
        p.nodes[test.right].type_id == TYPE_I64;
}

fn perf_cursor_local(p: const Program&, sym: i64) -> bool {
    if sym < 0 { return false; }
    let s = p.symbols[sym];
    if s.flags != S_MUTABLE || s.type_id != TYPE_I64 || s.node < 0 { return false; }
    let n = p.nodes[s.node];
    return n.kind == N_VARIABLE &&
        n.symbol == sym &&
        n.right >= 0 &&
        (n.flags & (F_VAR | F_CHECKED | F_REFERENCE | F_MULTI | F_LINEAR_MOVE | F_REUSABLE | F_SYNTHETIC)) == (F_CHECKED | F_VAR);
}

// Walk from a fresh local declaration up to use, in the same statement
// list. A nested arm may have zero executions. Require the invariant on
// every path and discard the extra upper bound at every join.
recursive fn perf_cursor_path(
    p: const Program&,
    first: i64,
    stop: i64,
    sym: i64,
    available: bool,
    fuel: i64&
) -> bool {
    var at = first;
    var room = available;
    while at != stop {
        if stop >= 0 && perf_statement(p, at) == stop { return true; }
        if at < 0 || fuel <= 0 { return false; }
        fuel--;
        let n = p.nodes[at];
        if (n.flags & (F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE | F_MULTI | F_SYNTHETIC)) != 0 {
            return false;
        }
        if n.kind == N_VARIABLE {
            if n.first >= 0 ||
                n.right < 0 ||
                n.type_id < TYPE_I8 ||
                n.type_id > TYPE_U64 ||
                !perf_cursor_read(p, n.right, fuel) { return false; }
        } else if n.kind == N_ASSIGN {
            if n.integer != T_PLUSEQ ||
                n.left < 0 ||
                p.nodes[n.left].kind != N_NAME ||
                !perf_cursor_local(p, p.nodes[n.left].symbol) ||
                !perf_number(p, n.right, 1) { return false; }
            if p.nodes[n.left].symbol == sym {
                if !room { return false; }
                room = false;
            }
        } else if n.kind == N_WHILE || n.kind == N_IF {
            if n.third >= 0 || n.right < 0 || !perf_cursor_read(p, n.left, fuel) {
                return false;
            }
            let body = p.nodes[n.right];
            if body.kind != N_BLOCK ||
                body.right >= 0 ||
                !perf_cursor_path(
                    p,
                    body.first,
                    -1,
                    sym,
                    perf_cursor_room(p, n.left, sym),
                    fuel
                ) { return false; }
            room = false;
        } else { return false; }
        at = n.next;
    }
    return true;
}

// A bound read by value is unchanged on the edge straight from a guard.
// Neither an earlier operand nor an earlier statement supplies this fact.
fn perf_cursor_guard(
    p: const Program&,
    step: PerfStep,
    sym: i64
) -> i64 {
    let edge = if step.previous >= 0 { step.previous } else { step.enclosing };
    if edge < 0 { return -1; }
    let branch = p.nodes[edge];
    if branch.kind != N_IF || branch.left < 0 || branch.right < 0 { return -1; }
    let test = p.nodes[branch.left];
    if test.kind != N_BINARY ||
        test.type_id != TYPE_BOOL ||
        (test.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) ||
        !perf_binding(p, test.left, sym) ||
        !perf_number(p, test.right, 0) ||
        p.nodes[test.right].type_id != TYPE_I64 { return -1; }
    if step.previous < 0 &&
        branch.right == step.parent &&
        (test.integer == T_GTEQ || test.integer == T_GT) { return test.token; }
    let body = p.nodes[branch.right];
    if step.previous >= 0 &&
        branch.third < 0 &&
        body.kind == N_BLOCK &&
        body.first >= 0 &&
        p.nodes[body.first].kind == N_RETURN &&
        (test.integer == T_LT || test.integer == T_LTEQ) { return test.token; }
    return -1;
}

fn perf_nonnegative_cut(
    p: const Program&,
    step: PerfStep,
    id: i64
) -> PerfEvidence {
    let none = PerfEvidence {};
    if id < 0 { return none; }
    let bound = p.nodes[id];
    if bound.type_id != TYPE_I64 ||
        bound.token < 0 ||
        (bound.flags & (F_DISPATCH | F_SYNTHETIC | F_REFERENCE_CONTEXT)) != 0 {
        return none;
    }
    if bound.kind == N_INTEGER &&
        p.tokens[bound.token].kind == T_INTLIT &&
        bound.integer > 0 &&
        bound.integer <= 2147483647 {
        return PerfEvidence {
            token: bound.token,
            fact: "positive integer limit"
        };
    }
    if bound.kind != N_NAME ||
        bound.symbol < 0 ||
        p.tokens[bound.token].kind != T_IDENT { return none; }
    let s = p.symbols[bound.symbol];
    if s.type_id != TYPE_I64 || s.node < 0 { return none; }
    let decl = p.nodes[s.node];
    if perf_scalar(p, id) || perf_cursor_local(p, bound.symbol) {
        let edge = perf_cursor_guard(p, step, bound.symbol);
        if edge >= 0 {
            return PerfEvidence {
                token: edge,
                fact: "nonnegative limit on this branch",
                input: id
            };
        }
    }
    if perf_let(p, decl) && perf_count_seed(p, decl.right) {
        return PerfEvidence {
            token: p.nodes[decl.right].token,
            fact: "saved nonnegative limit",
            input: id
        };
    }
    if !perf_cursor_local(p, bound.symbol) { return none; }
    var seed = decl.right;
    let init = p.nodes[seed];
    if init.kind == N_NAME && init.symbol >= 0 {
        let start = p.symbols[init.symbol].node;
        if start < 0 || !perf_let(p, p.nodes[start]) { return none; }
        seed = p.nodes[start].right;
    }
    var fuel = 64;
    if !perf_count_seed(p, seed) ||
        !perf_cursor_path(
            p,
            decl.next,
            step.id,
            bound.symbol,
            false,
            fuel
        ) { return none; }
    return PerfEvidence {
        token: p.nodes[seed].token,
        fact: "nonnegative cursor with checked increments",
        input: id
    };
}
