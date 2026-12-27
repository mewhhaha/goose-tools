// The lifetime checker keeps values that have already been evaluated
// across a later call (life_hold and life_shrink). These can have no
// named binding, e.g. take(a[..], grow(a)) or a[0] = grow(a).
import performance.origin;

recursive fn perf_temporary_loan(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    dst: PerfRegion,
    address: bool,
    depth: i64,
    fuel: i64&
) -> bool {
    if id < 0 { return false; }
    if fuel <= 0 || depth <= 0 { return true; }
    fuel--;
    let n = p.nodes[id];
    if (n.flags & (F_DISPATCH | F_LINEAR_MOVE | F_RETURN_MOVE | F_REUSABLE)) != 0 { return true; }
    if n.kind == N_BINDING {
        return perf_temporary_loan(p, x, n.right, dst, address, depth - 1, fuel);
    }
    if n.type_id < 0 { return true; }
    let ty = p.types[n.type_id];
    if !address {
        if ty.kind != TY_ARRAY && !life_is_ref(p, n.type_id) && !life_holds(p, n.type_id) {
            return false;
        }
        // A constructed tuple, array or record may retain a slice in
        // any of its fields. A copied scalar element is not such a loan.
        if n.kind == N_TUPLE || n.kind == N_RECORD || n.kind == N_FILL || n.kind == N_ARRAY {
            var a = n.first;
            while a >= 0 {
                if perf_temporary_loan(p, x, a, dst, false, depth - 1, fuel) { return true; }
                a = p.nodes[a].next;
            }
            return false;
        }
        if ty.kind != TY_ARRAY && !life_is_ref(p, n.type_id) { return true; }
    } else if n.kind == N_NAME &&
        n.symbol >= 0 &&
        n.type_id >= TYPE_BOOL &&
        n.type_id <= TYPE_F64 {
        let s = p.symbols[n.symbol];
        if s.node >= 0 &&
            s.type_id == n.type_id &&
            p.nodes[s.node].kind == N_VARIABLE &&
            (p.nodes[s.node].flags & F_REFERENCE) == 0 { return false; }
    }
    // A reference to a descriptor is not a view of its elements. Do
    // not apply that shortcut to &a[i], aggregates or returned aliases.
    if !address &&
        ty.kind == TY_REF &&
        ty.element >= 0 &&
        perf_grow(p, ty.element) &&
        !life_holds(p, ty.element) &&
        n.kind == N_UNARY &&
        n.integer == T_BITAND &&
        n.left >= 0 &&
        p.nodes[n.left].kind == N_NAME { return false; }
    let r = perf_region(p, x, PerfPath {}, id, fuel);
    return !perf_separate(p, r, dst);
}

fn perf_prior_loan(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    child: i64,
    dst: PerfRegion,
    fuel: i64&
) -> bool {
    let n = p.nodes[id];
    let k = n.kind;
    if k == N_CALL ||
        k == N_RETURN ||
        k == N_TUPLE ||
        k == N_ARRAY ||
        k == N_FILL ||
        k == N_RECORD ||
        k == N_VARIABLE {
        // The checker orders positional arguments in the checked tree.
        // Later arguments are not live yet. All named loans are checked
        // independently in perf_unloaned.
        var prior = x.links[child].previous;
        while prior >= 0 && fuel > 0 {
            if perf_temporary_loan(p, x, prior, dst, false, 16, fuel) { return true; }
            prior = x.links[prior].previous;
        }
        if k == N_FILL &&
            child == n.right &&
            perf_temporary_loan(p, x, n.first, dst, false, 16, fuel) { return true; }
    } else if k == N_ASSIGN && child == n.right {
        return perf_temporary_loan(p, x, n.left, dst, true, 16, fuel);
    } else if (k == N_BINARY || k == N_INDEX || k == N_SLICE || k == N_RANGE) &&
        child != n.left {
        return perf_temporary_loan(p, x, n.left, dst, false, 16, fuel);
    } else if k == N_MULTI_ASSIGN || k == N_DEFER || k == N_FUNCTION_VALUE {
        return true;
    }
    return fuel <= 0;
}

// A lexical scope can outlive a loan. Release the veto only for a
// reference whose binding never changes, with every use consumed in a statement
// already completed in the declaration's block. A loop containing both
// the read and the growth is one such statement, so a back edge cannot
// accidentally turn a live reference into an expired one.
fn perf_statement(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    container_id: i64,
    fuel: i64&
) -> i64 {
    var at = id;
    while at >= 0 && fuel > 0 {
        fuel--;
        let k = p.nodes[at].kind;
        if k == N_DEFER || k == N_FUNCTION || k == N_FUNCTION_VALUE { return -1; }
        let parent = x.links[at].parent;
        if parent == container_id { return at; }
        at = parent;
    }
    return -1;
}

// Follow the base of a checked field or element selection. Every
// projection must end in a builtin observation or a scalar copied
// by value. Neither retains a loan.
// Using the reference as an index, rebinding a field, passing a holder
// to another call or saving any projected view stops this proof.
fn perf_observed_projection(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    fuel: i64&
) -> bool {
    if (p.nodes[id].flags & (F_CHECKED | F_LINEAR_MOVE | F_DISPATCH | F_SYNTHETIC)) != F_CHECKED {
        return false;
    }
    var at = id;
    while fuel > 0 {
        fuel--;
        let up = x.links[at].parent;
        if up < 0 { return false; }
        if perf_builtin(p, up, 0) || perf_builtin(p, up, 21) || perf_builtin(p, up, 22) {
            return true;
        }
        let n = p.nodes[up];
        if n.kind == N_VARIABLE {
            let item = p.nodes[at];
            return item.kind == N_INDEX &&
                item.type_id >= TYPE_BOOL &&
                item.type_id <= TYPE_F64 &&
                n.right == at &&
                n.first < 0 &&
                n.type_id == item.type_id &&
                n.symbol >= 0 &&
                p.symbols[n.symbol].type_id == n.type_id &&
                (n.flags & (F_REFERENCE | F_MULTI | F_SYNTHETIC)) == 0;
        }
        if n.left != at ||
            n.kind != N_MEMBER &&
            n.kind != N_INDEX ||
            (n.flags & (F_CHECKED | F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE |
                F_RETURN_MOVE | F_REUSABLE | F_SYNTHETIC)) != F_CHECKED {
            return false;
        }
        if n.kind == N_MEMBER &&
            (n.symbol < 0 || p.nodes[n.symbol].kind != N_FIELD) { return false; }
        at = up;
    }
    return false;
}

fn perf_fixed_holder(ty: const Type&) -> bool {
    return ty.storage == 0 &&
        !ty.holds_linear &&
        (ty.kind == TY_STRUCT || ty.kind == TY_ARRAY && ty.array_kind == A_FIXED);
}

fn perf_ended(
    p: const Program&,
    x: const PerfContext&,
    symbol: i64,
    site: i64,
    fuel: i64&
) -> bool {
    let s = p.symbols[symbol];
    if x.changed[symbol] || s.node < 0 || s.type_id < 0 { return false; }
    let ty = p.types[s.type_id];
    let d = p.nodes[s.node];
    let local_slice = s.flags == S_MUTABLE &&
        ty.kind == TY_SLICE &&
        d.kind == N_VARIABLE &&
        (d.flags & F_VAR) != 0 &&
        !x.links[s.node].exposed;
    if (s.flags & ~S_PARAMETER) != 0 && !local_slice { return false; }
    let simple = life_is_ref(p, s.type_id) &&
        ty.element >= TYPE_BOOL &&
        ty.element <= TYPE_F64;
    let holder = s.flags == 0 &&
        perf_fixed_holder(ty) &&
        life_holds(p, s.type_id) &&
        s.provenance != -1;
    if !simple &&
        !holder ||
        d.symbol != symbol ||
        (d.flags & F_VAR) != 0 &&
        !local_slice ||
        (d.flags & (F_MULTI | F_SYNTHETIC | F_REUSABLE | F_LINEAR_MOVE)) != 0 {
        return false;
    }
    var container_id = x.links[s.node].parent;
    if s.flags == S_PARAMETER {
        if d.kind != N_PARAM ||
            s.owner < 0 ||
            ty.kind != TY_SLICE ||
            p.nodes[s.owner].kind != N_FUNCTION ||
            (p.nodes[s.owner].flags & (F_CORO | F_CAPTURE)) != 0 { return false; }
        container_id = p.nodes[s.owner].right;
    } else if d.kind != N_VARIABLE || d.first >= 0 { return false; }
    if container_id < 0 || p.nodes[container_id].kind != N_BLOCK { return false; }
    let current = perf_statement(p, x, site, container_id, fuel);
    if current < 0 || current == s.node { return false; }
    var edge = x.first_read[symbol];
    while edge >= 0 && fuel > 0 {
        fuel--;
        let id = x.reads[edge].id;
        if !perf_observed_projection(p, x, id, fuel) { return false; }
        let used = perf_statement(p, x, id, container_id, fuel);
        if used < 0 { return false; }
        var prev = x.links[current].previous;
        while prev >= 0 && prev != used && fuel > 0 {
            fuel--;
            prev = x.links[prev].previous;
        }
        if prev != used { return false; }
        edge = x.reads[edge].next;
    }
    return fuel > 0;
}

// A let freezes its binding, not its fields. A final lifetime proof
// cannot describe the contents at an earlier call if the aggregate was
// ever updated. Require read-only field and element selections.
fn perf_stable_holder(
    p: const Program&,
    x: const PerfContext&,
    symbol: i64,
    fuel: i64&
) -> bool {
    if x.changed[symbol] { return false; }
    var edge = x.first_read[symbol];
    while edge >= 0 && fuel > 0 {
        fuel--;
        if !perf_observed_projection(p, x, x.reads[edge].id, fuel) { return false; }
        edge = x.reads[edge].next;
    }
    return fuel > 0;
}

// life_export_provenance appends one binding per exact owner. The
// order has no significance. Every alternative must be disjoint, and
// each non-static root must be a local array of plain elements.
fn perf_holder_roots(
    p: const Program&,
    x: const PerfContext&,
    symbol: i64,
    dst: PerfRegion,
    fuel: i64&
) -> bool {
    let s = p.symbols[symbol];
    let ty = p.types[s.type_id];
    let decl = p.nodes[s.node];
    // For a conditional or returned slice, there may be several
    // alternative backing arrays. Demand a positive, exact list of
    // local owners and an immutable binding with only read-only uses.
    let view = s.flags == 0 &&
        ty.kind == TY_SLICE &&
        ty.element >= TYPE_BOOL &&
        ty.element <= TYPE_F64 &&
        ty.storage == 0 &&
        ty.length_storage < 0 &&
        (ty.flags & ~TF_CONST) == 0 &&
        s.provenance >= 0;
    if (s.flags & ~S_MUTABLE) != 0 ||
        decl.kind != N_VARIABLE ||
        decl.first >= 0 ||
        decl.symbol != symbol ||
        decl.right < 0 ||
        p.nodes[decl.right].next >= 0 ||
        (decl.flags & (F_REFERENCE | F_MULTI | F_SYNTHETIC | F_REUSABLE | F_LINEAR_MOVE)) != 0 ||
        !view &&
        !perf_fixed_holder(ty) ||
        s.provenance == -1 ||
        !perf_stable_holder(p, x, symbol, fuel) { return false; }
    var at = s.provenance;
    while at >= 0 && fuel > 0 {
        fuel--;
        let link = p.nodes[at];
        if link.kind != N_BINDING || link.symbol < 0 { return false; }
        let root = p.symbols[link.symbol];
        if root.owner != s.owner ||
            root.type_id < 0 ||
            root.node < 0 ||
            p.nodes[root.node].kind != N_VARIABLE ||
            (root.flags & ~S_MUTABLE) != 0 ||
            (p.nodes[root.node].flags & (F_REFERENCE | F_REUSABLE | F_LINEAR_MOVE)) != 0 {
            return false;
        }
        let t = p.types[root.type_id];
        if t.kind != TY_ARRAY ||
            t.storage != 0 ||
            t.element < TYPE_BOOL ||
            t.element > TYPE_F64 ||
            !perf_separate(p, PerfRegion { root: link.symbol }, dst) { return false; }
        at = link.next;
    }
    return at == -2 && fuel > 0;
}
