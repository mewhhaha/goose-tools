// Count requested elements in a repeated buffer workload. These are
// upper bounds on arguments and explicit stores. They never price a
// capacity change, allocation or the number of machine instructions.
import performance.probes;

// Even the one-element append control has lost time. Shrinking
// operations have no payload. Price both sides of any alias test.
let PERF_REFILL_LIMIT: i64 = 0;

// Count checked expression nodes across a complete loop iteration,
// including arguments and callee bodies. This is a conservative proxy
// for competing work, independent of how many assignments consume it.
// Do not count the address-of inserted for a method receiver.
let PERF_RESET_EXPRESSIONS: i64 = 6;

fn perf_reset_expression(p: const Program&, n: Node) -> bool {
    // The checker lowers .len and .cap into built-in calls.
    if n.kind == N_CALL && n.symbol >= 0 {
        let s = p.symbols[n.symbol];
        return (s.flags & S_BUILTIN) != 0 && (s.index == 21 || s.index == 22);
    }
    return n.kind == N_BINARY ||
        n.kind == N_UNARY &&
        n.integer != T_BITAND ||
        n.kind == N_CAST ||
        n.kind == N_MEMBER;
}

fn perf_product(count: i64, units: i64) -> i64 {
    if units == 0 || count == 0 { return 0; }
    if units < 0 || count < 0 || units > PERF_MAX / count { return PERF_MAX; }
    return count * units;
}

fn perf_requested(
    visits: i64,
    elements: i64,
    token: i64,
    total: i64&,
    blocker: i64&
) -> bool {
    let n = perf_product(visits, elements);
    if n >= PERF_MAX - total {
        blocker = token;
        return false;
    }
    total += n;
    if total > PERF_REFILL_LIMIT && blocker < 0 { blocker = token; }
    return true;
}

fn perf_transfer_size(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    op: i64,
    fuel: i64&
) -> i64 {
    if op == 24 { return 1; }
    // A pop, pop_n or clear does not write new elements.
    if op == 26 || op == 27 || op == 29 { return 0; }
    let input = perf_second(p, id);
    if input < 0 { return PERF_MAX; }
    let count = if op == 28 {
        // Count the whole requested length, even when some of it
        // might have been present at the start of this operation.
        perf_amount(p, x, input, id, 24, fuel)
    } else {
        perf_width(p, x, input, id, 24, fuel)
    };
    return if count.high < count.low { PERF_MAX } else { count.high };
}

// The direct backend's cg_numeric_const_divmod uses a mask for a
// remainder by a positive literal power of two, and a shift for the
// corresponding unsigned quotient. Recognize only that checked subset.
fn perf_divides(p: const Program&, n: Node) -> bool {
    let op = n.integer;
    if op != T_DIV && op != T_MOD && op != T_DIVEQ && op != T_MODEQ { return false; }
    var ty = if n.kind == N_ASSIGN { p.nodes[n.left].type_id } else { n.type_id };
    if n.kind == N_BINARY &&
        n.aux >= 0 &&
        n.aux < p.types.len &&
        p.types[n.aux].kind == TY_INT { ty = n.aux; }
    if ty < 0 || ty >= p.types.len || p.types[ty].kind != TY_INT { return true; }
    // A custom storage representation or an index type cannot take
    // cg_const_divisor's fast path. Only admit primitive integers.
    if ty < TYPE_I8 || ty > TYPE_U64 { return true; }
    let rhs = p.nodes[n.right];
    // goosew marks inferred unsigned literals F_SYNTHETIC. The
    // backend uses the checked integer, including these literals.
    if rhs.kind != N_INTEGER || rhs.integer <= 0 || (rhs.flags & F_DISPATCH) != 0 { return true; }
    let v = rhs.integer;
    let signed = ty <= TYPE_I64;
    let bits = p.types[ty].count;
    if bits < 64 && v > (1 << (if signed { bits - 1 } else { bits })) - 1 { return true; }
    return (v & (v - 1)) != 0 ||
        (v > 1 && signed && (op == T_DIV || op == T_DIVEQ));
}

// Even a mask can be on the critical path. Distinguish an independent
// increment from an explicit read of a changing value. A capture or
// borrow counts as possible change. This is a conservative cost signal,
// not a claim that the current iteration necessarily feeds the next.
fn perf_feedback(p: const Program&, x: const PerfContext&, id: i64) -> bool {
    let n = p.nodes[id];
    if n.kind == N_ASSIGN {
        let target = p.nodes[n.left];
        if target.kind != N_NAME || n.integer == T_ASSIGN { return false; }
        // Only ordinary integer additions and subtractions may carry
        // a result implicitly. Inspect the right-hand side separately.
        return target.type_id < TYPE_I8 ||
            target.type_id > TYPE_U64 ||
            (n.integer != T_PLUSEQ && n.integer != T_MINUSEQ);
    }
    if n.kind != N_NAME || n.symbol < 0 { return false; }
    let ty = p.symbols[n.symbol].type_id;
    if ty < 0 { return true; }
    if p.types[ty].kind == TY_REF {
        let inner = p.types[ty].element;
        return inner >= TYPE_BOOL && inner <= TYPE_F64;
    }
    if ty < TYPE_BOOL || ty > TYPE_F64 || !x.changed[n.symbol] { return false; }
    let up = x.links[id].parent;
    return up < 0 || p.nodes[up].kind != N_ASSIGN || p.nodes[up].left != id;
}
