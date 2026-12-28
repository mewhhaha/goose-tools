// Identity of a const byte slice. The end -1 is the end of the original
// parameter, not the end of an arbitrary allocation. No interval from
// distinct parameters is equated, even if all current callers alias them.
import performance.facts;

struct PerfView {
    root: i64 = -1,
    low: i64 = 0,
    high: i64 = -1,
    // Optional identity of one saved return value. Two invocations
    // of the same helper are never the same snapshot.
    returned: i64 = -1,
}

fn perf_endpoint(p: const Program&, id: i64) -> i64 {
    if id < 0 { return -1; }
    let n = p.nodes[id];
    if n.kind != N_INTEGER ||
        n.type_id != TYPE_I64 ||
        (n.flags & (F_FROM_END | F_TO_END | F_UNSIGNED | F_SYNTHETIC)) != 0 ||
        n.integer < 0 ||
        n.integer > 2147483647 { return -1; }
    return n.integer;
}

// A conversion to a const slice copies the checked descriptor. Keep the
// immutable binding as a distinct snapshot: never equate two snapshots
// of a writable parameter just because they have the same spelling.
fn perf_snapshot(p: const Program&, id: i64, owner: i64) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    if n.type_id < 0 ||
        (n.flags & (F_CHECKED | F_REACHABLE | F_FROM_END |
            F_TO_END | F_INCLUSIVE | F_REFERENCE | F_LINEAR_MOVE | F_DISPATCH |
            F_SYNTHETIC | F_REUSABLE)) != (F_CHECKED | F_REACHABLE) { return false; }
    var base = id;
    if n.kind == N_SLICE {
        if n.left < 0 ||
            n.right >= 0 &&
            perf_endpoint(p, n.right) < 0 ||
            n.third >= 0 &&
            perf_endpoint(p, n.third) < 0 { return false; }
        base = n.left;
    }
    let index = perf_receiver(p, base);
    if index < 0 { return false; }
    let ty = p.types[index];
    if ty.element != TYPE_U8 ||
        ty.storage != 0 ||
        ty.holds_linear ||
        (ty.flags & ~TF_CONST) != 0 { return false; }
    if ty.kind == TY_SLICE {
        // A const parameter's interval is normalized by perf_view.
        if ty.flags != 0 || ty.length_storage >= 0 { return false; }
    } else if ty.kind != TY_ARRAY ||
        ty.length_storage >= 0 &&
        (ty.array_kind != A_LIMITED || ty.length_explicit) {
        return false;
    }
    // A snapshot of a checked array (including a raw record field)
    // has its own identity. Do not equate it with a later conversion
    // of that array: a resize could have changed the descriptor.
    var cursor = perf_unwrap(p, base);
    for _i in 8 {
        if cursor < 0 { return false; }
        let arg = p.nodes[cursor];
        if (arg.flags & (F_DISPATCH | F_LINEAR_MOVE | F_REUSABLE | F_SYNTHETIC)) != 0 {
            return false;
        }
        if arg.kind == N_MEMBER &&
            arg.symbol >= 0 &&
            p.nodes[arg.symbol].kind == N_FIELD &&
            (p.nodes[arg.symbol].flags & (F_REFERENCE | F_PAD | F_REUSABLE)) == 0 {
            cursor = perf_unwrap(p, arg.left);
            continue;
        }
        if arg.kind != N_NAME || arg.symbol < 0 { return false; }
        let s = p.symbols[arg.symbol];
        return s.owner == owner &&
            s.node >= 0 &&
            s.type_id == arg.type_id &&
            (s.flags == S_PARAMETER ||
                (s.flags & ~S_MUTABLE) == 0 &&
                p.nodes[s.node].kind == N_VARIABLE);
    }
    return false;
}

// Walk outwards. A missing high endpoint follows the end of the
// enclosing descriptor. A known high can only narrow that endpoint.
// Never promote call-site estimates or overflowing sums into offsets.
fn perf_compose_view(r: PerfView&, low: i64, high: i64) -> bool {
    if low < 0 ||
        low > 2147483647 ||
        r.low > 2147483647 - low ||
        r.high > 2147483647 - low { return false; }
    if high >= 0 && (high < low || r.low > high - low || r.high > high - low) {
        return false;
    }
    r.low += low;
    r.high = if r.high < 0 { high } else { low + r.high };
    return true;
}

// Only an immutable descriptor already materialized in a single
// binding. This is a candidate, not an alias or effect proof. A call
// itself must never qualify as a quiet statement between the queries.
fn perf_returned_binding(p: const Program&, arg: i64, owner: i64) -> i64 {
    if arg < 0 { return -1; }
    let n = p.nodes[arg];
    if n.kind != N_NAME ||
        n.symbol < 0 ||
        n.type_id < 0 ||
        (n.flags & (F_CHECKED | F_REACHABLE | F_REFERENCE | F_LINEAR_MOVE |
            F_REUSABLE | F_DISPATCH | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) { return -1; }
    let s = p.symbols[n.symbol];
    if s.owner != owner || s.node < 0 || s.type_id != n.type_id || s.flags != 0 { return -1; }
    let t = p.types[s.type_id];
    if t.kind != TY_SLICE ||
        t.flags != TF_CONST ||
        t.element != TYPE_U8 ||
        t.storage != 0 ||
        t.length_storage >= 0 ||
        t.holds_linear { return -1; }
    let d = p.nodes[s.node];
    if d.kind != N_VARIABLE ||
        d.symbol != n.symbol ||
        d.first >= 0 ||
        (d.flags & (F_CHECKED | F_VAR | F_CONST | F_MULTI | F_SYNTHETIC |
            F_REFERENCE | F_REUSABLE | F_LINEAR_MOVE | F_DISPATCH)) != F_CHECKED ||
        !perf_call(p, d.right) ||
        p.nodes[d.right].type_id != n.type_id ||
        p.nodes[d.right].next >= 0 { return -1; }
    return d.right;
}

// Follow *values*, not textual names. Compose each checked half-open
// interval with its parent. All declarations and their bounds checks stay
// in place, including the ones that could trap before the second query.
fn perf_view(
    p: const Program&,
    id: i64,
    owner: i64,
    returns: bool = false
) -> PerfView {
    let none = PerfView {};
    var r = PerfView {};
    var cursor = id;
    for _i in 24 {
        if cursor < 0 { return none; }
        let n = p.nodes[cursor];
        if n.type_id < 0 ||
            (n.flags & (F_CHECKED | F_REACHABLE | F_FROM_END | F_TO_END | F_INCLUSIVE |
                F_REFERENCE | F_LINEAR_MOVE | F_DISPATCH | F_SYNTHETIC | F_REUSABLE)) !=
            (F_CHECKED | F_REACHABLE) { return none; }
        let ty = p.types[n.type_id];
        if ty.kind != TY_SLICE ||
            ty.flags != TF_CONST ||
            ty.element != TYPE_U8 ||
            ty.storage != 0 ||
            ty.holds_linear ||
            ty.length_storage >= 0 { return none; }
        if n.kind == N_NAME && n.symbol >= 0 {
            let s = p.symbols[n.symbol];
            if s.owner != owner || s.type_id != n.type_id || s.node < 0 { return none; }
            if s.flags == S_PARAMETER {
                r.root = n.symbol;
                return r;
            }
            let d = p.nodes[s.node];
            if s.flags != 0 ||
                d.kind != N_VARIABLE ||
                d.symbol != n.symbol ||
                (d.flags & (F_VAR | F_CONST | F_MULTI | F_SYNTHETIC | F_REFERENCE |
                    F_REUSABLE | F_LINEAR_MOVE | F_DISPATCH)) != 0 ||
                d.first >= 0 ||
                d.right < 0 ||
                p.nodes[d.right].next >= 0 { return none; }
            if returns && perf_call(p, d.right) {
                r.returned = perf_returned_binding(p, cursor, owner);
                if r.returned < 0 { return none; }
                r.root = n.symbol;
                return r;
            }
            if perf_snapshot(p, d.right, owner) {
                r.root = n.symbol;
                return r;
            }
            if p.nodes[d.right].type_id != n.type_id { return none; }
            cursor = d.right;
            continue;
        }
        if n.kind != N_SLICE || n.left < 0 || p.nodes[n.left].type_id != n.type_id { return none; }
        let low = if n.right < 0 { 0 } else { perf_endpoint(p, n.right) };
        var high = -1;
        if n.third >= 0 {
            if perf_builtin(p, n.third, 21) {
                if p.nodes[n.left].kind != N_NAME ||
                    !perf_same_place(p, n.left, p.nodes[n.third].first) { return none; }
            } else {
                high = perf_endpoint(p, n.third);
                if high < 0 { return none; }
            }
        }
        if !perf_compose_view(r, low, high) { return none; }
        cursor = n.left;
    }
    return none;
}

fn perf_same_input(
    p: const Program&,
    left: i64,
    right: i64,
    returns: bool = false
) -> bool {
    if left < 0 || right < 0 { return false; }
    let a = p.nodes[left];
    let b = p.nodes[right];
    if a.symbol < 0 || b.symbol < 0 || a.type_id != b.type_id { return false; }
    if a.symbol == b.symbol { return true; }
    let owner = p.symbols[a.symbol].owner;
    let x = perf_view(p, left, owner, returns);
    let y = perf_view(p, right, owner, returns);
    return x.root >= 0 && x.root == y.root && x.low == y.low && x.high == y.high;
}

// Every candidate displacement is stride * k, in [0, upper].
// For a mask, k may use only bits set in the mask.
struct PerfOffsets {
    upper: i64 = -1,
    stride: i64 = 1,
    mask: i64 = -1,
}

// Inclusive upper bound for a checked integer displacement. Goose %
// is Euclidean, even for negative i64 (cg_numeric_const_divmod and
// cg_numeric), unlike std.rem. AND with a nonnegative literal is also
// nonnegative. Only recognize an inert name, optionally scaling the
// bounded result by a positive literal. Both factors fit signed 32 bits.
fn perf_index_offsets(p: const Program&, id: i64) -> PerfOffsets {
    let unknown = PerfOffsets {};
    if id < 0 { return unknown; }
    var n = p.nodes[id];
    let flags = F_CHECKED | F_DISPATCH | F_SYNTHETIC | F_FROM_END |
        F_TO_END | F_LINEAR_MOVE | F_REFERENCE | F_UNSIGNED;
    var stride = 1;
    if n.kind == N_BINARY && n.integer == T_MUL {
        if n.left < 0 || n.right < 0 || n.type_id != TYPE_I64 ||
            (n.flags & flags) != F_CHECKED { return unknown; }
        stride = perf_endpoint(p, n.right);
        if stride >= 0 {
            n = p.nodes[n.left];
        } else {
            stride = perf_endpoint(p, n.left);
            n = p.nodes[n.right];
        }
        if stride < 1 { return unknown; }
    }
    if n.kind != N_BINARY ||
        (n.integer != T_BITAND && n.integer != T_MOD) ||
        n.left < 0 ||
        n.right < 0 ||
        n.type_id != TYPE_I64 ||
        (n.flags & flags) != F_CHECKED { return unknown; }
    let v = p.nodes[n.left];
    if v.kind != N_NAME ||
        v.type_id != TYPE_I64 ||
        v.symbol < 0 ||
        (v.flags & flags) != F_CHECKED { return unknown; }
    let s = p.symbols[v.symbol];
    if s.type_id != TYPE_I64 || (s.flags != 0 && s.flags != S_PARAMETER) { return unknown; }
    let limit = perf_endpoint(p, n.right);
    if limit < 0 || (p.nodes[n.right].flags & flags) != F_CHECKED { return unknown; }
    if n.integer == T_MOD {
        if limit == 0 { return unknown; }
        return PerfOffsets { upper: (limit - 1) * stride, stride: stride };
    }
    return PerfOffsets { upper: limit * stride, stride: stride, mask: limit };
}

// A row and a lane can each be bounded independently. Allow one
// nonnegative constant before or between them in the same expression.
// A trailing constant is peeled by the ordinary index walk. Nothing
// except checked literal arithmetic may surround the two terms.
fn perf_index_pair(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    let mask = F_CHECKED | F_DISPATCH | F_SYNTHETIC | F_FROM_END |
        F_TO_END | F_LINEAR_MOVE | F_REFERENCE | F_UNSIGNED;
    if n.kind != N_BINARY ||
        n.integer != T_PLUS ||
        n.type_id != TYPE_I64 ||
        n.left < 0 ||
        n.right < 0 ||
        (n.flags & mask) != F_CHECKED ||
        perf_index_offsets(p, n.right).upper < 0 { return false; }
    let left = p.nodes[n.left];
    if left.kind != N_BINARY || left.integer != T_PLUS {
        return perf_index_offsets(p, n.left).upper >= 0;
    }
    if left.type_id != TYPE_I64 || (left.flags & mask) != F_CHECKED { return false; }
    return perf_endpoint(p, left.left) >= 0 &&
        perf_index_offsets(p, left.right).upper >= 0 ||
        perf_endpoint(p, left.right) >= 0 &&
        perf_index_offsets(p, left.left).upper >= 0;
}

// Only an inert index can enter the gap. Resolution below must still
// prove its complete interval without relying on current caller values.
fn perf_plain_index(p: const Program&, id: i64, helper: bool = false) -> bool {
    if id < 0 { return false; }
    if perf_endpoint(p, id) >= 0 { return true; }
    let n = p.nodes[id];
    let mask = F_CHECKED | F_DISPATCH | F_SYNTHETIC | F_FROM_END |
        F_TO_END | F_LINEAR_MOVE | F_REFERENCE | F_UNSIGNED;
    if n.type_id != TYPE_I64 || (n.flags & mask) != F_CHECKED { return false; }
    var name = id;
    if n.kind == N_BINARY && n.integer == T_PLUS {
        if perf_endpoint(p, n.right) >= 0 { name = n.left; }
        else if perf_endpoint(p, n.left) >= 0 { name = n.right; }
    }
    if name < 0 { return false; }
    if perf_index_offsets(p, name).upper >= 0 || perf_index_pair(p, name) { return true; }
    let v = p.nodes[name];
    return v.kind == N_NAME &&
        v.type_id == TYPE_I64 &&
        v.symbol >= 0 &&
        p.symbols[v.symbol].type_id == TYPE_I64 &&
        (p.symbols[v.symbol].flags == 0 || helper && p.symbols[v.symbol].flags == S_PARAMETER) &&
        (v.flags & mask) == F_CHECKED;
}

// Keep a single statement slot in the binding window for a plain byte
// assignment. Its allocation and byte range must still be checked in
// perf_gap_clear before any diagnosis or replacement is permitted.
fn perf_plain_store(p: const Program&, id: i64, helper: bool = false) -> bool {
    if id < 0 { return false; }
    let n = p.nodes[id];
    let mask = F_CHECKED | F_REACHABLE | F_FROM_END | F_TO_END | F_REFERENCE |
        F_LINEAR_MOVE | F_DISPATCH | F_SYNTHETIC | F_REUSABLE;
    let ok = F_CHECKED | F_REACHABLE;
    if n.kind != N_ASSIGN ||
        n.integer != T_ASSIGN ||
        (n.flags & mask) != ok ||
        n.left < 0 ||
        n.right < 0 ||
        p.nodes[n.right].next >= 0 ||
        p.nodes[n.right].type_id != TYPE_U8 ||
        !perf_scalar(p, n.right) { return false; }
    let dst = p.nodes[n.left];
    if dst.kind != N_INDEX ||
        dst.type_id != TYPE_U8 ||
        dst.left < 0 ||
        dst.right < 0 ||
        (dst.flags & mask) != ok ||
        !perf_plain_index(p, dst.right, helper) { return false; }
    let place = perf_unwrap(p, dst.left);
    if place < 0 { return false; }
    let base = p.nodes[place];
    let index = perf_receiver(p, place);
    if index < 0 || base.symbol < 0 || (base.flags & mask) != ok || !perf_place(p, dst.left) {
        return false;
    }
    let ty = p.types[index];
    return (ty.kind == TY_ARRAY ||
        ty.kind == TY_SLICE &&
        base.kind == N_NAME &&
        (p.symbols[base.symbol].flags & S_MUTABLE) == 0) &&
        ty.element == TYPE_U8 &&
        ty.flags == 0 &&
        ty.storage == 0;
}

// Check the complete statement list and all arguments, including
// unused ones. A frame either consists entirely of plain stores or
// delegates in a single statement. The next frame is checked below.
fn perf_store_frame(p: const Program&, id: i64, owner: i64) -> i64 {
    if !perf_call(p, id) { return -1; }
    let call = p.nodes[id];
    let callee = p.symbols[call.symbol];
    if call.type_id != TYPE_VOID ||
        call.left < 0 ||
        p.nodes[call.left].kind != N_NAME ||
        p.nodes[call.left].symbol != call.symbol ||
        callee.flags != S_FUNCTION ||
        callee.node < 0 { return -1; }
    let f = p.nodes[callee.node];
    let reject = F_EXPORT | F_EXTERN | F_CAPTURE | F_GENERIC | F_SYNTHETIC | F_DEFAULT |
        F_THREAD | F_TRUSTED | F_CHECKFREE | F_CORO | F_NONLOCAL | F_RECURSIVE;
    if f.kind != N_FUNCTION ||
        f.symbol != call.symbol ||
        node_origin(p, callee.node) >= 0 ||
        f.right < 0 ||
        (f.flags & (F_CHECKED | F_REACHABLE | reject)) != (F_CHECKED | F_REACHABLE) { return -1; }
    var a = call.first;
    var param = f.first;
    for slot in 4 {
        if a < 0 || param < 0 { break; }
        let formal = p.nodes[param];
        let n = p.nodes[a];
        if formal.kind != N_PARAM ||
            formal.right >= 0 ||
            formal.symbol < 0 ||
            n.type_id < 0 ||
            (n.flags & (F_DEFAULT | F_REFERENCE | F_LINEAR_MOVE | F_DISPATCH | F_SYNTHETIC)) != 0 { return -1; }
        let s = p.symbols[formal.symbol];
        if s.flags != S_PARAMETER ||
            s.slot != slot ||
            s.owner != callee.node ||
            s.type_id != n.type_id { return -1; }
        if n.type_id == TYPE_U8 {
            if !perf_scalar(p, a) { return -1; }
        } else if n.type_id == TYPE_I64 {
            // A plain i64 formal may have no bound here. Its use
            // inside the helper still needs a complete interval.
            if !perf_plain_index(p, a, n.kind == N_NAME) { return -1; }
        } else if p.types[n.type_id].kind != TY_SLICE ||
            !perf_snapshot(p, a, owner) { return -1; }
        a = n.next;
        param = formal.next;
    }
    if a >= 0 || param >= 0 { return -1; }
    let body = p.nodes[f.right];
    if body.kind != N_BLOCK || body.right >= 0 || body.first < 0 { return -1; }
    var at = body.first;
    if p.nodes[at].kind == N_CALL && p.nodes[at].next < 0 { return at; }
    for _i in 4 {
        if !perf_plain_store(p, at, true) { return -1; }
        let index = p.nodes[p.nodes[at].left];
        let base = p.nodes[index.left];
        if base.kind != N_NAME ||
            base.symbol < 0 ||
            p.symbols[base.symbol].flags != S_PARAMETER ||
            p.symbols[base.symbol].owner != callee.node { return -1; }
        at = p.nodes[at].next;
        if at < 0 { return body.first; }
    }
    return -1;
}

// Keep the actual argument at each call. Checking the leaf alone can
// miss a different destination, a shifted slice or an unused argument
// with effects in a forwarding frame. No branch or second statement
// can accompany a delegation.
fn perf_store_helper(
    p: const Program&,
    id: i64,
    owner: i64,
    path: PerfPath&
) -> i64 {
    var call = id;
    var frame = owner;
    for _i in 4 {
        let first = perf_store_frame(p, call, frame);
        if first < 0 || path.count >= path.calls.len { return -1; }
        path.calls[path.count] = call;
        path.count++;
        if p.nodes[first].kind != N_CALL { return first; }
        frame = p.symbols[p.nodes[call].symbol].node;
        call = first;
    }
    return -1;
}
