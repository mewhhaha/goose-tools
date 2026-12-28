// Follow a stored integer to its possible reads. This is a conservative
// cost veto, not a reaching-definition proof. A read before the store
// may observe it on the next iteration. Include every such use.
import performance.stores;
import performance.evidence;
import performance.holds;

// A value crossing a call boundary resumes at the same invocation.
// Keep possible but unconfirmed reads for cost vetoes only. Treating an
// earlier read as a reason to accelerate a later store is misleading.
struct PerfUse {
    id: i64,
    path: PerfPath = PerfPath {},
    witness: bool = true,
}

fn perf_use(v: PerfUse, id: i64, valid: bool = true) -> PerfUse {
    return PerfUse { id: id, path: v.path, witness: v.witness && valid };
}

fn perf_same_use(a: PerfUse, b: PerfUse) -> bool {
    if a.id != b.id || a.witness != b.witness || a.path.count != b.path.count { return false; }
    for i in a.path.count {
        if a.path.calls[i] != b.path.calls[i] { return false; }
    }
    return true;
}

// A caller can discard a result or overwrite it before the next read.
// A positive witness for a stored scalar must occur after the update.
// Include a read following the loop that contains the update.
fn perf_later_read(
    p: const Program&,
    x: const PerfContext&,
    write: i64,
    read: i64,
    fuel: i64&
) -> bool {
    var at = write;
    while at >= 0 && fuel > 0 {
        fuel--;
        let up = x.links[at].parent;
        if up < 0 { break; }
        let k = p.nodes[up].kind;
        if k == N_BLOCK {
            let used = perf_statement(p, x, read, up, fuel);
            if used >= 0 {
                var prev = x.links[used].previous;
                while prev >= 0 && fuel > 0 {
                    fuel--;
                    if prev == at { return true; }
                    prev = x.links[prev].previous;
                }
                return false;
            }
        }
        if k == N_FUNCTION || k == N_FUNCTION_VALUE || k == N_DEFER { break; }
        at = up;
    }
    return false;
}

// Only count a prior read as loop-carried when the same slot outlives
// a multi-iteration counted loop. A local created inside it is fresh.
fn perf_carried_read(
    p: const Program&,
    x: const PerfContext&,
    symbol: i64,
    write: i64,
    read: i64,
    fuel: i64&
) -> bool {
    let decl = p.symbols[symbol].node;
    var at = write;
    while at >= 0 && fuel > 0 {
        fuel--;
        let up = x.links[at].parent;
        if up < 0 { return false; }
        let n = p.nodes[up];
        if n.kind == N_FOR && n.left >= 0 && n.right == at {
            return perf_iterations(p, n.left) >= 2 &&
                perf_later_read(p, x, decl, up, fuel) &&
                perf_statement(p, x, read, at, fuel) >= 0;
        }
        if n.kind != N_BLOCK { return false; }
        at = up;
    }
    return false;
}

// Two distinct literal cells are disjoint. A dynamic subscript can
// supply a witness only if both reads use the same immutable name.
// Different unknown indices might still feed a long dependency.
fn perf_cell_relation(p: const Program&, x: const PerfContext&, a: i64, b: i64) -> i64 {
    if a < 0 || b < 0 { return 0; }
    let i = p.nodes[a];
    let j = p.nodes[b];
    let mask = F_FROM_END | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE;
    if ((i.flags | j.flags) & mask) != 0 { return 0; }
    if i.kind == N_INTEGER && j.kind == N_INTEGER {
        return if i.integer == j.integer { 1 } else { -1 };
    }
    if i.kind == N_NAME &&
        j.kind == N_NAME &&
        i.symbol >= 0 &&
        i.symbol == j.symbol &&
        !x.changed[i.symbol] &&
        (p.symbols[i.symbol].flags & ~S_PARAMETER) == 0 { return 1; }
    return 0;
}

struct PerfSlot {
    symbol: i64,
    field: i64 = -1,
    array: bool = false,
    write: i64,
    index: i64 = -1,
    path: PerfPath = PerfPath {},
}

// A member (including an implicit dereference of a reference parameter),
// a direct scalar local or an element of an ordinary fixed array. A table
// of pointers, a union, an escaping alias or a nested path is a barrier.
fn perf_written_slot(p: const Program&, write: i64) -> PerfSlot {
    let bad = PerfSlot { symbol: -1, write: write };
    let id = p.nodes[write].left;
    if id < 0 { return bad; }
    let n = p.nodes[id];
    if n.type_id < TYPE_BOOL ||
        n.type_id > TYPE_U64 ||
        (n.flags & (F_REFERENCE | F_LINEAR_MOVE | F_DISPATCH)) != 0 { return bad; }
    if n.kind == N_NAME && n.symbol >= 0 && p.symbols[n.symbol].type_id == n.type_id {
        return PerfSlot { symbol: n.symbol, write: write };
    }
    if n.kind != N_MEMBER && n.kind != N_INDEX { return bad; }
    let base = perf_unwrap(p, n.left);
    if base < 0 || p.nodes[base].kind != N_NAME || p.nodes[base].symbol < 0 { return bad; }
    let owner = p.nodes[base].symbol;
    if n.kind == N_INDEX {
        if n.right < 0 || (n.flags & F_FROM_END) != 0 { return bad; }
        let array = perf_receiver(p, n.left);
        if array < 0 { return bad; }
        let ty = p.types[array];
        if ty.kind != TY_ARRAY ||
            ty.array_kind != A_FIXED ||
            ty.element != n.type_id ||
            ty.storage != 0 { return bad; }
        return PerfSlot { symbol: owner, write: write, array: true, index: n.right };
    }
    if n.symbol < 0 ||
        p.nodes[n.symbol].kind != N_FIELD ||
        (p.nodes[n.symbol].flags & (F_REFERENCE | F_PAD | F_REUSABLE)) != 0 ||
        p.nodes[n.symbol].type_id != n.type_id { return bad; }
    return PerfSlot { symbol: owner, write: write, field: n.symbol };
}

// Two simple assignments in sibling arms cannot overwrite each
// other on the same invocation. Every other overwrite is a barrier.
fn perf_alternative_write(
    p: const Program&,
    x: const PerfContext&,
    first: i64,
    second: i64
) -> bool {
    if p.nodes[first].kind != N_ASSIGN || p.nodes[second].kind != N_ASSIGN { return false; }
    let left = x.links[first].parent;
    let right = x.links[second].parent;
    if left < 0 || right < 0 || left == right { return false; }
    let branch = x.links[left].parent;
    if branch < 0 || branch != x.links[right].parent { return false; }
    let n = p.nodes[branch];
    if n.kind != N_IF ||
        n.type_id != TYPE_VOID ||
        !(n.right == left && n.third == right || n.right == right && n.third == left) {
        return false;
    }
    let a = p.nodes[left];
    let b = p.nodes[right];
    return a.kind == N_BLOCK &&
        b.kind == N_BLOCK &&
        a.first == first &&
        b.first == second &&
        a.right < 0 &&
        b.right < 0 &&
        p.nodes[first].next < 0 &&
        p.nodes[second].next < 0;
}

// Index values can vary across a back edge. Check every element read
// of the fixed array. For fields, use the resolved declaration. A borrow
// of the aggregate is permitted only at the checked call into this path.
fn perf_direct_reads(
    p: const Program&,
    x: const PerfContext&,
    slot: PerfSlot,
    through: i64,
    pending: PerfUse[>..]&,
    fuel: i64&
) -> bool {
    if slot.symbol < 0 || fuel <= 0 { return false; }
    let s = p.symbols[slot.symbol];
    if s.node < 0 || s.type_id < 0 { return false; }
    let param = s.flags == S_PARAMETER;
    let aggregate = slot.array || slot.field >= 0;
    if param {
        if !aggregate || p.types[s.type_id].kind != TY_REF { return false; }
    } else {
        let d = p.nodes[s.node];
        if s.flags != S_MUTABLE ||
            d.kind != N_VARIABLE ||
            d.symbol != slot.symbol ||
            d.first >= 0 ||
            (d.flags & (F_REFERENCE | F_MULTI | F_SYNTHETIC |
                F_LINEAR_MOVE | F_REUSABLE)) != 0 ||
            life_is_ref(p, s.type_id) { return false; }
    }
    var edge = x.first_read[slot.symbol];
    while edge >= 0 && fuel > 0 {
        fuel--;
        var at = x.reads[edge].id;
        edge = x.reads[edge].next;
        if perf_dead_arm(p, x, at) { continue; }
        var witness = x.links[at].live;
        var up = x.links[at].parent;
        if up < 0 { return false; }
        if aggregate {
            if p.nodes[up].kind == N_UNARY &&
                (perf_unwrap(p, up) == at ||
                    p.nodes[up].integer == T_BITAND) {
                at = up;
                up = x.links[at].parent;
                if up < 0 { return false; }
            }
            if p.nodes[up].kind == N_CALL {
                if through >= 0 && up == slot.write && perf_actual(p, up, through) == at { continue; }
                if perf_builtin(p, up, 21) || perf_builtin(p, up, 22) { continue; }
                if !perf_builtin(p, up, 0) { return false; }
            } else {
                let v = p.nodes[up];
                if v.left != at || (v.flags & (F_LINEAR_MOVE | F_DISPATCH | F_REFERENCE)) != 0 {
                    return false;
                }
                if slot.array {
                    if v.kind != N_INDEX || (v.flags & F_FROM_END) != 0 { return false; }
                    let cell = perf_cell_relation(p, x, slot.index, v.right);
                    if cell < 0 { continue; }
                    if cell == 0 { witness = false; }
                } else {
                    if v.kind != N_MEMBER || v.symbol < 0 || p.nodes[v.symbol].kind != N_FIELD {
                        return false;
                    }
                    if v.symbol != slot.field { continue; }
                }
                at = up;
                up = x.links[at].parent;
                if up < 0 { return false; }
            }
        }
        let use = p.nodes[up];
        if use.kind == N_ASSIGN && use.left == at {
            // A second overwrite may kill the observed value. Compound
            // updates carry the dependency through to later reads.
            if up != slot.write &&
                (use.integer == T_ASSIGN || use.integer == T_DOTASSIGN) &&
                !perf_alternative_write(p, x, slot.write, up) {
                return false;
            }
            if use.integer == T_MODEQ || use.integer == T_DIVEQ {
                pending.push(PerfUse { id: at, path: slot.path, witness: false });
            }
            continue;
        }
        if use.kind == N_UNARY && use.integer == T_BITAND { return false; }
        if witness && !perf_later_read(p, x, slot.write, at, fuel) {
            witness = (!slot.array || p.nodes[slot.index].kind == N_INTEGER) &&
                perf_carried_read(p, x, slot.symbol, slot.write, at, fuel);
        }
        pending.push(PerfUse { id: at, path: slot.path, witness: witness });
    }
    return fuel > 0;
}

// Keep the actual argument paired with the checked call, even if a
// second call of this helper passes the same reference parameter.
fn perf_caller_slot(p: const Program&, slot: PerfSlot, call: i64) -> PerfSlot {
    let bad = PerfSlot { symbol: -1, write: call };
    var arg = perf_actual(p, call, slot.symbol);
    if arg < 0 { return bad; }
    if p.nodes[arg].kind == N_UNARY && p.nodes[arg].integer == T_BITAND {
        arg = p.nodes[arg].left;
    }
    if arg < 0 || p.nodes[arg].kind != N_NAME { return bad; }
    var dst = slot;
    dst.symbol = p.nodes[arg].symbol;
    dst.write = call;
    if slot.path.count > 0 { dst.path.count--; }
    return dst;
}

recursive fn perf_slot_reads(
    p: const Program&,
    x: const PerfContext&,
    slot: PerfSlot,
    through: i64,
    depth: i64,
    pending: PerfUse[>..]&,
    fuel: i64&
) -> bool {
    if depth <= 0 || slot.symbol < 0 || fuel <= 0 { return false; }
    if !perf_direct_reads(p, x, slot, through, pending, fuel) { return false; }
    let s = p.symbols[slot.symbol];
    let param = s.flags == S_PARAMETER;
    if !param { return fuel > 0; }
    var caller = perf_incoming(p, x, s.owner);
    var followed = false;
    while caller >= 0 && fuel > 0 {
        fuel--;
        let call = x.callers[caller].id;
        caller = x.callers[caller].next;
        let count = slot.path.count;
        if count > 0 && slot.path.calls[count - 1] != call { continue; }
        if perf_dead_caller(p, x, call, depth, fuel) { continue; }
        let dst = perf_caller_slot(p, slot, call);
        if !perf_slot_reads(p, x, dst, slot.symbol, depth - 1, pending, fuel) { return false; }
        followed = true;
    }
    return followed && fuel > 0;
}
