// Resolve the storage, separately from the checked place used for edits.
// Two different names can designate the same byte, even in different frames.
import performance.extent;
import performance.transfers;

// Paths are outermost first so a checked argument can be resolved
// outwards and effects of a nested helper can be followed inwards.
fn perf_prepend(path: PerfPath, call: i64) -> PerfPath {
    var outer = path;
    for i in path.count {
        outer.calls[path.count - i] = path.calls[path.count - i - 1];
    }
    outer.calls[0] = call;
    outer.count++;
    return outer;
}

struct PerfRegion {
    // -1 unknown. -2 a string literal in immutable storage.
    root: i64 = -1,
    literal: i64 = -1,
    // Preserve the fact that a slice crossed a return boundary, even
    // when the exact storage and displacement can be recovered.
    returned_view: bool = false,
    field: i64 = -1,
    // Outermost field above, nested field declarations innermost
    // first below. Offsets and store bounds are relative to the
    // outermost field. A negative depth marks an unsupported path.
    inner: i64[6] = [0; 6],
    nesting: i64 = 0,
    inset: i64 = 0,
    // At most one stable induction variable plus a constant. -1 means
    // absolute, -2 an unknown offset within this owner.
    axis: i64 = -1,
    offset: i64 = 0,
    low: i64 = 0,
    high: i64 = 0,
    // Address spread is cost evidence only. It never gives
    // disjointness or an exact byte offset.
    spread: i64 = 0,
    scattered_at: i64 = -1,
    // Up to two bounded terms for exact hash-store separation.
    // A third term leaves only the continuous envelope. Other
    // address and cost queries never consult either node.
    displacement: i64 = -1,
    other_displacement: i64 = -1,
}

let PERF_SPREAD_LIMIT: i64 = 4095;

fn perf_base_parameter(p: const Program&, r: PerfRegion) -> bool {
    return r.root >= 0 && (p.symbols[r.root].flags & S_PARAMETER) != 0;
}

// Remember the checked node behind each nonzero displacement. The
// order of collection can differ from the source order across slices.
fn perf_add_displacement(p: const Program&, id: i64, r: PerfRegion&) -> bool {
    let upper = perf_index_offsets(p, id).upper;
    if upper < 0 || upper > PERF_SPREAD_LIMIT || upper > 2147483647 - r.high {
        return false;
    }
    if upper == 0 { return true; }
    if r.low == r.high { r.displacement = id; }
    else if r.displacement >= 0 && r.other_displacement < 0 {
        r.other_displacement = id;
    } else {
        r.displacement = -1;
        r.other_displacement = -1;
    }
    r.high += upper;
    return true;
}

fn perf_byte_index(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    id: i64,
    region: PerfRegion&,
    fuel: i64&,
    bound_store: bool
) -> bool {
    if id < 0 { return true; }
    var cursor = id;
    var level = path.count;
    while cursor >= 0 && fuel > 0 {
        fuel--;
        let n = p.nodes[cursor];
        if n.type_id != TYPE_I64 ||
            (n.flags & (F_LINEAR_MOVE | F_DISPATCH | F_FROM_END | F_SYNTHETIC | F_UNSIGNED)) != 0 {
            return false;
        }
        if bound_store && region.axis == -1 && perf_index_pair(p, cursor) {
            if !perf_add_displacement(p, n.right, region) { return false; }
            cursor = n.left;
            continue;
        }
        if n.kind == N_INTEGER || n.kind == N_BINARY && n.integer == T_PLUS && n.right >= 0 {
            let first = bound_store && n.kind == N_BINARY && perf_endpoint(p, n.left) >= 0;
            let k = if n.kind == N_INTEGER { n }
            else if first { p.nodes[n.left] } else { p.nodes[n.right] };
            if k.kind != N_INTEGER || k.integer < 0 || k.integer > 2147483647 - region.high {
                return false;
            }
            region.offset += k.integer;
            region.low += k.integer;
            region.high += k.integer;
            if n.kind == N_INTEGER { return true; }
            cursor = if first { n.right } else { n.left };
            continue;
        }
        // For the intervening store of a repeated hash, keep the full
        // interval and the checked nodes behind varying offsets.
        // Its low end is zero even for negative inputs. Cost callers
        // still see an opaque displacement and cannot use it as an address.
        if bound_store &&
            region.axis == -1 &&
            n.kind == N_BINARY &&
            (n.integer == T_BITAND || n.integer == T_MOD || n.integer == T_MUL) {
            return perf_add_displacement(p, cursor, region);
        }
        // A successful subscript is nonnegative. For a literal
        // mask or positive modulus, bound its maximum contribution
        // independently of the left operand, including across views.
        if n.kind == N_BINARY &&
            n.right >= 0 &&
            (n.integer == T_BITAND || n.integer == T_MOD) &&
            region.axis < 0 {
            let k = p.nodes[n.right];
            if k.kind != N_INTEGER || k.integer < 0 ||
                (n.integer == T_MOD && k.integer == 0) { return false; }
            let delta = if n.integer == T_MOD { k.integer - 1 } else { k.integer };
            if delta > PERF_SPREAD_LIMIT - region.spread { return false; }
            region.spread += delta;
            region.axis = -2;
            return true;
        }
        if n.kind != N_NAME || n.symbol < 0 || x.changed[n.symbol] { return false; }
        let s = p.symbols[n.symbol];
        if s.node < 0 || s.type_id != TYPE_I64 { return false; }
        if s.flags == S_PARAMETER && level > 0 {
            level--;
            cursor = perf_actual(p, path.calls[level], n.symbol);
            continue;
        }
        let decl = p.nodes[s.node];
        if s.flags != 0 { return false; }
        if decl.kind == N_VARIABLE &&
            decl.symbol == n.symbol &&
            decl.first < 0 &&
            (decl.flags & (F_REFERENCE | F_LINEAR_MOVE | F_REUSABLE)) == 0 {
            cursor = decl.right;
            continue;
        }
        if decl.kind != N_BINDING || region.axis != -1 { return false; }
        let bounds = perf_amount(p, x, cursor, s.node, 16, fuel);
        if bounds.high < bounds.low || bounds.high > 2147483647 - region.high { return false; }
        region.axis = n.symbol;
        region.low += bounds.low;
        region.high += bounds.high;
        return true;
    }
    return false;
}

// check_layout_fields records packed byte offsets. Each step must
// enter an ordinary inline struct and stay in bounds. A descriptor,
// a pointer slot in a root record, or an offset following a variable
// length field is never a displacement into the byte payload.
fn perf_byte_field(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let field = p.nodes[id];
    if field.kind != N_FIELD ||
        field.type_id < 0 ||
        field.symbol < 0 ||
        (field.flags & (F_REFERENCE | F_PAD | F_REUSABLE)) != 0 { return false; }
    let t = p.types[field.type_id];
    let owner = p.symbols[field.symbol].owner;
    return owner >= 0 &&
        p.nodes[owner].kind == N_STRUCT &&
        (p.nodes[owner].flags & (F_ROOT | F_VARIABLE_MODE)) == 0 &&
        t.kind == TY_ARRAY &&
        t.array_kind == A_FIXED &&
        t.storage == 0 &&
        t.element == TYPE_U8 &&
        t.size == t.count;
}

fn perf_embed(p: const Program&, r: PerfRegion&, outer: i64) -> bool {
    if r.nesting < 0 ||
        r.nesting >= r.inner.len ||
        r.nesting == 0 &&
        !perf_byte_field(p, r.field) { return false; }
    let f = p.nodes[outer];
    let child = p.nodes[r.field];
    if f.type_id < 0 || f.symbol < 0 || child.symbol < 0 || child.type_id < 0 { return false; }
    let owner = p.symbols[f.symbol].owner;
    let t = p.types[f.type_id];
    let delta = child.integer;
    if owner < 0 ||
        p.nodes[owner].kind != N_STRUCT ||
        (p.nodes[owner].flags & (F_ROOT | F_VARIABLE_MODE)) != 0 ||
        t.kind != TY_STRUCT ||
        t.declaration < 0 ||
        t.declaration != p.symbols[child.symbol].owner ||
        t.storage != 0 ||
        t.holds_linear ||
        t.length_storage >= 0 ||
        t.size <= 0 ||
        t.size > 2147483647 ||
        delta < 0 ||
        delta > t.size ||
        p.types[child.type_id].size > t.size - delta ||
        delta > 2147483647 - r.high { return false; }
    r.inner[r.nesting] = r.field;
    r.nesting++;
    r.inset += delta;
    r.offset += delta;
    r.low += delta;
    r.high += delta;
    return true;
}

fn perf_region(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    id: i64,
    fuel: i64&,
    bound_store: bool = false
) -> PerfRegion {
    let unknown = PerfRegion {};
    var r = PerfRegion {};
    var cursor = id;
    var level = path.count;
    var expected = -1;
    while cursor >= 0 && fuel > 0 {
        fuel--;
        let n = p.nodes[cursor];
        if n.type_id < 0 ||
            (n.flags & (F_DISPATCH | F_LINEAR_MOVE | F_REUSABLE | F_FROM_END | F_TO_END)) != 0 {
            return unknown;
        }
        let ty = p.types[n.type_id];
        if (ty.flags & (TF_LINEAR | TF_OPTIONAL)) != 0 ||
            ty.holds_linear ||
            ty.storage != 0 ||
            ty.length_storage >= 0 &&
            !(ty.kind == TY_ARRAY && ty.array_kind == A_LIMITED && !ty.length_explicit) {
            return unknown;
        }
        if n.kind == N_STRING {
            r.root = -2;
            r.literal = cursor;
            return r;
        }
        if n.kind == N_UNARY && (n.integer == T_MUL || n.integer == T_BITAND) {
            cursor = n.left;
            continue;
        }
        if n.kind == N_CALL && ty.kind == TY_SLICE {
            let view = perf_return_view(p, x, cursor, n.first, true, PerfViewBounds {}, 12, fuel);
            if view.root < 0 { return unknown; }
            let delta = view.low;
            r.returned_view = true;
            let actual = perf_receiver(p, n.first);
            if actual < 0 { return unknown; }
            let input = p.types[actual];
            if (input.kind != TY_ARRAY && input.kind != TY_SLICE) ||
                input.element != ty.element ||
                input.storage != 0 { return unknown; }
            // The one validated argument is in this frame, even when
            // the forwarding helper itself delegates to a second one.
            if ty.element != TYPE_U8 || r.field >= 0 || delta > 2147483647 - r.high {
                r.axis = -2;
                r.scattered_at = n.token;
            } else {
                r.offset += delta;
                r.low += delta;
                r.high += delta;
            }
            cursor = n.first;
            continue;
        }
        if n.kind == N_SLICE || n.kind == N_INDEX {
            if n.left < 0 { return unknown; }
            let base = perf_receiver(p, n.left);
            if base < 0 { return unknown; }
            // Indexing a table of descriptors crosses an indirection.
            // The table's owner is not the selected view's byte owner.
            let element = p.types[base].element;
            if element < 0 || (n.kind == N_INDEX && life_is_ref(p, element)) { return unknown; }
            // Keep storage identity even if the offset is opaque. Never
            // use an element count as a byte offset for a wider type.
            var here = path;
            here.count = level;
            if p.types[base].element != TYPE_U8 ||
                r.field >= 0 ||
                !perf_byte_index(p, x, here, n.right, r, fuel, bound_store) {
                r.axis = -2;
                r.scattered_at = if n.right < 0 { n.token } else { p.nodes[n.right].token };
            }
            cursor = n.left;
            continue;
        }
        if n.kind == N_MEMBER {
            if n.symbol < 0 ||
                p.nodes[n.symbol].kind != N_FIELD ||
                (p.nodes[n.symbol].flags & (F_REFERENCE | F_PAD | F_REUSABLE)) != 0 ||
                life_is_ref(p, n.type_id) ||
                life_is_ref(p, p.nodes[n.symbol].type_id) { return unknown; }
            if r.field >= 0 && !perf_embed(p, r, n.symbol) {
                r.nesting = -1;
                r.axis = -2;
                r.scattered_at = n.token;
            }
            r.field = n.symbol;
            cursor = n.left;
            continue;
        }
        if n.kind != N_NAME || n.symbol < 0 { return unknown; }
        let s = p.symbols[n.symbol];
        if s.node < 0 || s.type_id != n.type_id ||
            (s.flags & ~(S_MUTABLE | S_PARAMETER)) != 0 { return unknown; }
        if (s.flags & S_PARAMETER) != 0 {
            if x.changed[n.symbol] || expected >= 0 && expected != n.symbol { return unknown; }
            if level == 0 {
                r.root = n.symbol;
                return r;
            }
            level--;
            expected = -1;
            cursor = perf_actual(p, path.calls[level], n.symbol);
            continue;
        }
        let d = p.nodes[s.node];
        if d.kind != N_VARIABLE ||
            d.symbol != n.symbol ||
            d.first >= 0 ||
            (d.flags & (F_REUSABLE | F_REFERENCE | F_LINEAR_MOVE | F_MULTI | F_SYNTHETIC)) != 0 {
            return unknown;
        }
        if life_is_ref(p, n.type_id) {
            if d.right < 0 || x.changed[n.symbol] || p.nodes[d.right].next >= 0 { return unknown; }
            if s.provenance >= 0 {
                let owner = perf_root_proof(p, n.symbol);
                if owner < 0 || expected >= 0 && expected != owner { return unknown; }
                expected = owner;
            }
            // A parameter-derived view often has no exported local proof.
            // Trace its actual checked initializer and require a closed
            // caller path. No union, opaque return, or mutable rebind.
            cursor = d.right;
            continue;
        }
        if expected >= 0 && expected != n.symbol { return unknown; }
        if ty.kind != TY_ARRAY && ty.kind != TY_STRUCT { return unknown; }
        if d.right < 0 ||
            (p.nodes[d.right].kind != N_ARRAY &&
                p.nodes[d.right].kind != N_FILL &&
                p.nodes[d.right].kind != N_RECORD) {
            return unknown;
        }
        r.root = n.symbol;
        return r;
    }
    return unknown;
}

fn perf_disjoint_fields(p: const Program&, a: i64, b: i64) -> bool {
    if a < 0 || b < 0 || a == b { return false; }
    let left = p.nodes[a];
    let right = p.nodes[b];
    if left.symbol < 0 ||
        right.symbol < 0 ||
        left.type_id < 0 ||
        right.type_id < 0 ||
        p.symbols[left.symbol].owner != p.symbols[right.symbol].owner ||
        left.integer < 0 ||
        right.integer < 0 { return false; }
    let owner = p.symbols[left.symbol].owner;
    if owner < 0 || p.nodes[owner].kind != N_STRUCT { return false; }
    // check_layout_fields gives each root component its own storage.
    // The recorded offsets index pointer slots, not the backing arrays.
    // cg_root_layouts lays those components out later for direct Wasm.
    if (p.nodes[owner].flags & F_ROOT) != 0 {
        return left.integer != right.integer &&
            p.types[left.type_id].kind == TY_ARRAY &&
            p.types[right.type_id].kind == TY_ARRAY;
    }
    // Use the layout in the checked field nodes. Bit fields, padding,
    // indirection and unusual storage never establish disjointness.
    if (p.nodes[owner].flags & F_VARIABLE_MODE) != 0 { return false; }
    let m = p.types[left.type_id].size;
    let n = p.types[right.type_id].size;
    return m > 0 &&
        n > 0 &&
        (m <= right.integer - left.integer || n <= left.integer - right.integer);
}

fn perf_separate(p: const Program&, a: PerfRegion, b: PerfRegion) -> bool {
    if a.root == -2 || b.root == -2 { return true; }
    if a.root < 0 || b.root < 0 { return false; }
    if a.root == b.root {
        return perf_disjoint_fields(p, a.field, b.field);
    }
    // Two formal parameters can alias. A freshly declared local owner
    // and an input of the same invocation have different backing storage.
    return !(perf_base_parameter(p, a) && perf_base_parameter(p, b));
}

fn perf_byte_hazard(
    p: const Program&,
    read: PerfRegion,
    width: i64,
    write: PerfRegion,
    carried: i64
) -> bool {
    if perf_separate(p, read, write) { return false; }
    if read.root < 0 ||
        read.root != write.root ||
        read.field != write.field ||
        read.axis == -2 ||
        write.axis == -2 { return true; }
    if write.high < read.low || write.low >= read.high + width { return false; }
    if read.axis != write.axis { return true; }
    if carried < 0 || read.axis < 0 {
        return write.offset >= read.offset && write.offset < read.offset + width;
    }
    // The only safe cross-iteration relation recognized here is a plain
    // increasing for index. Prior writes at i+k are behind the current
    // read at i+j when k <= j. A higher store can hit a later iteration.
    let loop_node = p.nodes[carried];
    return loop_node.kind != N_FOR ||
        loop_node.first < 0 ||
        p.nodes[loop_node.first].symbol != read.axis ||
        write.offset > read.offset;
}

// Distinct inline arrays can have matching offsets within a page.
// Root components, descriptors and packed storage do not supply a
// usable displacement between their backing arrays.
fn perf_inline_base(p: const Program&, r: PerfRegion) -> i64 {
    if r.root < 0 || r.field < 0 { return -1; }
    let n = p.nodes[r.field];
    if n.kind != N_FIELD ||
        n.integer < 0 ||
        n.integer > 2147483647 ||
        n.type_id < 0 ||
        n.symbol < 0 { return -1; }
    let owner = p.symbols[n.symbol].owner;
    let base = p.symbols[r.root].type_id;
    if owner < 0 ||
        base < 0 ||
        p.types[base].declaration != owner ||
        p.nodes[owner].kind != N_STRUCT ||
        (p.nodes[owner].flags & F_ROOT) != 0 { return -1; }
    if r.nesting > 0 { return n.integer; }
    if !perf_byte_field(p, r.field) { return -1; }
    return n.integer;
}

// A cost veto only, after proving byte separation. Absolute addresses
// are unnecessary for asking if two offsets *within one owner* can
// agree modulo 4096. Use a constant delta for a shared induction index,
// including the immediately preceding iteration. Do not invent a
// collision thousands of iterations ago by crossing independent ranges.
fn perf_page_hazard(
    p: const Program&,
    read: PerfRegion,
    width: i64,
    write: PerfRegion,
    carried: i64,
    read_base: i64&,
    write_base: i64&
) -> bool {
    if read.root < 0 || write.root != read.root ||
        read.axis == -2 || write.axis == -2 { return false; }
    if read.field != write.field {
        read_base = perf_inline_base(p, read);
        write_base = perf_inline_base(p, write);
        if read_base < 0 || write_base < 0 { return false; }
    }
    let gap = write_base - read_base;
    if read.axis == write.axis {
        var delta = gap + write.offset - read.offset;
        if carried >= 0 && read.axis >= 0 {
            let loop_node = p.nodes[carried];
            if loop_node.kind == N_FOR &&
                loop_node.first >= 0 &&
                p.nodes[loop_node.first].symbol == read.axis { delta--; }
        }
        return (delta & 4095) < width;
    }
    let low = gap + write.low - read.high;
    let high = gap + write.high - read.low;
    let residue = low & 4095;
    return residue < width || high - low >= 4096 - residue;
}
