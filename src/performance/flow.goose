// Walk only runtime positions in the checked tree. Declaration and return
// nodes don't always have F_REACHABLE, even when their expressions do.
import performance.facts;

struct PerfStep {
    id: i64,
    parent: i64,
    repeated: bool,
    previous: i64 = -1,
    // At most one extra predecessor. At the head of a true if arm
    // this is the statement directly before that if, never a back edge.
    prior: i64 = -1,
    enclosing: i64 = -1,
}

// The checker assigns scopes to each binding of a tuple, sometimes
// leaving its container without one. Only descend from verified parent
// positions. Each operand still needs its own live scope.
fn perf_container(n: Node, parent: i64) -> bool {
    if n.kind == N_VARIABLE {
        return n.first >= 0 &&
            parent == N_BLOCK &&
            (n.flags & (F_CHECKED | F_CONST | F_SYNTHETIC)) == F_CHECKED;
    }
    if n.kind == N_BINDING {
        return parent == N_RECORD;
    }
    if n.kind == N_DEFER {
        return parent == N_BLOCK;
    }
    let projection = F_SYNTHETIC | F_REACHABLE | F_CHECKED;
    return n.kind == N_RESULT &&
        n.integer == 0 &&
        (n.flags & projection) == projection;
}

// check_constant can resolve names in an unfinished program. Reuse its
// integer semantics only on bounded, fully resolved scalar trees. The
// scratch checker is for constant_memo, never a second type or lifetime pass.
recursive fn perf_closed(
    p: const Program&,
    id: i64,
    left: i64&
) -> bool {
    if id < 0 || left <= 0 { return false; }
    left--;
    let n = p.nodes[id];
    if n.type_id < 0 || (n.flags & (F_SYNTHETIC | F_DISPATCH)) != 0 { return false; }
    let k = p.types[n.type_id].kind;
    if k != TY_INT && k != TY_BOOL { return false; }
    if n.kind == N_INTEGER || n.kind == N_BOOL { return true; }
    if n.kind == N_UNARY {
        return perf_closed(p, n.left, left);
    }
    if n.kind == N_BINARY {
        return perf_closed(p, n.left, left) && perf_closed(p, n.right, left);
    }
    if n.kind != N_NAME || n.symbol < 0 { return false; }
    let s = p.symbols[n.symbol];
    if s.node < 0 || (s.flags & ~S_GLOBAL) != 0 { return false; }
    let d = p.nodes[s.node];
    return d.kind == N_VARIABLE &&
        d.first < 0 &&
        (d.flags & (F_CHECKED | F_REFERENCE | F_VAR)) == F_CHECKED &&
        (d.left < 0 ||
            p.nodes[d.left].type_id >= 0) &&
        perf_closed(p, d.right, left);
}

fn perf_constant(
    p: Program&,
    c: Checker&,
    id: i64
) -> CheckConstant {
    var budget = 64;
    if !perf_closed(p, id, budget) {
        return CheckConstant {};
    }
    return check_constant(
        p,
        c,
        id,
        0
    );
}

// An upper bound is never a proof of available elements. Use these
// intervals only to exclude impossible branches and repeated work.
// An inverted interval denotes an unknown value.
struct PerfBounds {
    low: i64 = 0,
    high: i64 = -1,
    receiver: i64 = -1,
}

fn perf_extent(p: const Program&, ty: i64) -> PerfBounds {
    if ty < 0 { return PerfBounds {}; }
    let t = p.types[ty];
    if t.kind != TY_ARRAY && t.kind != TY_SLICE { return PerfBounds {}; }
    if t.kind == TY_SLICE ||
        t.count < 0 ||
        (t.array_kind != A_FIXED && t.array_kind != A_LIMITED) {
        return PerfBounds { high: 9223372036854775807 };
    }
    return PerfBounds {
        low: if t.array_kind == A_FIXED { t.count } else { 0 },
        high: t.count
    };
}

fn perf_length_bounds(p: const Program&, id: i64) -> PerfBounds {
    if !perf_builtin(p, id, 21) || p.nodes[id].type_id != TYPE_I64 {
        return PerfBounds {};
    }
    let receiver = p.nodes[id].first;
    var span = perf_extent(p, perf_receiver(p, receiver));
    if span.high >= 0 { span.receiver = receiver; }
    return span;
}

// Length op constant, or constant + length. Both operands must be
// ordinary i64 values. The amount is checked by perf_constant below.
fn perf_length_operand(p: const Program&, id: i64) -> i64 {
    let n = p.nodes[id];
    if n.kind == N_CALL {
        return if perf_builtin(p, id, 21) { id } else { -1 };
    }
    if n.kind != N_BINARY ||
        (n.integer != T_MINUS && n.integer != T_PLUS) ||
        n.type_id != TYPE_I64 ||
        (n.flags & (F_SYNTHETIC | F_DISPATCH)) != 0 ||
        n.left < 0 ||
        n.right < 0 ||
        p.nodes[n.left].type_id != TYPE_I64 ||
        p.nodes[n.right].type_id != TYPE_I64 { return -1; }
    if perf_builtin(p, n.left, 21) { return n.left; }
    if n.integer == T_PLUS && perf_builtin(p, n.right, 21) { return n.right; }
    return -1;
}

fn perf_bounds(
    p: Program&,
    c: Checker&,
    id: i64
) -> PerfBounds {
    if id < 0 { return PerfBounds {}; }
    let base = perf_length_operand(p, id);
    if base < 0 {
        let v = perf_constant(p, c, id);
        if v.valid {
            return PerfBounds { low: v.value, high: v.value };
        }
        return PerfBounds {};
    }
    let n = p.nodes[id];
    var span = perf_length_bounds(p, base);
    if id == base || span.high < 0 { return span; }
    let k = perf_constant(p, c, if base == n.left { n.right } else { n.left });
    if !k.valid { return PerfBounds {}; }
    // Lengths are nonnegative, so only the high end can overflow.
    // Test subtraction without negating k, which can be i64 minimum.
    if n.integer == T_MINUS {
        if k.value < 0 && span.high > 9223372036854775807 + k.value { return PerfBounds {}; }
        span.low -= k.value;
        span.high -= k.value;
    } else {
        if k.value > 0 && span.high > 9223372036854775807 - k.value { return PerfBounds {}; }
        span.low += k.value;
        span.high += k.value;
    }
    return span;
}

// Two adjacent reads of the same stable place have a common length.
// Each offset is a closed constant that cannot overflow the length.
// Cancel the common term for comparison only.
// Equal types, capacities or fields of different owners do not suffice.
fn perf_endpoints(
    p: Program&,
    c: Checker&,
    left: i64,
    right: i64
) -> PerfBounds, PerfBounds {
    var a = perf_bounds(p, c, left);
    var b = perf_bounds(p, c, right);
    if a.receiver >= 0 && b.receiver >= 0 && perf_same_place(p, a.receiver, b.receiver) {
        a.high = a.low;
        b.high = b.low;
    }
    return a, b;
}

fn perf_relation(
    p: Program&,
    c: Checker&,
    n: Node
) -> i64 {
    if n.kind != N_BINARY ||
        n.type_id != TYPE_BOOL ||
        n.left < 0 ||
        n.right < 0 ||
        (n.flags & (F_SYNTHETIC | F_DISPATCH)) != 0 ||
        p.nodes[n.left].type_id != TYPE_I64 ||
        p.nodes[n.right].type_id != TYPE_I64 ||
        (perf_length_operand(p, n.left) < 0 && perf_length_operand(p, n.right) < 0) {
        return -1;
    }
    let op = n.integer;
    let reverse = op == T_GT || op == T_GTEQ;
    let a, b = perf_endpoints(
        p,
        c,
        if reverse { n.right } else { n.left },
        if reverse { n.left } else { n.right }
    );
    if a.low > a.high || b.low > b.high { return -1; }
    if op == T_EQ || op == T_NEQ {
        if a.high < b.low || b.high < a.low {
            return if op == T_EQ { 0 } else { 1 };
        }
        if a.low == a.high && b.low == b.high {
            return if op == T_EQ { 1 } else { 0 };
        }
    } else if op == T_LT || op == T_GT {
        if a.high < b.low { return 1; }
        if a.low >= b.high { return 0; }
    } else if op == T_LTEQ || op == T_GTEQ {
        if a.high <= b.low { return 1; }
        if a.low > b.high { return 0; }
    }
    return -1;
}

// Truth on completion, with -1 for unknown. A decisive right operand can
// settle the result even when the left one calls user code. The walk below
// still visits the left operand, and skips the right only on a short circuit.
recursive fn perf_logic(
    p: Program&,
    c: Checker&,
    id: i64,
    budget: i64&
) -> i64 {
    if id < 0 || budget <= 0 { return -1; }
    budget--;
    let n = p.nodes[id];
    let plain = n.type_id == TYPE_BOOL &&
        (n.flags & (F_SYNTHETIC | F_DISPATCH)) == 0 &&
        n.left >= 0;
    if plain &&
        n.kind == N_UNARY &&
        n.integer == T_NOT &&
        p.nodes[n.left].type_id == TYPE_BOOL {
        let v = perf_logic(p, c, n.left, budget);
        return if v < 0 { -1 } else { 1 - v };
    }
    if plain && n.kind == N_BINARY && n.right >= 0 {
        if n.integer == T_ANDAND || n.integer == T_OROR {
            let stop = if n.integer == T_ANDAND { 0 } else { 1 };
            let a = perf_logic(p, c, n.left, budget);
            if a == stop { return stop; }
            let b = perf_logic(p, c, n.right, budget);
            if b == stop { return stop; }
            return if a < 0 || b < 0 { -1 } else { 1 - stop };
        }
        if (n.integer == T_EQ || n.integer == T_NEQ) &&
            p.nodes[n.left].type_id == TYPE_BOOL &&
            p.nodes[n.right].type_id == TYPE_BOOL {
            let a = perf_logic(p, c, n.left, budget);
            if a < 0 { return -1; }
            let b = perf_logic(p, c, n.right, budget);
            if b < 0 { return -1; }
            return if (a == b) == (n.integer == T_EQ) { 1 } else { 0 };
        }
    }
    let value = perf_constant(p, c, id);
    if value.valid {
        return if value.value == 0 { 0 } else { 1 };
    }
    return perf_relation(p, c, n);
}

fn perf_truth(
    p: Program&,
    c: Checker&,
    id: i64
) -> i64 {
    var budget = 64;
    return perf_logic(p, c, id, budget);
}

// 0 for an empty iterable, 1 for at most one visit, 2 if multiple visits
// are possible. Use the least start and greatest end without subtracting
// arbitrary signed or unsigned values.
fn perf_trips(
    p: Program&,
    c: Checker&,
    id: i64
) -> i64 {
    if id < 0 { return 2; }
    let n = p.nodes[id];
    if n.kind == N_RANGE {
        let a, b = perf_endpoints(p, c, n.left, n.right);
        let signed = n.type_id >= 0 &&
            p.types[n.type_id].kind == TY_INT &&
            (p.types[n.type_id].flags & TF_UNSIGNED) == 0;
        if a.low <= a.high &&
            b.low <= b.high &&
            (signed || a.low >= 0 && b.low >= 0) {
            if a.low > b.high { return 0; }
            if (n.flags & F_INCLUSIVE) != 0 {
                return if a.low == b.high { 1 } else { 2 };
            }
            if a.low == b.high { return 0; }
            // Strictly ordered, so a.low + 1 fits even at signed extrema.
            return if a.low + 1 == b.high { 1 } else { 2 };
        }
        if perf_same_place(p, n.left, n.right) {
            return if (n.flags & F_INCLUSIVE) == 0 { 0 } else { 1 };
        }
        return 2;
    }
    if n.type_id < 0 { return 2; }
    let t = p.types[n.type_id];
    if t.kind == TY_ARRAY || t.kind == TY_REF {
        let span = perf_extent(p, perf_receiver(p, id));
        if span.high >= 0 { return min(2, span.high); }
    }
    if n.kind == N_STRING && n.token >= 0 && token_text(p, n.token).len <= 3 {
        return max(0, token_text(p, n.token).len - 2);
    }
    if t.kind != TY_INT { return 2; }
    let count = perf_bounds(p, c, id);
    if count.low <= count.high && (count.low >= 0 || (t.flags & TF_UNSIGNED) == 0) {
        return max(0, min(2, count.high));
    }
    return 2;
}

fn perf_stops(
    p: Program&,
    c: Checker&,
    id: i64
) -> bool {
    let n = p.nodes[id];
    if (n.flags & F_DIVERGES) != 0 ||
        n.kind == N_RETURN ||
        n.kind == N_BREAK ||
        n.kind == N_CONTINUE { return true; }
    if n.kind == N_IF {
        let truth = perf_truth(p, c, n.left);
        let which = if truth == 0 { n.third } else { n.right };
        if truth >= 0 && which >= 0 && (p.nodes[which].flags & F_DIVERGES) != 0 {
            return true;
        }
    }
    if perf_builtin(p, id, 3) && perf_truth(p, c, n.first) == 0 { return true; }
    return false;
}

fn perf_child(
    work: PerfStep[>..]&,
    step: PerfStep,
    id: i64
) {
    if id >= 0 {
        work.push(PerfStep {
            id: id,
            parent: step.id,
            repeated: step.repeated,
            enclosing: step.parent,
            prior: step.previous
        });
    }
}

// At the end of a function goosew moves a tail loop or if under an implicit
// return with the same token. It is still a void statement at this site.
// Never unwrap explicit returns, result expressions or unrelated tokens.
fn perf_statement(p: const Program&, id: i64) -> i64 {
    if id < 0 { return id; }
    let n = p.nodes[id];
    if n.kind != N_RETURN ||
        (n.flags & (F_IMPLICIT_RETURN | F_CHECKED)) != (F_IMPLICIT_RETURN | F_CHECKED) ||
        n.first < 0 ||
        n.first != n.last ||
        n.next >= 0 { return id; }
    let child = p.nodes[n.first];
    if (child.kind == N_FOR || child.kind == N_WHILE || child.kind == N_IF) &&
        child.next < 0 &&
        child.token == n.token &&
        child.type_id == TYPE_VOID {
        return n.first;
    }
    return id;
}

fn perf_children(
    p: Program&,
    c: Checker&,
    step: PerfStep,
    work: PerfStep[>..]&,
    visits: i64
) {
    let n = p.nodes[step.id];
    let k = n.kind;
    if k == N_BLOCK {
        var at = n.first;
        var prev = -1;
        var prior = -1;
        while at >= 0 {
            work.push(PerfStep {
                id: perf_statement(p, at),
                parent: step.id,
                repeated: step.repeated,
                previous: prev,
                prior: if prev >= 0 { prior } else if p.nodes[step.parent].kind == N_IF &&
                    p.nodes[step.parent].right == step.id { step.prior } else { -1 },
                enclosing: step.parent
            });
            if perf_stops(p, c, at) { return; }
            prior = prev;
            prev = at;
            at = p.nodes[at].next;
        }
        perf_child(work, step, n.right);
    } else if k == N_IF {
        perf_child(work, step, n.left);
        let truth = perf_truth(p, c, n.left);
        if truth != 0 {
            perf_child(work, step, n.right);
        }
        if truth != 1 {
            perf_child(work, step, n.third);
        }
    } else if k == N_WHILE || k == N_FOR || k == N_LOOP {
        perf_child(work, step, n.left);
        if n.right >= 0 && visits != 0 {
            let repeat = visits > 1 && (p.nodes[n.right].flags & F_DIVERGES) == 0;
            work.push(PerfStep {
                id: n.right,
                parent: step.id,
                repeated: step.repeated || repeat
            });
        }
    } else if k == N_MATCH {
        perf_child(work, step, n.left);
        // Do not guess which literal or guarded arm a constant selects.
        if perf_constant(p, c, n.left).valid { return; }
        var a = n.first;
        while a >= 0 {
            let arm = p.nodes[a];
            if arm.kind == N_ARM && arm.third < 0 {
                perf_child(work, step, arm.right);
            }
            a = arm.next;
        }
    } else if k == N_VARIABLE || k == N_MULTI_ASSIGN {
        var a = n.right;
        while a >= 0 {
            perf_child(work, step, a);
            if (p.nodes[a].flags & F_DIVERGES) != 0 { break; }
            a = p.nodes[a].next;
        }
    } else if k == N_BINDING ||
        k == N_ASSIGN ||
        k == N_DEFER {
        perf_child(work, step, n.right);
    } else if k == N_CALL ||
        k == N_RETURN ||
        k == N_ARRAY ||
        k == N_RECORD ||
        k == N_TUPLE {
        if k == N_CALL && !perf_call(p, step.id) { return; }
        let assertion = perf_builtin(p, step.id, 3);
        var a = n.first;
        while a >= 0 {
            perf_child(work, step, a);
            if assertion || (p.nodes[a].flags & F_DIVERGES) != 0 { break; }
            a = p.nodes[a].next;
        }
    } else if k == N_BINARY ||
        k == N_SLICE ||
        k == N_INDEX ||
        k == N_RANGE {
        perf_child(work, step, n.left);
        if k == N_BINARY && (n.integer == T_ANDAND || n.integer == T_OROR) {
            let truth = perf_truth(p, c, n.left);
            if n.integer == T_ANDAND &&
                truth == 0 ||
                n.integer == T_OROR &&
                truth == 1 { return; }
        }
        perf_child(work, step, n.right);
        if k == N_SLICE {
            perf_child(work, step, n.third);
        }
    } else if k == N_RESULT ||
        k == N_BREAK ||
        k == N_CAST ||
        k == N_UNARY ||
        k == N_MEMBER ||
        k == N_EXPR_STMT {
        perf_child(work, step, n.left);
    }
}
