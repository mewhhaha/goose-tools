// Bulk operations need a real space proof. A growable array is not known
// to have space just because its length is zero. Limited arrays have a
// static capacity. A pop_n that just succeeded also proves that the same
// ordinary owner previously held at least that many additional elements.
import performance.shrink;
import performance.evidence;

fn perf_limited(p: const Program&, ty: i64) -> bool {
    if ty < 0 { return false; }
    let t = p.types[ty];
    return t.kind == TY_ARRAY &&
        t.array_kind == A_LIMITED &&
        !t.length_explicit &&
        t.storage == 0 &&
        !t.holds_linear &&
        t.element >= TYPE_I8 &&
        t.element <= TYPE_U64 &&
        t.count > 0 &&
        t.count <= 2147483647;
}

fn perf_small_count(p: const Program&, id: i64) -> i64 {
    if id < 0 { return -1; }
    let n = p.nodes[id];
    if n.kind != N_INTEGER ||
        n.type_id != TYPE_I64 ||
        n.integer < 0 ||
        n.integer > 2147483647 ||
        (n.flags & (F_CHECKED | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != F_CHECKED { return -1; }
    return n.integer;
}

fn perf_dynamic_limit(p: const Program&, ty: i64) -> bool {
    if ty < 0 { return false; }
    let t = p.types[ty];
    return t.kind == TY_ARRAY &&
        t.array_kind == A_LIMITED &&
        t.count < 0 &&
        t.size == 6 * p.pointer_bytes &&
        !t.length_explicit &&
        t.storage == 0 &&
        !t.holds_linear &&
        t.element >= TYPE_I8 &&
        t.element <= TYPE_U64;
}

// [..N] has zero live elements. On the direct backend the constructor
// has already checked N * stride and reserved those bytes before the
// next statement. A runtime expression for N is not a literal bound.
fn perf_reserved(p: const Program&, decl: i64, target: i64) -> i64 {
    let dst = p.nodes[target];
    let d = p.nodes[decl];
    if d.right < 0 ||
        d.symbol != dst.symbol ||
        d.type_id != dst.type_id ||
        (!perf_dynamic_limit(p, dst.type_id) && !perf_plain_buffer(p, target)) { return -1; }
    let a = p.nodes[d.right];
    if a.kind != N_ARRAY ||
        a.first >= 0 ||
        a.right >= 0 ||
        a.next >= 0 ||
        a.type_id != dst.type_id ||
        a.third < 0 ||
        (a.flags & (F_REUSABLE | F_LINEAR_MOVE)) != 0 {
        return -1;
    }
    return perf_small_count(p, a.third);
}

// The cheap candidate scan must include literal reservations even
// when plain updates or the source slice declaration precede the loop.
fn perf_reserved_loop(p: const Program&, d: Node) -> bool {
    if d.right < 0 || p.nodes[d.right].kind != N_ARRAY || p.nodes[d.right].third < 0 {
        return false;
    }
    var at = d.next;
    for _i in 16 {
        if at < 0 { return false; }
        let n = p.nodes[at];
        let view = n.kind == N_VARIABLE && n.right >= 0 && p.nodes[n.right].kind == N_SLICE;
        if n.kind != N_CALL && !view {
            return p.nodes[perf_statement(p, at)].kind == N_FOR;
        }
        at = n.next;
    }
    return false;
}

// The direct backend checks builtin assert in both profiles. Keep it
// in place. Reaching the loop proves its comparison succeeded. Only
// use the limited array's own cap and len on the same checked place.
// Both widen from Wasm32 into i64 before any arithmetic, so adding a
// nonnegative signed-32 literal or subtracting len cannot overflow.
fn perf_space_extent(
    p: const Program&,
    id: i64,
    target: i64,
    property: i64
) -> bool {
    return perf_builtin(p, id, property) &&
        p.nodes[id].type_id == TYPE_I64 &&
        perf_second(p, id) < 0 &&
        perf_same_place(p, target, p.nodes[id].first);
}

fn perf_space_relation(
    p: const Program&,
    target: i64,
    upper: i64,
    lower: i64
) -> i64 {
    // upper >= lower. The three forms are cap-len >= N,
    // cap >= len+N, and cap-N >= len.
    let flags = F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC |
        F_UNSIGNED | F_LINEAR_MOVE | F_FROM_END | F_TO_END;
    let a = p.nodes[upper];
    let b = p.nodes[lower];
    if a.type_id != TYPE_I64 || b.type_id != TYPE_I64 { return -1; }
    if a.kind == N_BINARY &&
        a.integer == T_MINUS &&
        (a.flags & flags) == (F_CHECKED | F_REACHABLE) &&
        perf_space_extent(p, a.left, target, 22) {
        if perf_space_extent(p, a.right, target, 21) {
            return perf_small_count(p, lower);
        }
        if perf_space_extent(p, lower, target, 21) {
            return perf_small_count(p, a.right);
        }
    }
    if b.kind == N_BINARY &&
        b.integer == T_PLUS &&
        (b.flags & flags) == (F_CHECKED | F_REACHABLE) &&
        perf_space_extent(p, upper, target, 22) {
        if perf_space_extent(p, b.left, target, 21) {
            return perf_small_count(p, b.right);
        }
        if perf_space_extent(p, b.right, target, 21) {
            return perf_small_count(p, b.left);
        }
    }
    return -1;
}

// A branch entry or successful assertion gives the actual truth value.
// Follow only boolean edges forced by that value. The other operand must
// be inert even if the short circuit would normally skip it. A mutating
// call after a successful capacity comparison would invalidate the fact.
fn perf_test_room(
    p: const Program&,
    condition: i64,
    target: i64,
    positive: bool
) -> i64 {
    var at = condition;
    var truth = positive;
    for _i in 8 {
        if at < 0 { return -1; }
        let test = p.nodes[at];
        if test.type_id != TYPE_BOOL ||
            test.left < 0 ||
            (test.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_UNSIGNED)) !=
            (F_CHECKED | F_REACHABLE) { return -1; }
        if test.kind == N_UNARY && test.integer == T_NOT {
            at = test.left;
            truth = !truth;
            continue;
        }
        if test.kind != N_BINARY || test.right < 0 { return -1; }
        var op = test.integer;
        if truth && op == T_ANDAND || !truth && op == T_OROR {
            if perf_quiet(p, test.left) { at = test.right; }
            else if perf_quiet(p, test.right) { at = test.left; }
            else { return -1; }
            continue;
        }
        if !truth {
            if op == T_LT { op = T_GTEQ; }
            else if op == T_GT { op = T_LTEQ; }
            else if op == T_LTEQ { op = T_GT; }
            else if op == T_GTEQ { op = T_LT; }
            else if op == T_NEQ { op = T_EQ; }
            else { return -1; }
        }
        var bound = -1;
        if op == T_GT || op == T_GTEQ || op == T_EQ {
            bound = perf_space_relation(p, target, test.left, test.right);
        }
        if op == T_LT || op == T_LTEQ || op == T_EQ && bound < 0 {
            bound = perf_space_relation(p, target, test.right, test.left);
        }
        if bound >= 0 && (op == T_LT || op == T_GT) { bound++; }
        return bound;
    }
    return -1;
}

// A preceding if is a guard only when its one arm cannot reach the
// next statement. Check the actual loop target, since a break out of a
// nested expression could resume right before the candidate.
fn perf_capacity_guard(p: const Program&, branch: Node) -> bool {
    if branch.right < 0 || branch.third >= 0 { return false; }
    let body = p.nodes[branch.right];
    if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { return false; }
    let jump = p.nodes[body.first];
    if jump.next >= 0 || (jump.flags & (F_SYNTHETIC | F_IMPLICIT_RETURN)) != 0 { return false; }
    if jump.kind == N_RETURN { return true; }
    if (jump.kind != N_BREAK && jump.kind != N_CONTINUE) ||
        jump.left >= 0 ||
        jump.symbol < 0 { return false; }
    let target = p.nodes[jump.symbol];
    return target.kind == N_WHILE || target.kind == N_FOR || target.kind == N_LOOP;
}

fn perf_room(
    p: const Program&,
    step: PerfStep,
    history: const PerfStep[:],
    target: i64,
    count: i64,
    view: i64
) -> PerfEvidence {
    let prev = step.previous;
    let dst = p.nodes[target];
    let none = PerfEvidence {};
    let kind = perf_receiver(p, target);
    if kind < 0 || !perf_place(p, target) || !perf_same_place(p, target, target) {
        return none;
    }
    // A preceding operation on a stable place can prove space on
    // either a local or a direct array reference. Use the actual field
    // declaration, not just its name or the outer record's type.
    let member = dst.kind == N_MEMBER;
    let base = if member { perf_unwrap(p, dst.left) } else { target };
    if base < 0 || p.nodes[base].kind != N_NAME || p.nodes[base].symbol < 0 { return none; }
    let variable = p.nodes[base];
    let s = p.symbols[variable.symbol];
    if s.node < 0 || s.type_id != variable.type_id || s.type_id < 0 { return none; }
    if member {
        if dst.symbol < 0 || dst.type_id != kind { return none; }
        let field = p.nodes[dst.symbol];
        if field.kind != N_FIELD ||
            field.type_id != kind ||
            (field.flags & (F_REFERENCE | F_PAD | F_REUSABLE)) != 0 { return none; }
    }
    let decl = p.nodes[s.node];
    if s.flags == S_PARAMETER {
        if decl.kind != N_PARAM ||
            p.types[s.type_id].kind != TY_REF ||
            (p.types[s.type_id].flags & (TF_CONST | TF_OPTIONAL | TF_LINEAR)) != 0 { return none; }
    } else if s.flags != S_MUTABLE ||
        decl.kind != N_VARIABLE ||
        (decl.flags & (F_VAR | F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE | F_MULTI)) != F_VAR {
        return none;
    }
    let declared = if member || s.flags == S_PARAMETER { -1 } else { s.node };
    let t = p.types[kind];
    let limited = perf_limited(p, kind);
    let reserved = perf_dynamic_limit(p, kind);
    if !limited && !reserved && !perf_plain_buffer(p, target) { return none; }
    var e = PerfEvidence {
        receiver: target,
        iterations: count,
        element_bytes: p.types[t.element].size
    };
    // perf_children queues a block in forward order. The unvisited
    // suffix ends at our predecessor. Verify the links and block at
    // each step, including when a tail loop has an implicit return.
    //
    // spent = pushes and appends minus successful pops since the
    // nearest length setter. Before seeing a setter, negative spent
    // proves free slots relative to an earlier live length. Once used
    // is known, only an independent capacity bound can prove room.
    var next = prev;
    var spent = 0;
    var used = -1;
    for i in 16 {
        // Stop at the block boundary. Only its own directly enclosing
        // condition can describe the state on entry, never another arm,
        // a preceding iteration or the state before an outer statement.
        let entry = next < 0;
        let at = if entry { step.enclosing } else { next };
        if entry {
            if at < 0 || p.nodes[at].kind != N_IF { return none; }
        } else {
            if i >= history.len { return none; }
            let prior = history[history.len - 1 - i];
            if prior.id != next || prior.parent != step.parent { return none; }
            next = prior.previous;
        }
        // A checked view of a simple place with literal endpoints
        // does not change the receiver. Its check remains before the
        // operation. Skip only this precise declaration.
        if at == view { continue; }
        let before = p.nodes[at];
        e.token = before.token;
        if declared == at {
            if before.right < 0 { return none; }
            let init = p.nodes[before.right];
            if init.kind != N_ARRAY || init.first >= 0 || init.right >= 0 { return none; }
            let cap = if limited && init.third < 0 { t.count } else {
                perf_reserved(p, declared, target)
            };
            if used < 0 { used = spent; }
            if used < 0 || cap - used < count { return none; }
            if init.third >= 0 {
                e.token = p.nodes[init.third].token;
            }
            e.room = cap - used;
            e.extend = used > 0;
            e.fact = if e.extend {
                "reserved capacity minus established length"
            }
            else if limited { "empty limited array" } else {
                "empty array with reserved capacity"
            };
            return e;
        }
        if (limited || reserved) && used < 0 && (before.kind == N_IF || perf_builtin(p, at, 3)) {
            var free = -1;
            if before.kind == N_IF {
                if before.left < 0 ||
                    (before.flags & (F_CHECKED | F_REACHABLE | F_SYNTHETIC | F_DISPATCH)) !=
                    (F_CHECKED | F_REACHABLE) { return none; }
                let positive = entry && before.right == step.parent;
                if entry {
                    if !positive && before.third != step.parent { return none; }
                } else if !perf_capacity_guard(p, before) { return none; }
                free = perf_test_room(p, before.left, target, positive);
                e.token = p.nodes[before.left].token;
                e.fact = if i == 0 { "branch proves free capacity" } else {
                    "branch proves free capacity after checked length changes"
                };
            } else {
                if perf_second(p, at) >= 0 { return none; }
                free = perf_test_room(p, before.first, target, true);
                e.fact = if i == 0 { "asserted free capacity" } else {
                    "asserted free capacity after checked length changes"
                };
            }
            let room = free - spent;
            if free < 0 ||
                free > 2147483647 ||
                room < count ||
                room > 2147483647 ||
                limited &&
                (free > t.count || room > t.count) { return none; }
            e.room = room;
            // This establishes free slots, never an empty prefix.
            e.extend = true;
            return e;
        }
        if before.kind != N_CALL || !perf_same_place(p, target, before.first) { return none; }
        let arg = perf_second(p, at);
        let clear = perf_builtin(p, at, 29);
        if clear || perf_builtin(p, at, 28) {
            let size = if clear { 0 } else { perf_small_count(p, arg) };
            if size < 0 ||
                clear &&
                arg >= 0 ||
                !clear &&
                p.nodes[arg].next >= 0 &&
                !perf_scalar(p, p.nodes[arg].next) {
                return none;
            }
            if used < 0 {
                used = size + spent;
                if used < 0 || used > 2147483647 { return none; }
            }
            // A completed resize witnesses its requested length even
            // if a later resize or clear rewound the write cursor.
            let cap = if limited { t.count } else { size };
            if cap - used >= count {
                e.room = cap - used;
                e.extend = used > 0;
                e.fact = if limited && used == 0 { "empty limited array" }
                else if limited {
                    "reserved capacity minus established length"
                }
                else if used == 0 {
                    "previous live length before clear"
                }
                else {
                    "previous live length minus established length"
                };
                return e;
            }
            continue;
        }
        let delta = perf_size_change(p, at, arg, t.element);
        if delta < -2147483647 { return none; }
        if used >= 0 { continue; }
        // Each magnitude is bounded, and the walk has at most 16
        // terms. Never advertise more than a signed Wasm32 extent.
        spent += delta;
        if spent < -2147483647 || spent > 2147483647 { return none; }
        if spent <= -count {
            e.fact = if i == 0 { "released buffer space" } else {
                "net space released by checked buffer operations"
            };
            e.room = -spent;
            e.extend = true;
            return e;
        }
    }
    return none;
}

// A checked by-value integer has no reads from the receiver. Its name
// must designate a parameter or an immutable local, never the loop
// counter. Keep any initializer, including its effects, before the loop.
fn perf_saved_fill(p: const Program&, arg: i64) -> bool {
    if arg < 0 { return false; }
    let n = p.nodes[arg];
    if n.kind != N_NAME ||
        n.token < 0 ||
        p.tokens[n.token].kind != T_IDENT ||
        n.type_id < TYPE_I8 ||
        n.type_id > TYPE_U64 ||
        (n.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_REFERENCE |
            F_LINEAR_MOVE | F_REFERENCE_CONTEXT | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) ||
        !perf_scalar(p, arg) { return false; }
    let s = p.symbols[n.symbol];
    if s.owner < 0 { return false; }
    let decl = p.nodes[s.node];
    if s.flags == S_PARAMETER { return decl.kind == N_PARAM; }
    return decl.kind == N_VARIABLE &&
        decl.symbol == n.symbol &&
        decl.right >= 0 &&
        decl.first < 0 &&
        (decl.flags & (F_MULTI | F_VAR | F_CONST | F_REFERENCE | F_LINEAR_MOVE |
            F_SYNTHETIC | F_REUSABLE)) == 0;
}

// Only literal counts, decoded string payloads and plain fixed arrays.
// Unknown calls, mutable size expressions, and potentially effectful
// push arguments are barriers, even when the expected net change is zero.
fn perf_size_change(p: const Program&, at: i64, arg: i64, elem: i64) -> i64 {
    let unknown = -2147483648;
    if perf_builtin(p, at, 26) && arg < 0 { return -1; }
    if arg < 0 || p.nodes[arg].next >= 0 { return unknown; }
    let item = p.nodes[arg];
    if perf_builtin(p, at, 27) {
        let n = perf_small_count(p, arg);
        return if n < 0 { unknown } else { -n };
    }
    if perf_builtin(p, at, 24) &&
        item.type_id == elem &&
        (item.kind == N_INTEGER || perf_saved_fill(p, arg)) { return 1; }
    if perf_builtin(p, at, 25) {
        if item.kind == N_STRING && elem == TYPE_U8 && item.token >= 0 {
            let text = p.tokens[item.token];
            if text.kind == T_STRLIT && text.text_len >= 0 {
                return text.text_len;
            }
        }
        if perf_fixed_source(p, item, elem) {
            let n = p.types[item.type_id].count;
            if n >= 0 && n <= 2147483647 { return n; }
        }
    }
    return unknown;
}

// The public fix keeps both gaps inside the braces, including CRLF.
// Only discard a flat, comment-free header and one flat method call.
// The caller has checked the exact header and argument syntax.
fn perf_simple_push(
    p: const Program&,
    loop_node: Node,
    open: i64,
    call: Node,
    end: i64
) -> bool {
    let start = loop_node.token;
    let push = call.token;
    if start < 0 ||
        open < start + 4 ||
        push < open + 3 ||
        end < push + 5 ||
        end >= p.tokens.len ||
        p.tokens[start].kind != T_FOR ||
        p.tokens[start + 1].kind != T_IDENT ||
        p.tokens[start + 2].kind != T_IN ||
        p.tokens[open].kind != T_LCURLY ||
        p.tokens[push - 1].kind != T_DOT ||
        !token_is(p, push, "push") ||
        p.tokens[push + 1].kind != T_LPAREN ||
        p.tokens[end - 2].kind != T_RPAREN ||
        p.tokens[end - 1].kind != T_SEMI ||
        p.tokens[end].kind != T_RCURLY ||
        (end + 1 < p.tokens.len && p.tokens[end + 1].kind == T_SEMI) ||
        !perf_flat_tokens(p, start, open) ||
        !perf_layout_gap(p, open) ||
        !perf_flat_tokens(p, open + 1, end - 1) ||
        !perf_layout_gap(p, end - 1) {
        return false;
    }
    let dst = perf_label(p, call.first, p.tokens[open].source);
    return dst.len > 0 && dst == p.text[p.tokens[open + 1].start..p.tokens[push - 2].end];
}

fn perf_fixed_source(p: const Program&, seq: Node, elem: i64) -> bool {
    if seq.kind != N_NAME || seq.symbol < 0 || seq.type_id < 0 { return false; }
    let s = p.symbols[seq.symbol];
    let ty = p.types[seq.type_id];
    if s.type_id != seq.type_id ||
        s.node < 0 ||
        ty.kind != TY_ARRAY ||
        ty.array_kind != A_FIXED ||
        ty.storage != 0 ||
        ty.holds_linear ||
        ty.element != elem { return false; }
    if s.flags == S_PARAMETER { return true; }
    let d = p.nodes[s.node];
    if (s.flags & ~S_MUTABLE) != 0 ||
        d.kind != N_VARIABLE ||
        d.symbol != seq.symbol ||
        d.first >= 0 ||
        d.right < 0 ||
        (d.flags & (F_REFERENCE | F_LINEAR_MOVE |
            F_REUSABLE | F_MULTI | F_SYNTHETIC)) != 0 { return false; }
    let init = p.nodes[d.right];
    return init.kind == N_ARRAY || init.kind == N_FILL;
}

// A named const slice with both endpoints fixed by its initializer
// already paid for its bounds check. Do not construct or reevaluate a
// slice in the edit. The descriptor must be unchanged and the two
// storage regions independent, checked separately by perf_growth_paths.
fn perf_copy_extent(p: const Program&, seq: Node, elem: i64) -> i64 {
    if perf_fixed_source(p, seq, elem) {
        return p.types[seq.type_id].count;
    }
    if seq.kind != N_NAME || seq.symbol < 0 || seq.type_id < 0 { return -1; }
    let s = p.symbols[seq.symbol];
    let ty = p.types[seq.type_id];
    if s.flags != 0 ||
        s.node < 0 ||
        s.type_id != seq.type_id ||
        ty.kind != TY_SLICE ||
        ty.flags != TF_CONST ||
        ty.element != elem ||
        ty.storage != 0 ||
        ty.length_storage >= 0 ||
        ty.holds_linear { return -1; }
    let d = p.nodes[s.node];
    if d.kind != N_VARIABLE ||
        d.symbol != seq.symbol ||
        d.first >= 0 ||
        d.right < 0 ||
        (d.flags & (F_VAR | F_CONST | F_MULTI | F_SYNTHETIC | F_REFERENCE |
            F_REUSABLE | F_LINEAR_MOVE | F_DISPATCH)) != 0 { return -1; }
    let cut = p.nodes[d.right];
    if cut.kind != N_SLICE ||
        cut.next >= 0 ||
        cut.left < 0 ||
        cut.third < 0 ||
        cut.type_id < 0 ||
        (cut.flags & (F_CHECKED | F_REACHABLE | F_FROM_END | F_TO_END | F_INCLUSIVE |
            F_REFERENCE | F_LINEAR_MOVE | F_DISPATCH | F_SYNTHETIC | F_REUSABLE)) !=
        (F_CHECKED | F_REACHABLE) ||
        !perf_place(p, cut.left) { return -1; }
    let base = perf_receiver(p, cut.left);
    if base < 0 { return -1; }
    let t = p.types[base];
    if t.kind != TY_ARRAY &&
        t.kind != TY_SLICE ||
        t.element != elem ||
        t.storage != 0 ||
        t.holds_linear ||
        (t.flags & ~TF_CONST) != 0 { return -1; }
    let lo = if cut.right < 0 { 0 } else { perf_small_count(p, cut.right) };
    let hi = perf_small_count(p, cut.third);
    if lo < 0 || hi < lo { return -1; }
    return hi - lo;
}

// Match exactly the counted form of an element loop. The direct
// backend's cg_bulk_loop handles assignments, not a call to push.
// Restrict the replacement to a complete, fixed-length input.
// The bound is either its literal count or that same binding's length.
// No evaluation, check, conversion, or effect may be dropped.
fn perf_indexed_source(
    p: const Program&,
    n: Node,
    read: Node,
    open: i64,
    push: i64,
    elem: i64,
    width: i64&
) -> i64 {
    if n.token < 0 ||
        open >= p.tokens.len ||
        push < 0 ||
        push + 8 >= p.tokens.len ||
        read.left < 0 ||
        read.right < 0 ||
        read.third >= 0 ||
        read.token != push + 3 ||
        (read.flags & (F_FROM_END | F_TO_END | F_DISPATCH | F_REFERENCE_CONTEXT |
            F_LINEAR_MOVE | F_SYNTHETIC)) != 0 { return -1; }
    let input = p.nodes[read.left];
    let index = p.nodes[read.right];
    width = perf_copy_extent(p, input, elem);
    if width < 0 ||
        input.token != push + 2 ||
        !perf_binding(p, read.right, p.nodes[n.first].symbol) ||
        index.type_id != TYPE_I64 ||
        index.token != push + 4 ||
        p.tokens[input.token].kind != T_IDENT ||
        p.tokens[read.token].kind != T_LBRACKET ||
        p.tokens[index.token].kind != T_IDENT ||
        p.tokens[push + 5].kind != T_RBRACKET { return -1; }
    var start = n.token + 3;
    var limit = n.left;
    let seq = p.nodes[limit];
    if seq.kind == N_RANGE {
        if seq.right < 0 ||
            perf_small_count(p, seq.left) != 0 ||
            (seq.flags & (F_INCLUSIVE | F_UNSIGNED | F_FROM_END | F_TO_END | F_DISPATCH)) != 0 ||
            start + 2 >= open ||
            p.nodes[seq.left].token != start ||
            p.tokens[start].kind != T_INTLIT ||
            p.tokens[start + 1].kind != T_DOTDOT { return -1; }
        start += 2;
        limit = seq.right;
    }
    let bound = p.nodes[limit];
    if bound.type_id != TYPE_I64 { return -1; }
    if perf_builtin(p, limit, 21) {
        if start + 3 != open ||
            bound.token != start + 2 ||
            !perf_binding(p, bound.first, input.symbol) ||
            p.nodes[bound.first].token != start ||
            p.nodes[bound.first].next >= 0 ||
            p.tokens[start].kind != T_IDENT ||
            p.tokens[start + 1].kind != T_DOT ||
            !token_is(p, start + 2, "len") { return -1; }
    } else if start + 1 != open ||
        bound.token != start ||
        p.tokens[start].kind != T_INTLIT ||
        perf_small_count(p, limit) != width { return -1; }
    return read.left;
}

// A literal half-open range has exactly end - start visits. Keep
// both endpoints nonnegative and small. Flatten no hidden expressions.
fn perf_fill_range(p: const Program&, n: Node, open: i64) -> bool {
    let seq = p.nodes[n.left];
    let start = n.token + 3;
    return seq.kind == N_RANGE &&
        (seq.flags & (F_INCLUSIVE | F_UNSIGNED | F_FROM_END | F_TO_END |
            F_DISPATCH | F_REFERENCE | F_SYNTHETIC)) == 0 &&
        open == start + 3 &&
        start >= 0 &&
        open < p.tokens.len &&
        perf_small_count(p, seq.left) >= 0 &&
        perf_small_count(p, seq.right) >= 0 &&
        p.nodes[seq.left].token == start &&
        p.nodes[seq.right].token == start + 2 &&
        p.tokens[start].kind == T_INTLIT &&
        p.tokens[start + 1].kind == T_DOTDOT &&
        p.tokens[start + 2].kind == T_INTLIT;
}

fn perf_bounded(
    p: const Program&,
    step: PerfStep,
    history: const PerfStep[:],
    rows: LintRow[>..]&
) -> bool {
    let n = p.nodes[step.id];
    if n.kind != N_FOR ||
        n.first < 0 ||
        n.left < 0 ||
        n.right < 0 ||
        p.nodes[n.first].next >= 0 ||
        (n.flags & (F_REFERENCE | F_DIVERGES)) != 0 { return false; }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.right >= 0 ||
        !perf_builtin(p, body.first, 24) { return false; }
    let op = p.nodes[body.first];
    let arg = perf_second(p, body.first);
    if op.next >= 0 || arg < 0 || p.nodes[arg].next >= 0 { return false; }
    let ty = perf_receiver(p, op.first);
    if ty < 0 || (!perf_limited(p, ty) && !perf_dynamic_limit(p, ty) && !perf_grow(p, ty)) {
        return false;
    }
    let elem = p.types[ty].element;
    let value = p.nodes[arg];
    let seq = p.nodes[n.left];
    if value.type_id != elem || elem < TYPE_I8 || elem > TYPE_U64 { return false; }
    let indexed = value.kind == N_INDEX;
    let range = !indexed && perf_fill_range(p, n, body.token);
    var source: i64 = n.left;
    var count = if seq.kind == N_NAME {
        perf_copy_extent(p, seq, elem)
    } else { perf_iterations(p, source) };
    if indexed {
        source = perf_indexed_source(p, n, value, body.token, op.token, elem, count);
        if source < 0 { return false; }
    } else if value.token != op.token + 2 ||
        !range &&
        (seq.token != n.token + 3 || body.token != n.token + 4) { return false; }
    let end = op.token + (if indexed { 8 } else { 5 });
    if count < 8 || count > 2147483647 ||
        !perf_simple_push(p, n, body.token, op, end) { return false; }
    let input = p.nodes[source];
    let window = input.kind == N_NAME &&
        input.type_id >= 0 &&
        p.types[input.type_id].kind == TY_SLICE;
    let view = if window { p.symbols[input.symbol].node } else { -1 };
    var e = perf_room(p, step, history, op.first, count, view);
    if e.token < 0 { return false; }
    let named = perf_saved_fill(p, arg);
    if (range ||
        seq.kind == N_INTEGER &&
        seq.type_id == TYPE_I64 &&
        p.tokens[seq.token].kind == T_INTLIT) &&
        (named || value.kind == N_INTEGER && p.tokens[value.token].kind == T_INTLIT) {
        if named { e.input = arg; }
        perf_note(
            p,
            rows,
            n.token,
            "bounded-fill",
            if named {
                "Each push publishes length after writing the same saved integer. The entire fill fits. Resize once using that value."
            } else {
                "Every push writes the same integer literal and publishes length. Space for the full loop is proven. Resize with that fill to publish one final length."
            },
            false,
            body.token,
            end,
            step.id
        );
    } else if indexed ||
        (seq.kind == N_NAME &&
            perf_binding(p, arg, p.nodes[n.first].symbol) &&
            p.tokens[value.token].kind == T_IDENT &&
            p.tokens[seq.token].kind == T_IDENT) {
        e.input = source;
        perf_note(
            p,
            rows,
            n.token,
            "bounded-append",
            if window {
                "This saved slice has a fixed length and fits in separate storage. Append it once to copy the same elements with one length update. The original slice bounds check stays in place."
            } else {
                "The entire fixed integer input fits in the separate destination buffer. One append uses a bulk copy and one length update instead of one push per element."
            },
            false,
            body.token,
            end,
            step.id
        );
    } else { return false; }
    rows[rows.len - 1].evidence = e;
    return true;
}

fn perf_bulk_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    let n = p.nodes[row.expression];
    let open = row.reuse;
    let op = p.nodes[p.nodes[n.right].first];
    let value = p.nodes[p.nodes[op.first].next];
    let end = op.token + (if value.kind == N_INDEX { 8 } else { 5 });
    let dst = perf_label(p, op.first, p.tokens[open].source);
    let fill = row.rule == "bounded-fill";
    let source = if fill { n.left } else { row.evidence.input };
    out.append(dst);
    out.append(if fill { ".resize(" } else { ".append(" });
    let gap = p.text[p.tokens[open].end..p.tokens[open + 1].start];
    if contains(gap, '\n') {
        out.append(gap);
    }
    if fill && row.evidence.extend {
        out.append(dst);
        out.append(".len + ");
    }
    if fill && p.nodes[source].kind == N_RANGE {
        format(out, row.evidence.iterations);
    } else {
        out.append(token_text(p, p.nodes[source].token));
    }
    if fill {
        out.append(", ");
        out.append(token_text(p, op.token + 2));
    }
    let closing_gap = p.text[p.tokens[end - 1].end..p.tokens[end].start];
    if contains(closing_gap, '\n') {
        out.append(closing_gap);
    }
    out.append(");");
}
