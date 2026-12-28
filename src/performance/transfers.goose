// A copied view can outlive the name used to construct it. Trace it
// into the next checked value. Never treat a transfer as a last use.
import performance.context;
import performance.views;

fn perf_fixed_holder(ty: const Type&) -> bool {
    return ty.storage == 0 &&
        !ty.holds_linear &&
        (ty.kind == TY_STRUCT || ty.kind == TY_ARRAY && ty.array_kind == A_FIXED);
}

fn perf_slice_formal(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    arg: i64,
    writable: bool,
    fuel: i64&
) -> i64 {
    let formal = perf_value_formal(p, id, arg, fuel);
    if formal < 0 || x.changed[formal] { return -1; }
    let s = p.symbols[formal];
    if s.flags != S_PARAMETER ||
        s.owner < 0 ||
        s.type_id < 0 ||
        !x.links[s.owner].no_mutation { return -1; }
    let fn_node = p.nodes[s.owner];
    let ty = p.types[s.type_id];
    if ty.kind != TY_SLICE ||
        (ty.flags != TF_CONST && (!writable || ty.flags != 0)) ||
        ty.element < TYPE_BOOL ||
        ty.element > TYPE_F64 ||
        ty.storage != 0 ||
        ty.length_storage >= 0 ||
        (fn_node.flags & (F_NONLOCAL | F_THREAD | F_SYNTHETIC | F_DIVERGES)) != 0 {
        return -1;
    }
    return formal;
}

// A returned subview can take up to two explicit i64 bounds. Resolve
// each one at this call, by symbol. A wrapper may swap them or pass
// the same bound twice. A different invocation has its own values.
struct PerfViewBounds {
    formals: i64[2] = [-1; 2],
    values: i64[2] = [-1; 2],
}

fn perf_view_bound(p: const Program&, env: PerfViewBounds, id: i64) -> i64 {
    if id < 0 { return -1; }
    let n = p.nodes[id];
    if n.kind == N_INTEGER { return perf_endpoint(p, id); }
    if n.kind != N_NAME ||
        n.symbol < 0 ||
        n.type_id != TYPE_I64 ||
        (n.flags & (F_CHECKED | F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE |
            F_REUSABLE | F_FROM_END | F_TO_END | F_DEFAULT | F_SYNTHETIC)) != F_CHECKED {
        return -1;
    }
    for i in env.formals.len {
        if env.formals[i] == n.symbol { return env.values[i]; }
    }
    return -1;
}

// The callee returns its sole slice parameter through a chain of
// subviews, immutable locals and other such helpers. A descriptor still carries the
// loan. Neither a shared owner nor an empty effect list proves this
// shape. Check the entire body, down to the actual bound symbol.
// Return the exact half-open range relative to the formal, in
// elements. An open end is never evidence for a finite byte extent.
recursive fn perf_return_view(
    p: const Program&,
    x: const PerfContext&,
    call: i64,
    arg: i64,
    writable: bool,
    outer: PerfViewBounds,
    depth: i64,
    fuel: i64&
) -> PerfView {
    let none = PerfView {};
    if depth <= 0 || fuel <= 0 || arg < 0 { return none; }
    fuel--;
    let n = p.nodes[call];
    if n.first != arg { return none; }
    let formal = perf_slice_formal(p, x, call, arg, writable, fuel);
    if formal < 0 || n.type_id != p.symbols[formal].type_id { return none; }
    let f = p.nodes[p.symbols[formal].owner];
    // perf_slice_formal already checked the full argument list, with
    // no defaulting or spread. No other slice or effectful argument
    // can supply the owner or change a bound while it is evaluated.
    var bounds = PerfViewBounds {};
    var actual = p.nodes[arg].next;
    var param = p.nodes[f.first].next;
    for i in bounds.formals.len {
        if actual < 0 { break; }
        if param < 0 || fuel <= 0 { return none; }
        fuel--;
        let symbol = p.nodes[param].symbol;
        if symbol < 0 ||
            p.symbols[symbol].flags != S_PARAMETER ||
            p.symbols[symbol].type_id != TYPE_I64 ||
            x.changed[symbol] { return none; }
        let bound = perf_view_bound(p, outer, actual);
        if bound < 0 { return none; }
        bounds.formals[i] = symbol;
        bounds.values[i] = bound;
        actual = p.nodes[actual].next;
        param = p.nodes[param].next;
    }
    if actual >= 0 || param >= 0 { return none; }
    let body = p.nodes[f.right];
    if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { return none; }
    // Every statement must be part of the one chain, in order.
    // The presence of an unused local, even of the right type, is
    // not permission to skip its initializer or its effects.
    var last = body.first;
    var locals = 0;
    while last >= 0 && p.nodes[last].kind == N_VARIABLE {
        if fuel <= 0 || locals >= 12 { return none; }
        fuel--;
        locals++;
        last = p.nodes[last].next;
    }
    if last < 0 { return none; }
    let ret = p.nodes[last];
    if ret.kind != N_RETURN ||
        ret.next >= 0 ||
        ret.first < 0 ||
        ret.symbol != f.symbol ||
        p.nodes[ret.first].next >= 0 { return none; }
    var cursor = ret.first;
    var result = PerfView { root: formal };
    while cursor >= 0 && fuel > 0 {
        fuel--;
        let value = p.nodes[cursor];
        if value.type_id != n.type_id ||
            (value.flags & (F_CHECKED | F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE |
                F_RETURN_MOVE | F_REUSABLE | F_SYNTHETIC | F_FROM_END |
                F_TO_END | F_INCLUSIVE)) != F_CHECKED { return none; }
        if value.kind == N_NAME {
            if locals == 0 {
                return if value.symbol == formal { result } else { none };
            }
            let prev = x.links[last].previous;
            if prev < 0 ||
                value.symbol < 0 ||
                p.symbols[value.symbol].node != prev ||
                x.changed[value.symbol] { return none; }
            let d = p.nodes[prev];
            if d.kind != N_VARIABLE ||
                d.right < 0 ||
                d.next != last ||
                perf_local_transfer(p, x, d.right) != value.symbol { return none; }
            cursor = d.right;
            last = prev;
            locals--;
            continue;
        }
        var low = 0;
        var high = -1;
        if value.kind == N_SLICE {
            if value.right >= 0 {
                low = perf_view_bound(p, bounds, value.right);
            }
            if value.third >= 0 {
                high = perf_view_bound(p, bounds, value.third);
                if high < 0 { return none; }
            }
            cursor = value.left;
        } else if value.kind == N_CALL {
            let frame = perf_return_view(
                p,
                x,
                cursor,
                value.first,
                writable,
                bounds,
                depth - 1,
                fuel
            );
            if frame.root < 0 { return none; }
            low = frame.low;
            high = frame.high;
            cursor = value.first;
        } else { return none; }
        if !perf_compose_view(result, low, high) { return none; }
    }
    return none;
}

// A constructor, a read-only projection, a subview and a validated
// returned view all preserve a possible loan. Follow the entire path
// outwards to its consumer or to a new stable local. A field store,
// element write or unrecognized call must not terminate the proof.
fn perf_transferred_value(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    depth: i64,
    fuel: i64&
) -> i64 {
    var at = id;
    for steps in 24 {
        if fuel <= 0 { return -1; }
        fuel--;
        let up = x.links[at].parent;
        if up < 0 { return -1; }
        let n = p.nodes[up];
        if n.kind == N_CALL {
            if perf_return_view(p, x, up, at, false, PerfViewBounds {}, depth, fuel).root < 0 { return at; }
            at = up;
            continue;
        }
        if n.kind == N_BINDING && n.right == at {
            let outer = x.links[up].parent;
            if outer < 0 || p.nodes[outer].kind != N_RECORD { return -1; }
            at = up;
            continue;
        }
        if (n.flags & (F_CHECKED | F_DISPATCH | F_LINEAR_MOVE | F_RETURN_MOVE |
            F_REUSABLE | F_SYNTHETIC)) != F_CHECKED { return at; }
        if n.kind == N_RECORD || n.kind == N_ARRAY || n.kind == N_FILL {
            if n.type_id < 0 ||
                !perf_fixed_holder(p.types[n.type_id]) ||
                !life_holds(p, n.type_id) ||
                n.kind == N_FILL &&
                n.first != at { return -1; }
        } else if n.kind == N_MEMBER || n.kind == N_INDEX || n.kind == N_SLICE {
            if n.left != at ||
                n.kind == N_MEMBER &&
                (n.symbol < 0 || p.nodes[n.symbol].kind != N_FIELD) ||
                n.kind != N_INDEX &&
                (n.flags & F_REFERENCE) != 0 { return -1; }
        } else if n.kind == N_UNARY && n.integer == T_BITAND && n.left == at {
            let v = p.nodes[at];
            if v.kind != N_INDEX || v.type_id < TYPE_BOOL || v.type_id > TYPE_F64 { return -1; }
            return up;
        } else { return at; }
        at = up;
    }
    return -1;
}

fn perf_local_transfer(p: const Program&, x: const PerfContext&, at: i64) -> i64 {
    let up = x.links[at].parent;
    if up < 0 { return -1; }
    let decl = p.nodes[up];
    if decl.kind != N_VARIABLE ||
        decl.first >= 0 ||
        decl.right != at ||
        p.nodes[at].next >= 0 ||
        decl.symbol < 0 ||
        decl.type_id < 0 ||
        p.symbols[decl.symbol].flags != 0 ||
        (decl.flags & (F_CHECKED | F_MULTI | F_SYNTHETIC | F_REUSABLE |
            F_LINEAR_MOVE | F_REFERENCE)) != F_CHECKED { return -1; }
    let ty = p.types[decl.type_id];
    if ty.kind != TY_SLICE &&
        ty.kind != TY_REF &&
        (!perf_fixed_holder(ty) ||
            !life_holds(p, decl.type_id) ||
            p.symbols[decl.symbol].provenance == -1) { return -1; }
    return decl.symbol;
}
