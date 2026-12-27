// A second scan that exits immediately can be cheaper than an extra
// dependency on the first result. For byte searches, require a prefix
// that excludes the needle on every call, then rule out intervening
// writes to those very bytes with the same store walk as a wide load.
import performance.origin;

fn perf_empty_declaration(p: const Program&, at: i64) -> bool {
    let n = p.nodes[at];
    if n.kind != N_VARIABLE ||
        n.right < 0 ||
        n.first >= 0 ||
        !perf_grow(p, n.type_id) ||
        (n.flags & (F_VAR | F_REFERENCE | F_LINEAR_MOVE | F_MULTI | F_SYNTHETIC | F_REUSABLE)) != F_VAR {
        return false;
    }
    let init = p.nodes[n.right];
    return init.kind == N_ARRAY &&
        init.first < 0 &&
        init.right < 0 &&
        init.third < 0 &&
        init.next < 0;
}

// Only a fresh allocation filled in bulk, never an in-place extension.
fn perf_bulk_seed_size(
    p: const Program&,
    x: const PerfContext&,
    at: i64,
    minimum: i64,
    fuel: i64&
) -> bool {
    if !perf_builtin(p, at, 28) && !perf_builtin(p, at, 25) { return false; }
    var prev = x.links[at].previous;
    let base = p.nodes[p.nodes[at].first];
    while prev >= 0 && p.nodes[prev].symbol != base.symbol {
        if !perf_empty_declaration(p, prev) || fuel <= 0 { return false; }
        fuel--;
        prev = x.links[prev].previous;
    }
    if prev < 0 { return false; }
    let d = p.nodes[prev];
    if base.kind != N_NAME ||
        d.kind != N_VARIABLE ||
        d.symbol != base.symbol ||
        d.right < 0 ||
        p.nodes[d.right].kind != N_ARRAY ||
        p.nodes[d.right].first >= 0 { return false; }
    let value = perf_second(p, at);
    let extent = if perf_builtin(p, at, 28) {
        perf_amount(p, x, value, at, 16, fuel)
    } else {
        perf_width(p, x, value, at, 16, fuel)
    };
    return extent.low >= minimum && extent.high >= extent.low;
}

fn perf_byte_value(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    id: i64,
    fuel: i64&
) -> i64 {
    var at = id;
    var level = path.count;
    while at >= 0 && fuel > 0 {
        fuel--;
        let v = p.nodes[at];
        if (v.flags & (F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE | F_REFERENCE)) != 0 { return -1; }
        if v.kind == N_INTEGER &&
            v.integer >= 0 &&
            v.integer <= 255 &&
            (v.type_id == TYPE_I64 || v.type_id == TYPE_U8) { return v.integer; }
        if v.kind != N_NAME || v.symbol < 0 || v.type_id != TYPE_U8 ||
            x.changed[v.symbol] { return -1; }
        let s = p.symbols[v.symbol];
        if s.node < 0 || s.type_id != v.type_id { return -1; }
        if s.flags == S_PARAMETER && level > 0 {
            level--;
            at = perf_actual(p, path.calls[level], v.symbol);
            continue;
        }
        let d = p.nodes[s.node];
        if s.flags != 0 ||
            d.kind != N_VARIABLE ||
            d.symbol != v.symbol ||
            d.first >= 0 ||
            (d.flags & (F_VAR | F_MULTI | F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE)) != 0 { return -1; }
        at = d.right;
    }
    return -1;
}

// Initializers matter. A dynamic list can lower to separate store8s
// immediately before the widened read. Accept an empty builder or the
// integer-only subset of cg_try_const_array_copy on the pinned backend.
fn perf_initial_bytes(
    p: const Program&,
    d: Node,
    field: i64,
    fuel: i64&
) -> bool {
    var at = d.right;
    if at < 0 { return false; }
    if field >= 0 {
        if p.nodes[at].kind != N_RECORD { return false; }
        var part = p.nodes[at].first;
        while part >= 0 && p.nodes[part].symbol != field && fuel > 0 {
            fuel--;
            part = p.nodes[part].next;
        }
        if part < 0 || p.nodes[part].kind != N_BINDING || p.nodes[part].right < 0 { return false; }
        at = p.nodes[part].right;
    }
    let n = p.nodes[at];
    if n.type_id < 0 || n.third >= 0 || (n.kind != N_ARRAY && n.kind != N_FILL) { return false; }
    let t = p.types[n.type_id];
    if t.kind != TY_ARRAY || t.element != TYPE_U8 || t.storage != 0 { return false; }
    if n.first < 0 {
        return n.kind == N_ARRAY && n.right < 0 && t.array_kind != A_FIXED;
    }
    if t.array_kind != A_FIXED || t.count < 4 { return false; }
    var child = n.first;
    var count = 0;
    while child >= 0 && fuel > 0 {
        fuel--;
        if p.nodes[child].kind != N_INTEGER { return false; }
        count++;
        child = p.nodes[child].next;
    }
    return count == (if n.right >= 0 { 1 } else { t.count }) && fuel > 0;
}

// The decoder and byte-search checks share the initializer contract.
// A completed fixed array literal has exactly the checked bytes below.
// Later mutations still have to pass the entire write-history walk.
fn perf_fixed_nonmatch(
    p: const Program&,
    d: Node,
    first: i64,
    width: i64,
    q: i64,
    fuel: i64&
) -> bool {
    if !perf_initial_bytes(p, d, -1, fuel) { return false; }
    let init = p.nodes[d.right];
    let ty = p.types[init.type_id];
    if ty.array_kind != A_FIXED || first < 0 || first + width > ty.count { return false; }
    var child = init.first;
    var index = 0;
    while child >= 0 && fuel > 0 && index < first + width {
        fuel--;
        let v = p.nodes[child];
        if v.type_id != TYPE_U8 || v.integer < 0 || v.integer > 255 { return false; }
        if init.kind == N_FILL { return v.integer != q; }
        if index >= first && v.integer == q { return false; }
        index++;
        child = v.next;
    }
    return index == first + width;
}

fn perf_excludes_byte(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    r: PerfRegion,
    input: i64,
    width: i64,
    fuel: i64&,
    seed: i64&
) -> bool {
    if input < 0 ||
        width < 1 ||
        r.axis != -1 ||
        r.offset < 0 ||
        r.field >= 0 { return false; }
    let q = perf_byte_value(p, x, path, p.nodes[input].next, fuel);
    if q < 0 { return false; }
    if r.literal >= 0 {
        let index = p.nodes[r.literal].token;
        if index < 0 { return false; }
        let t = p.tokens[index];
        // Inspect the decoded bytes. Escapes in the source spelling
        // and embedded NULs must not count as extra positions.
        if t.kind != T_STRLIT ||
            t.text_start < 0 ||
            t.text_len < r.offset + width ||
            t.text_start + t.text_len > p.text.len { return false; }
        for i in width {
            if p.text[t.text_start + r.offset + i] == q { return false; }
        }
        return true;
    }
    if r.root < 0 { return false; }
    let s = p.symbols[r.root];
    if s.node < 0 || s.type_id < 0 || p.types[s.type_id].element != TYPE_U8 { return false; }
    let d = p.nodes[s.node];
    if p.types[s.type_id].kind == TY_ARRAY && p.types[s.type_id].array_kind == A_FIXED {
        return perf_fixed_nonmatch(p, d, r.offset, width, q, fuel);
    }
    if !perf_empty_declaration(p, s.node) { return false; }
    var at = d.next;
    while at >= 0 && perf_empty_declaration(p, at) && fuel > 0 {
        fuel--;
        at = p.nodes[at].next;
    }
    if !perf_builtin(p, at, 28) ||
        p.nodes[p.nodes[at].first].symbol != r.root ||
        !perf_bulk_seed_size(p, x, at, r.offset + width, fuel) { return false; }
    let size = perf_second(p, at);
    if size < 0 || p.nodes[size].next < 0 { return false; }
    let value = perf_byte_value(p, x, PerfPath {}, p.nodes[size].next, fuel);
    if value < 0 || value == q { return false; }
    seed = at;
    return true;
}
