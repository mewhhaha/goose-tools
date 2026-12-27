// A copied view can outlive the name used to construct it. Trace it
// into the next checked value. Never treat a transfer as a last use.
import performance.origin;
import performance.views;

fn perf_fixed_holder(ty: const Type&) -> bool {
    return ty.storage == 0 &&
        !ty.holds_linear &&
        (ty.kind == TY_STRUCT || ty.kind == TY_ARRAY && ty.array_kind == A_FIXED);
}

fn perf_const_slice_formal(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    id: i64,
    arg: i64,
    fuel: i64&
) -> i64 {
    let formal = perf_value_formal(p, id, arg, fuel);
    if formal < 0 || x.changed[formal] { return -1; }
    let s = p.symbols[formal];
    if s.flags != S_PARAMETER ||
        s.owner < 0 ||
        s.type_id < 0 ||
        s.owner >= scopes.effects.len ||
        scopes.effects[s.owner] { return -1; }
    let fn_node = p.nodes[s.owner];
    let ty = p.types[s.type_id];
    if ty.kind != TY_SLICE ||
        ty.flags != TF_CONST ||
        ty.element < TYPE_BOOL ||
        ty.element > TYPE_F64 ||
        ty.storage != 0 ||
        ty.length_storage >= 0 ||
        (fn_node.flags & (F_NONLOCAL | F_THREAD | F_SYNTHETIC | F_DIVERGES)) != 0 {
        return -1;
    }
    return formal;
}

// The callee returns its only parameter, a literal subview or a
// chain of such returns. A returned descriptor still carries the
// loan. Neither a shared owner nor an empty effect list proves this
// shape. Check the entire body, down to the actual bound symbol.
recursive fn perf_returns_view(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    call: i64,
    arg: i64,
    depth: i64,
    fuel: i64&
) -> bool {
    if depth <= 0 || fuel <= 0 { return false; }
    fuel--;
    let n = p.nodes[call];
    if n.first != arg || p.nodes[arg].next >= 0 { return false; }
    let formal = perf_const_slice_formal(p, scopes, x, call, arg, fuel);
    if formal < 0 || n.type_id != p.symbols[formal].type_id { return false; }
    let f = p.nodes[p.symbols[formal].owner];
    let body = p.nodes[f.right];
    if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { return false; }
    let ret = p.nodes[body.first];
    if ret.kind != N_RETURN ||
        ret.next >= 0 ||
        ret.first < 0 ||
        ret.symbol != f.symbol ||
        p.nodes[ret.first].next >= 0 { return false; }
    let value = p.nodes[ret.first];
    if value.type_id != n.type_id ||
        (value.flags & (F_CHECKED | F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE |
            F_RETURN_MOVE | F_REUSABLE | F_SYNTHETIC)) != F_CHECKED { return false; }
    var base = ret.first;
    if value.kind == N_SLICE {
        if value.left < 0 ||
            value.right >= 0 &&
            perf_endpoint(p, value.right) < 0 ||
            value.third >= 0 &&
            perf_endpoint(p, value.third) < 0 { return false; }
        base = value.left;
    } else if value.kind == N_CALL {
        if value.first < 0 ||
            !perf_returns_view(p, scopes, x, ret.first, value.first, depth - 1, fuel) {
            return false;
        }
        base = value.first;
    }
    let v = p.nodes[base];
    return v.kind == N_NAME &&
        v.symbol == formal &&
        (v.flags & (F_CHECKED | F_DISPATCH | F_LINEAR_MOVE | F_SYNTHETIC)) == F_CHECKED;
}

// A constructor, a read-only projection, a subview and a validated
// returned view all preserve a possible loan. Follow the entire path
// outwards to its consumer or to a new stable local. A field store,
// element write or unrecognized call must not terminate the proof.
fn perf_transferred_value(
    p: const Program&,
    scopes: const Scopes&,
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
            if !perf_returns_view(p, scopes, x, up, at, depth, fuel) { return at; }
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
