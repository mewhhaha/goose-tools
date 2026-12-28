// A second scan that exits immediately can be cheaper than an extra
// dependency on the first result. For byte searches, require a prefix
// that excludes the needle on every call, then rule out intervening
// writes to those very bytes with the same store walk as a wide load.
import performance.origin;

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

// A known target can end the search early. An unresolved formal can
// still be resolved against the same caller that supplies the slice.
struct PerfByteSource {
    value: i64 = -1,
    owner: i64 = -1,
    token: i64 = -1,
}

fn perf_byte_source(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    id: i64,
    fuel: i64&
) -> PerfByteSource {
    var from = PerfByteSource {};
    var at = id;
    var level = path.count;
    while at >= 0 && fuel > 0 {
        fuel--;
        let v = p.nodes[at];
        from.token = v.token;
        if (v.flags & (F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE | F_REFERENCE)) != 0 { return from; }
        if v.kind == N_INTEGER &&
            v.integer >= 0 &&
            v.integer <= 255 &&
            (v.type_id == TYPE_I64 || v.type_id == TYPE_U8) {
            from.value = v.integer;
            return from;
        }
        if v.kind != N_NAME || v.symbol < 0 || v.type_id != TYPE_U8 ||
            x.changed[v.symbol] { return from; }
        let s = p.symbols[v.symbol];
        if s.node < 0 || s.type_id != v.type_id { return from; }
        if s.flags == S_PARAMETER {
            if level == 0 {
                from.owner = s.owner;
                return from;
            }
            level--;
            at = perf_actual(p, path.calls[level], v.symbol);
            continue;
        }
        let d = p.nodes[s.node];
        if s.flags != 0 ||
            d.kind != N_VARIABLE ||
            d.symbol != v.symbol ||
            d.first >= 0 ||
            (d.flags & (F_VAR | F_MULTI | F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE)) != 0 { return from; }
        at = d.right;
    }
    return from;
}

// Resolve initializers by bound field identity, never source order.
// Only a record literal can lead to static contents. Do not follow
// copies or infer bytes from a field default.
fn perf_payload(p: const Program&, d: Node, r: PerfRegion, fuel: i64&) -> i64 {
    var at = d.right;
    if r.field < 0 { return at; }
    var depth = r.nesting;
    if depth < 0 { return -1; }
    var field = r.field;
    while fuel > 0 {
        fuel--;
        if at < 0 || p.nodes[at].kind != N_RECORD { return -1; }
        var part = p.nodes[at].first;
        while part >= 0 && p.nodes[part].symbol != field && fuel > 0 {
            fuel--;
            part = p.nodes[part].next;
        }
        if part < 0 || p.nodes[part].kind != N_BINDING || p.nodes[part].right < 0 { return -1; }
        at = p.nodes[part].right;
        if depth == 0 { return at; }
        depth--;
        field = r.inner[depth];
    }
    return -1;
}

// Initializers matter. A dynamic list can lower to separate store8s
// immediately before the widened read. Accept an empty builder or the
// integer-only subset of cg_try_const_array_copy on the pinned backend.
fn perf_initial_bytes(
    p: const Program&,
    at: i64,
    fuel: i64&
) -> bool {
    if at < 0 { return false; }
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

// Four candidate starts and a needle of up to 16 bytes require at
// most 19 bytes. The seed describes the initial contents only. Callers
// still have to exclude writes to every byte used by the proof.
struct PerfSeed {
    bytes: u8[19] = [0; 19],
    init: i64 = -1,
}

fn perf_fixed_seed(
    p: const Program&,
    at: i64,
    first: i64,
    width: i64,
    seed: PerfSeed&,
    fuel: i64&
) -> bool {
    if !perf_initial_bytes(p, at, fuel) { return false; }
    let init = p.nodes[at];
    let ty = p.types[init.type_id];
    if ty.array_kind != A_FIXED || first < 0 || first + width > ty.count { return false; }
    var child = init.first;
    var index = 0;
    while child >= 0 && fuel > 0 && index < first + width {
        fuel--;
        let v = p.nodes[child];
        if v.type_id != TYPE_U8 || v.integer < 0 || v.integer > 255 { return false; }
        if init.kind == N_FILL {
            for i in width {
                seed.bytes[i] = v.integer as! u8;
            }
            return true;
        }
        if index >= first {
            seed.bytes[index - first] = v.integer as! u8;
        }
        index++;
        child = v.next;
    }
    return index == first + width;
}

fn perf_seed(
    p: const Program&,
    x: const PerfContext&,
    r: PerfRegion,
    width: i64,
    seed: PerfSeed&,
    fuel: i64&
) -> bool {
    if width < 1 ||
        width > seed.bytes.len ||
        r.axis != -1 ||
        r.offset < r.inset { return false; }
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
            seed.bytes[i] = p.text[t.text_start + r.offset + i];
        }
        return true;
    }
    if r.root < 0 { return false; }
    let s = p.symbols[r.root];
    if s.node < 0 || s.type_id < 0 { return false; }
    let d = p.nodes[s.node];
    if r.field >= 0 {
        if r.nesting < 0 || r.nesting == 0 && !perf_byte_field(p, r.field) { return false; }
        let at = perf_payload(p, d, r, fuel);
        return perf_fixed_seed(p, at, r.offset - r.inset, width, seed, fuel);
    }
    if p.types[s.type_id].element != TYPE_U8 { return false; }
    if p.types[s.type_id].kind == TY_ARRAY && p.types[s.type_id].array_kind == A_FIXED {
        return perf_fixed_seed(p, d.right, r.offset, width, seed, fuel);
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
    let value = perf_byte_source(p, x, PerfPath {}, p.nodes[size].next, fuel).value;
    if value < 0 { return false; }
    for i in width { seed.bytes[i] = value as! u8; }
    seed.init = at;
    return true;
}

// Return the bytes which must stay unchanged, or -1. A boolean
// probe needs only a known prefix. For position across a write, protect
// through the first known hit, otherwise the entire checked extent.
// Do not stop at the edge of the small seed if a longer tail can vary.
fn perf_probe_width(
    p: const Program&,
    x: const PerfContext&,
    r: PerfRegion,
    q: i64,
    prefix: i64,
    span: i64,
    fuel: i64&,
    init: i64&
) -> i64 {
    var seed = PerfSeed {};
    let count = if span < 0 { prefix } else { min(span, seed.bytes.len) };
    if count < prefix || q < 0 || !perf_seed(p, x, r, count, seed, fuel) { return -1; }
    init = seed.init;
    for i in count {
        if seed.bytes[i] == q {
            return if i < prefix { -1 } else { i + 1 };
        }
    }
    return max(prefix, span);
}
