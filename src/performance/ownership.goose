// A push can be legal while a resize on the very same owner is rejected.
// Inspect existing loans in the candidate's frame and at each incoming
// call. Append additionally requires distinct source and destination.
// These are vetoes. A machine edit still has to pass goosew's full trial.
import performance.stores;
import performance.holds;

fn perf_growth(rule: const u8[:]) -> bool {
    return rule == "fill-loop" ||
        rule == "multiple-fills" ||
        rule == "bounded-fill" ||
        rule == "indexed-conversion" ||
        rule == "convert-push" ||
        rule == "push-loop" ||
        rule == "indexed-append" ||
        rule == "offset-append" ||
        rule == "bounded-append" ||
        rule == "contiguous-appends" ||
        rule == "resize-copy" ||
        rule == "resize-tail-copy" ||
        rule == "bulk-push" ||
        rule == "append-copy" ||
        rule == "append-concat" ||
        rule == "append-filter" ||
        rule == "append-map";
}

// Build once, only for programs with a bulk-growth candidate. Keep
// aggregate holders as well as direct slices and element references.
fn perf_holders(p: const Program&, x: PerfContext&) {
    x.holders.resize(p.symbols.len, -1);
    for &s, id in p.symbols {
        if s.owner < 0 ||
            s.node < 0 ||
            s.type_id < 0 ||
            s.scope < 0 ||
            p.nodes[s.owner].kind != N_FUNCTION ||
            (!life_is_ref(p, s.type_id) && !life_holds(p, s.type_id)) { continue; }
        let fn_sym = p.nodes[s.owner].symbol;
        if fn_sym < 0 { continue; }
        let head = x.holders[fn_sym];
        let index = x.views.len;
        x.views.push(PerfEdge { id: id as i32, next: head });
        x.holders[fn_sym] = index as i32;
    }
}

fn perf_active(scopes: const Scopes&, scope: i64, inner: i64, fuel: i64&) -> bool {
    var at = inner;
    while at >= 0 {
        if at == scope || at >= scopes.parents.len || fuel <= 0 { return true; }
        fuel--;
        at = scopes.parents[at];
    }
    return false;
}

// Follow source and destination together. Separating the sets of
// reachable roots would conflate f(a, b) with f(b, a), or overlook
// f(a, a). A formal argument carries its checked field projection.
fn perf_argument_region(
    p: const Program&,
    x: const PerfContext&,
    call: i64,
    v: PerfRegion,
    fuel: i64&
) -> PerfRegion {
    let bad = PerfRegion {};
    if v.root < 0 || x.changed[v.root] { return bad; }
    let arg = perf_actual(p, call, v.root);
    if arg < 0 { return bad; }
    var r = perf_region(p, x, PerfPath {}, arg, fuel);
    // A reference formal may be bound to a scalar cell in the
    // caller. Its stored value may change, but its storage cannot
    // become part of a growable array. For an indexed actual keep
    // the array owner returned by perf_region, even for one element.
    let actual = p.nodes[arg];
    let a = if actual.kind == N_UNARY && actual.integer == T_BITAND && actual.left >= 0 {
        p.nodes[actual.left]
    } else { actual };
    if r.root == -1 &&
        v.field < 0 &&
        a.kind == N_NAME &&
        a.symbol >= 0 &&
        a.type_id >= TYPE_BOOL &&
        a.type_id <= TYPE_F64 {
        let s = p.symbols[a.symbol];
        if s.node < 0 || s.type_id != a.type_id || (s.flags & ~S_MUTABLE) != 0 { return bad; }
        let d = p.nodes[s.node];
        if d.kind == N_VARIABLE &&
            d.symbol == a.symbol &&
            d.first < 0 &&
            (d.flags & (F_REFERENCE | F_LINEAR_MOVE | F_MULTI | F_SYNTHETIC | F_REUSABLE)) == 0 {
            r.root = a.symbol;
        }
    }
    if v.field >= 0 {
        if r.field >= 0 || r.root < 0 || r.axis != -1 || r.offset != 0 { return bad; }
        r.field = v.field;
    }
    return r;
}

recursive fn perf_separate_inputs(
    p: const Program&,
    x: const PerfContext&,
    dst: PerfRegion,
    src: PerfRegion,
    depth: i64,
    fuel: i64&
) -> bool {
    if depth <= 0 || fuel <= 0 || dst.root < 0 { return false; }
    if perf_separate(p, dst, src) { return true; }
    if !perf_base_parameter(p, dst) || !perf_base_parameter(p, src) ||
        dst.root == src.root { return false; }
    let owner = p.symbols[dst.root].owner;
    if owner != p.symbols[src.root].owner { return false; }
    var edge = perf_incoming(p, x, owner);
    var followed = false;
    while edge >= 0 && fuel > 0 {
        fuel--;
        let call = x.callers[edge].id;
        edge = x.callers[edge].next;
        if perf_dead_arm(p, x, call) { continue; }
        let receiver = perf_argument_region(p, x, call, dst, fuel);
        let source = perf_argument_region(p, x, call, src, fuel);
        if !perf_separate_inputs(p, x, receiver, source, depth - 1, fuel) { return false; }
        followed = true;
    }
    return followed && fuel > 0;
}

// A reference to the buffer descriptor is not itself a loan of any
// element. Never infer disjointness just from two different identifiers,
// or from the final exported provenance of a reassignable variable.
fn perf_loan(
    p: const Program&,
    x: const PerfContext&,
    symbol: i64,
    dst: PerfRegion,
    fuel: i64&
) -> bool {
    if symbol == dst.root { return false; }
    let s = p.symbols[symbol];
    let ty = p.types[s.type_id];
    let direct = life_is_ref(p, s.type_id);
    if ty.kind == TY_REF && ty.element >= 0 && !life_holds(p, ty.element) {
        // A descriptor of records with no references is just as
        // independent of a scalar element as a descriptor of integers.
        let target = p.types[ty.element];
        if target.kind == TY_STRUCT ||
            target.kind == TY_ARRAY &&
            target.array_kind == A_GROW &&
            target.storage == 0 &&
            !target.holds_linear { return false; }
    }
    if (s.flags & S_PARAMETER) != 0 {
        if !perf_base_parameter(p, dst) { return false; }
        // A slice of references can hold a secondary loan, even when
        // its own descriptor and data are from a different allocation.
        let cell = ty.kind == TY_REF &&
            ty.element >= TYPE_BOOL &&
            ty.element <= TYPE_F64 &&
            ty.length_storage < 0 &&
            (ty.flags & (TF_LINEAR | TF_OPTIONAL)) == 0;
        if s.flags != S_PARAMETER ||
            !cell &&
            ty.kind != TY_SLICE ||
            ty.element < 0 ||
            life_holds(p, ty.element) { return true; }
        return !perf_separate_inputs(p, x, dst, PerfRegion { root: symbol }, 13, fuel);
    }
    if !direct {
        return !perf_holder_roots(p, x, symbol, dst, fuel);
    }
    if (s.flags & (S_MUTABLE | S_CAPTURE)) != 0 || x.changed[symbol] { return true; }
    let d = p.nodes[s.node];
    // A by-value immutable view bound before this local was created
    // cannot point into its fresh array. A mutable binding could change.
    if d.kind == N_VARIABLE &&
        ty.element >= 0 &&
        !life_holds(p, ty.element) &&
        !perf_base_parameter(p, dst) &&
        d.token >= 0 &&
        d.token < p.nodes[p.symbols[dst.root].node].token { return false; }
    if d.kind == N_VARIABLE &&
        d.right >= 0 &&
        d.symbol == symbol &&
        d.first < 0 &&
        p.nodes[d.right].next < 0 {
        let r = perf_region(p, x, PerfPath {}, d.right, fuel);
        if r.root != -1 && ty.element >= 0 && !life_holds(p, ty.element) {
            return !perf_separate_inputs(p, x, dst, r, 13, fuel);
        }
        let init = p.nodes[d.right];
        if ty.kind == TY_SLICE &&
            (init.kind == N_IF || init.kind == N_CALL && perf_direct_call(p, d.right)) &&
            (init.flags & (F_CHECKED | F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE |
                F_REUSABLE | F_SYNTHETIC)) == F_CHECKED {
            return !perf_holder_roots(p, x, symbol, dst, fuel);
        }
    }
    return true;
}

// Conditional slice values are safe here only if both alternatives
// are simple selections of storage separate from the destination.
// No source-level evaluation or assumption about the predicate.
recursive fn perf_separate_binding(
    p: const Program&,
    x: const PerfContext&,
    dst: PerfRegion,
    id: i64,
    depth: i64,
    fuel: i64&
) -> bool {
    if depth <= 0 || fuel <= 0 || id < 0 { return false; }
    fuel--;
    let n = p.nodes[id];
    if n.kind != N_IF {
        let r = perf_region(p, x, PerfPath {}, id, fuel);
        return perf_separate_inputs(p, x, dst, r, 13, fuel);
    }
    if n.right < 0 ||
        n.third < 0 ||
        (n.flags & (F_CHECKED | F_DISPATCH | F_SYNTHETIC | F_REFERENCE |
            F_LINEAR_MOVE | F_RETURN_MOVE | F_REUSABLE)) != F_CHECKED { return false; }
    for arm in [n.right, n.third] {
        let branch = p.nodes[arm];
        if branch.kind != N_BLOCK ||
            branch.first < 0 ||
            branch.right >= 0 ||
            p.nodes[branch.first].next >= 0 ||
            (p.nodes[branch.first].flags & F_TAIL) == 0 ||
            !perf_separate_binding(p, x, dst, branch.first, depth - 1, fuel) { return false; }
    }
    return true;
}

// An indexed scalar store can change a byte, never the binding. A
// borrow of the element is a different case and stays unsupported.
fn perf_writes_element(p: const Program&, x: const PerfContext&, base: i64, index: i64) -> bool {
    let n = p.nodes[index];
    let up = x.links[index].parent;
    if up < 0 ||
        n.kind != N_INDEX ||
        n.left != base ||
        n.type_id < TYPE_BOOL ||
        n.type_id > TYPE_F64 ||
        (n.flags & (F_CHECKED | F_REFERENCE | F_LINEAR_MOVE | F_DISPATCH)) != F_CHECKED {
        return false;
    }
    let store = p.nodes[up];
    return store.kind == N_ASSIGN &&
        store.left == index &&
        store.integer == T_ASSIGN &&
        (store.flags & (F_CHECKED | F_LINEAR_MOVE | F_DISPATCH)) == F_CHECKED;
}

// A field assignment can leave exported provenance describing only
// the last value. Start with a literal of fixed layout and check every
// initial slice and every direct replacement. This proof never kills a
// loan at an assignment. The initial storage still has to be separate.
recursive fn perf_holder_value(
    p: const Program&,
    x: const PerfContext&,
    dst: PerfRegion,
    id: i64,
    type_id: i64,
    depth: i64,
    fuel: i64&
) -> bool {
    if depth <= 0 || fuel <= 0 || id < 0 || type_id < 0 { return false; }
    fuel--;
    let n = p.nodes[id];
    let ty = p.types[type_id];
    if (n.flags & (F_CHECKED | F_DISPATCH | F_SYNTHETIC | F_DEFAULT | F_REFERENCE |
        F_LINEAR_MOVE | F_RETURN_MOVE | F_REUSABLE)) != F_CHECKED { return false; }
    if type_id >= TYPE_BOOL && type_id <= TYPE_F64 {
        return n.type_id >= TYPE_BOOL && n.type_id <= TYPE_F64;
    }
    if ty.kind == TY_SLICE {
        if ty.storage != 0 ||
            ty.length_storage >= 0 ||
            (ty.flags & ~TF_CONST) != 0 ||
            ty.element < TYPE_BOOL ||
            ty.element > TYPE_F64 ||
            n.type_id < 0 ||
            p.types[n.type_id].kind != TY_SLICE ||
            p.types[n.type_id].element != ty.element { return false; }
        return perf_separate_binding(p, x, dst, id, 8, fuel);
    }
    if n.type_id != type_id || !perf_fixed_holder(ty) || n.first < 0 { return false; }
    if ty.kind == TY_ARRAY {
        if n.kind != N_ARRAY || n.right >= 0 || n.third >= 0 { return false; }
        var entry = n.first;
        var count = 0;
        while entry >= 0 && fuel > 0 {
            if !perf_holder_value(p, x, dst, entry, ty.element, depth - 1, fuel) { return false; }
            count++;
            entry = p.nodes[entry].next;
        }
        return entry < 0 && count == ty.count;
    }
    if n.kind != N_RECORD || ty.first < 0 { return false; }
    // check_record puts bindings in declaration order. The right
    // child can hold the original source ordinals, not field values.
    // Require an explicit binding for each field by declaration ID.
    var field = ty.first;
    var at = n.first;
    while field >= 0 && fuel > 0 {
        fuel--;
        let decl = p.nodes[field];
        if decl.kind != N_FIELD ||
            (decl.flags & (F_PAD | F_HIDDEN | F_REFERENCE | F_REUSABLE)) != 0 {
            return false;
        }
        if at < 0 ||
            p.nodes[at].kind != N_BINDING ||
            p.nodes[at].symbol != field ||
            (p.nodes[at].flags & F_DEFAULT) != 0 ||
            !perf_holder_value(p, x, dst, p.nodes[at].right, decl.type_id, depth - 1, fuel) {
            return false;
        }
        field = decl.next;
        at = p.nodes[at].next;
    }
    return field < 0 && at < 0 && fuel > 0;
}

// Track only a projection on the LHS. Indexing the holder can select
// any of its fixed cells. Every cell and every assigned slice must
// independently pass, even across a loop back edge. No pointer hops.
fn perf_holder_target(p: const Program&, x: const PerfContext&, id: i64, fuel: i64&) -> i64 {
    var at = id;
    while fuel > 0 {
        fuel--;
        let up = x.links[at].parent;
        if up < 0 || p.nodes[at].type_id < 0 { return -1; }
        let n = p.nodes[up];
        if n.left != at { return -1; }
        if n.kind == N_ASSIGN { return at; }
        let ty = p.types[p.nodes[at].type_id];
        if !perf_fixed_holder(ty) ||
            (n.flags & (F_CHECKED | F_DISPATCH | F_REFERENCE |
                F_LINEAR_MOVE | F_RETURN_MOVE | F_REUSABLE | F_SYNTHETIC)) != F_CHECKED { return -1; }
        if n.kind == N_MEMBER {
            if ty.kind != TY_STRUCT ||
                n.symbol < 0 ||
                p.nodes[n.symbol].kind != N_FIELD ||
                p.nodes[n.symbol].type_id != n.type_id { return -1; }
        } else if n.kind != N_INDEX || ty.kind != TY_ARRAY || ty.element != n.type_id {
            return -1;
        }
        at = up;
    }
    return -1;
}

// A slice assignment (= or .=) rebinds the descriptor. Like
// life_mod_find_reads, distinguish it from a write through a reference.
// The final exported provenance cannot describe earlier bindings. Check
// the initializer and every whole assignment, including later iterations
// and earlier targets the lifetime checker may still keep live.
fn perf_disjoint_bindings(
    p: const Program&,
    x: const PerfContext&,
    symbol: i64,
    dst: PerfRegion,
    fuel: i64&,
    blocker: i64&
) -> bool {
    let s = p.symbols[symbol];
    if (s.flags & ~S_MUTABLE) != 0 || s.node < 0 || s.type_id < 0 ||
        x.links[s.node].exposed { return false; }
    let ty = p.types[s.type_id];
    let d = p.nodes[s.node];
    let container_id = x.links[s.node].parent;
    let holder = perf_fixed_holder(ty) && life_holds(p, s.type_id);
    if (!holder &&
        (s.flags != S_MUTABLE ||
            ty.kind != TY_SLICE ||
            ty.element < TYPE_BOOL ||
            ty.element > TYPE_F64 ||
            ty.storage != 0 ||
            ty.length_storage >= 0 ||
            (ty.flags & ~TF_CONST) != 0 ||
            (d.flags & F_VAR) == 0)) ||
        d.kind != N_VARIABLE ||
        d.symbol != symbol ||
        d.right < 0 ||
        d.first >= 0 ||
        p.nodes[d.right].next >= 0 ||
        (d.flags & (F_MULTI | F_SYNTHETIC | F_REUSABLE | F_REFERENCE |
            F_LINEAR_MOVE | F_CHECKED)) != F_CHECKED ||
        container_id < 0 ||
        p.nodes[container_id].kind != N_BLOCK { return false; }
    if holder {
        if !perf_holder_value(p, x, dst, d.right, s.type_id, 8, fuel) { return false; }
    } else if !perf_separate_binding(p, x, dst, d.right, 8, fuel) { return false; }
    var edge = x.first_read[symbol];
    var assigned = false;
    while edge >= 0 && fuel > 0 {
        fuel--;
        let at = x.reads[edge].id;
        edge = x.reads[edge].next;
        let up = x.links[at].parent;
        if up < 0 || perf_statement(p, x, at, container_id, fuel) < 0 { return false; }
        let target = if holder {
            perf_holder_target(p, x, at, fuel)
        } else { at };
        let parent = if target < 0 { -1 } else { x.links[target].parent };
        if parent < 0 || p.nodes[parent].kind != N_ASSIGN || p.nodes[parent].left != target {
            if (holder || !perf_writes_element(p, x, at, up)) &&
                !perf_observed_projection(p, x, at, fuel) { return false; }
            continue;
        }
        let n = p.nodes[parent];
        if n.right < 0 ||
            p.nodes[n.right].next >= 0 ||
            p.nodes[at].type_id != s.type_id ||
            (n.integer != T_ASSIGN && n.integer != T_DOTASSIGN) ||
            (n.flags & (F_CHECKED | F_DISPATCH | F_SYNTHETIC |
                F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE)) != F_CHECKED { return false; }
        let separate = if holder {
            perf_holder_value(p, x, dst, n.right, p.nodes[target].type_id, 8, fuel)
        }
        else {
            perf_separate_binding(p, x, dst, n.right, 8, fuel)
        };
        if !separate {
            blocker = n.token;
            return false;
        }
        assigned = true;
    }
    return fuel > 0 && (assigned || !holder && !x.changed[symbol]);
}

fn perf_unloaned(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    site: i64,
    dst: PerfRegion,
    fuel: i64&,
    ended: bool&,
    separate_bindings: bool&,
    blocker: i64&
) -> bool {
    let owner = perf_owner(p, scopes, site);
    if owner < 0 || dst.root < 0 || p.symbols[dst.root].owner != owner { return false; }
    let f = p.nodes[owner];
    if f.kind != N_FUNCTION || f.symbol < 0 { return false; }
    let n = p.nodes[site];
    var edge = x.holders[f.symbol];
    while edge >= 0 && fuel > 0 {
        fuel--;
        let symbol = x.views[edge].id;
        let s = p.symbols[symbol];
        if perf_active(scopes, s.scope, n.scope, fuel) &&
            perf_loan(p, x, symbol, dst, fuel) {
            if perf_ended(p, x, symbol, site, 12, fuel) {
                ended = true;
            } else if perf_disjoint_bindings(p, x, symbol, dst, fuel, blocker) {
                separate_bindings = true;
            } else {
                if blocker < 0 { blocker = p.nodes[s.node].token; }
                return false;
            }
        }
        edge = x.views[edge].next;
    }
    // A for-each may retain a view even without a named slice binding.
    var at = site;
    while at >= 0 && fuel > 0 {
        fuel--;
        let id = x.links[at].parent;
        if id < 0 { break; }
        if id == owner { return true; }
        if perf_prior_loan(p, x, id, at, dst, fuel) {
            blocker = p.nodes[id].token;
            return false;
        }
        let loop_node = p.nodes[id];
        if loop_node.kind == N_FOR && at == loop_node.right {
            let seq = loop_node.left;
            let ty = perf_receiver(p, seq);
            if ty >= 0 && (p.types[ty].kind == TY_ARRAY || p.types[ty].kind == TY_SLICE) {
                let input = perf_region(p, x, PerfPath {}, seq, fuel);
                if life_holds(p, p.types[ty].element) ||
                    !perf_separate_inputs(p, x, dst, input, 13, fuel) {
                    blocker = loop_node.token;
                    return false;
                }
            }
        }
        at = id;
    }
    return false;
}

// A borrow can expose the contents of a fixed array without changing
// its storage. In particular, rendering an integer array can introduce
// an implicit address-of in the checked tree. This is a storage proof
// for append, never permission to reuse prior bytes.
fn perf_value_parameter(p: const Program&, input: i64) -> bool {
    if input < 0 { return false; }
    let a = p.nodes[input];
    if a.kind != N_NAME ||
        a.symbol < 0 ||
        a.type_id < 0 ||
        (a.flags & (F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE |
            F_REUSABLE | F_SYNTHETIC | F_DEFAULT)) != 0 { return false; }
    let src = p.symbols[a.symbol];
    if src.flags != S_PARAMETER ||
        src.owner < 0 ||
        src.node < 0 ||
        src.type_id != a.type_id ||
        p.nodes[src.node].kind != N_PARAM ||
        p.nodes[src.node].symbol != a.symbol ||
        p.nodes[src.node].right >= 0 { return false; }
    let t = p.types[a.type_id];
    return t.kind == TY_ARRAY &&
        t.array_kind == A_FIXED &&
        t.element >= TYPE_I8 &&
        t.element <= TYPE_U64 &&
        (t.flags & (TF_LINEAR | TF_OPTIONAL)) == 0 &&
        t.storage == 0 &&
        t.length_storage < 0 &&
        !t.holds_linear &&
        !life_holds(p, a.type_id) &&
        t.count > 0 &&
        t.count <= 2147483647 &&
        t.size == t.count * p.types[t.element].size;
}

// The incoming plain value cannot point into an empty buffer declared
// in this invocation. A destination parameter still needs caller pairing.
fn perf_local_pair(p: const Program&, input: i64, target: i64) -> bool {
    if target < 0 { return false; }
    let a = p.nodes[input];
    let b = p.nodes[target];
    if b.kind != N_NAME ||
        b.symbol < 0 ||
        b.type_id < 0 ||
        (b.flags & (F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE |
            F_REUSABLE | F_SYNTHETIC)) != 0 { return false; }
    let dst = p.symbols[b.symbol];
    if dst.flags != S_MUTABLE ||
        p.symbols[a.symbol].owner != dst.owner ||
        dst.node < 0 ||
        dst.type_id != b.type_id { return false; }
    let out = p.types[b.type_id];
    if out.kind != TY_ARRAY ||
        out.element != p.types[a.type_id].element ||
        (out.array_kind != A_LIMITED && out.array_kind != A_GROW) { return false; }
    let d = p.nodes[dst.node];
    if d.kind != N_VARIABLE ||
        d.symbol != b.symbol ||
        d.first >= 0 ||
        d.right < 0 ||
        (d.flags & (F_VAR | F_MULTI | F_SYNTHETIC | F_LINEAR_MOVE | F_REFERENCE | F_REUSABLE)) != F_VAR {
        return false;
    }
    let init = p.nodes[d.right];
    return init.kind == N_ARRAY &&
        init.type_id == b.type_id &&
        init.first < 0 &&
        init.right < 0 &&
        init.next < 0 &&
        (init.flags & (F_REUSABLE | F_LINEAR_MOVE)) == 0;
}

// check_array requires the exact count. Like cg_full_array_literal,
// additionally check the shape. Plain integer arguments construct a
// separate complete value, with no view into another argument.
fn perf_array_argument(p: const Program&, n: Node, fuel: i64&) -> bool {
    let bad = F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE |
        F_SYNTHETIC | F_DEFAULT;
    if (n.kind != N_ARRAY && n.kind != N_FILL) ||
        n.third >= 0 ||
        n.first < 0 ||
        (n.flags & (F_CHECKED | bad)) != F_CHECKED { return false; }
    let t = p.types[n.type_id];
    var count = 0;
    var at = n.first;
    while at >= 0 && fuel > 0 {
        fuel--;
        let value = p.nodes[at];
        if value.kind != N_INTEGER ||
            value.type_id != t.element ||
            (value.flags & (F_CHECKED | bad)) != F_CHECKED { return false; }
        count++;
        at = value.next;
    }
    if at >= 0 { return false; }
    if n.right < 0 {
        return n.kind == N_ARRAY && count == t.count;
    }
    let times = p.nodes[n.right];
    return count == 1 &&
        times.kind == N_INTEGER &&
        times.type_id == TYPE_I64 &&
        times.integer == t.count &&
        (times.flags & (F_CHECKED | bad)) == F_CHECKED;
}

// Resolve both arguments on exactly the same incoming call path. The
// usual region walk stops at a possibly borrowed parameter. Here we may
// still follow a plain, immutable fixed value. End at another formal,
// a normal named owner, or a fresh array literal. Do not invent a shared
// owner for temporaries or make this exception available to reads.
fn perf_value_region(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    input: i64,
    fresh: bool&,
    fuel: i64&
) -> PerfRegion {
    let ty = p.nodes[input].type_id;
    var at = input;
    var level = path.count;
    while at >= 0 && fuel > 0 {
        fuel--;
        let n = p.nodes[at];
        if n.type_id != ty { break; }
        if n.kind != N_NAME {
            fresh = perf_array_argument(p, n, fuel);
            break;
        }
        if n.symbol < 0 { break; }
        if (p.symbols[n.symbol].flags & S_PARAMETER) == 0 {
            return perf_region(p, x, PerfPath {}, at, fuel);
        }
        if !perf_value_parameter(p, at) { break; }
        if level == 0 {
            return PerfRegion { root: n.symbol };
        }
        level--;
        at = perf_actual(p, path.calls[level], n.symbol);
    }
    return PerfRegion {};
}

struct PerfGrowth {
    site: i64,
    target: i64,
    source: i64,
    resize: bool,
    local_pair: bool = false,
    value_input: bool = false,
    saved_slice: bool = false,
}

recursive fn perf_growth_paths(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    path: PerfPath,
    op: PerfGrowth,
    audit: PerfAudit&
) -> bool {
    if audit.fuel <= 0 { return false; }
    let dst = perf_region(p, x, path, op.target, audit.fuel);
    if dst.root < 0 {
        audit.reason = "unknown-storage";
        return false;
    }
    let site = if path.count == 0 { op.site } else { path.calls[0] };
    if op.resize &&
        !perf_unloaned(
            p,
            scopes,
            x,
            site,
            dst,
            audit.fuel,
            audit.ended,
            audit.separate_bindings,
            audit.blocker
        ) {
        audit.reason = "possible-loan";
        return false;
    }
    let param = perf_base_parameter(p, dst);
    var distinct = op.source < 0 ||
        op.local_pair &&
        path.count == 0 &&
        !param &&
        dst.root == p.nodes[op.target].symbol;
    if !distinct {
        var src = perf_region(p, x, path, op.source, audit.fuel);
        var fresh = false;
        if src.root == -1 && op.value_input && (param || path.count > 0) {
            src = perf_value_region(p, x, path, op.source, fresh, audit.fuel);
            if fresh || src.root >= 0 { audit.value_input = true; }
        }
        distinct = fresh || perf_separate(p, dst, src);
        // The saved slice is a borrow. A separate local owner or
        // disjoint fields suffice. Never use a collection of current
        // calls as proof that two borrowed parameters cannot overlap.
        if !distinct &&
            (op.saved_slice || !param || dst.root == src.root || !perf_base_parameter(p, src)) {
            audit.reason = "possible-overlap";
            audit.blocker = if path.count == 0 { p.nodes[op.source].token } else {
                p.nodes[site].token
            };
            return false;
        }
    }
    if !param || (distinct && !op.resize) {
        audit.paths++;
        return audit.fuel > 0;
    }
    var edge = perf_incoming(p, x, p.symbols[dst.root].owner);
    if edge < 0 || path.count >= path.calls.len {
        audit.reason = "open-caller";
        return false;
    }
    var followed = false;
    while edge >= 0 && audit.fuel > 0 {
        audit.fuel--;
        let call = x.callers[edge].id;
        if !perf_dead_arm(p, x, call) {
            let outer = perf_prepend(path, call);
            if !perf_growth_paths(p, scopes, x, outer, op, audit) { return false; }
            followed = true;
        }
        edge = x.callers[edge].next;
    }
    return followed && audit.fuel > 0;
}

fn perf_growth_safe(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    single_thread: bool,
    row: LintRow&
) -> bool {
    var audit = PerfAudit { reason: "unknown-storage" };
    let rule = row.rule;
    var op = PerfGrowth {
        site: row.site,
        target: row.evidence.receiver,
        source: row.evidence.input,
        resize: rule == "bounded-fill" ||
            rule == "fill-loop" ||
            rule == "multiple-fills" ||
            rule == "indexed-conversion" ||
            rule == "convert-push" ||
            rule == "bulk-push"
    };
    // Resolve only the immediate pair here. Two incoming arguments
    // can still alias and must go through the ordinary caller walk.
    op.value_input = rule == "bounded-append" && perf_value_parameter(p, op.source);
    op.local_pair = op.value_input && perf_local_pair(p, op.source, op.target);
    op.saved_slice = rule == "bounded-append" &&
        op.source >= 0 &&
        p.nodes[op.source].type_id >= 0 &&
        p.types[p.nodes[op.source].type_id].kind == TY_SLICE;
    var pair = -1;
    var other_input = -1;
    if rule == "append-concat" && op.site >= 0 {
        // Both original operands must remain valid as the destination
        // grows. They need not be separate from one another.
        let parent = p.nodes[op.site];
        let call = if parent.kind == N_VARIABLE { parent.right } else { op.site };
        if perf_call(p, call) {
            other_input = perf_second(p, call);
            if other_input >= 0 { op.source = p.nodes[call].first; }
        }
    }
    // A named bounded fill reads an immutable integer, never a
    // slice or array. Check destination loans exactly as for a literal.
    if rule == "bulk-push" || rule == "bounded-fill" { op.source = -1; }
    if rule == "contiguous-appends" && op.site >= 0 {
        let slice = perf_second(p, op.site);
        if slice >= 0 { op.source = p.nodes[slice].left; }
    }
    if rule == "multiple-fills" && op.site >= 0 {
        let head = p.nodes[p.nodes[p.nodes[op.site].right].first];
        op.target = head.first;
        pair = p.nodes[head.next].first;
        op.source = pair;
    }
    var ok = single_thread &&
        op.site >= 0 &&
        op.target >= 0 &&
        (op.source >= 0 || rule == "fill-loop" || rule == "bounded-fill" || rule == "bulk-push") &&
        perf_growth_paths(p, scopes, x, PerfPath {}, op, audit);
    if ok && other_input >= 0 {
        op.source = other_input;
        ok = perf_growth_paths(p, scopes, x, PerfPath {}, op, audit);
    }
    if ok && pair >= 0 {
        op.source = op.target;
        op.target = pair;
        ok = perf_growth_paths(p, scopes, x, PerfPath {}, op, audit);
    }
    if ok && audit.paths > 0 {
        row.evidence.paths = audit.paths;
        row.evidence.ownership = if pair >= 0 {
            "distinct destinations, no conflicting loan found"
        }
        else if other_input >= 0 {
            "both inputs separate from destination"
        }
        else if op.saved_slice {
            "fixed-length slice and destination in separate storage"
        }
        else if op.local_pair {
            "fixed value parameter and fresh local destination"
        }
        else if audit.value_input {
            "fixed value input separate on checked caller paths"
        }
        else if audit.separate_bindings {
            "checked mutable slice bindings separate from destination"
        }
        else if audit.ended {
            "prior views no longer live at growth"
        }
        else if op.resize { "no conflicting loan found" }
        else {
            "separate source and destination"
        };
        return true;
    }
    row.evidence.blocker = audit.blocker;
    row.evidence.skipped = if audit.fuel <= 0 { "analysis-limit" } else { audit.reason };
    row.detail = if op.resize {
        "No recommendation. A resize may invalidate a view even where repeated pushes are legal. The destination or its outstanding loans could not be resolved."
    } else {
        "No recommendation. The input may refer to the buffer being grown. A bulk copy needs separate storage."
    };
    return false;
}
