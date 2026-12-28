// A query replacement must remain correct even if a future caller
// passes two aliases. Never use observed call sites or sampled lengths
// as a semantic proof that an intervening write is harmless.
import performance.origin;
import performance.views;
import performance.transfers;

fn perf_binding_for(p: const Program&, x: const PerfContext&, call: i64) -> i64 {
    if call < 0 { return -1; }
    var id = x.links[call].parent;
    if id >= 0 && p.nodes[id].kind == N_BINARY { id = x.links[id].parent; }
    if id < 0 || p.nodes[id].kind != N_VARIABLE || p.nodes[id].symbol < 0 { return -1; }
    return id;
}

// Width comes only from the syntax of an already checked snapshot.
// A trapping slice operation remains in the source, before either read.
fn perf_snapshot_width(p: const Program&, view: PerfView) -> i64 {
    if view.root < 0 { return -1; }
    if view.high >= 0 { return view.high - view.low; }
    let s = p.symbols[view.root];
    if s.flags != 0 || s.node < 0 { return -1; }
    let d = p.nodes[s.node];
    if d.kind != N_VARIABLE || !perf_snapshot(p, d.right, s.owner) { return -1; }
    let n = p.nodes[d.right];
    if n.kind != N_SLICE || n.third < 0 { return -1; }
    let lo = if n.right < 0 { 0 } else { perf_endpoint(p, n.right) };
    return perf_endpoint(p, n.third) - lo - view.low;
}

// A forwarded slice with a checked finite end is its own snapshot.
// Keep its identity separate from the owner. perf_region independently
// follows that owner to place a store relative to the original bytes.
fn perf_query_view(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    owner: i64,
    fuel: i64&
) -> PerfView {
    var composed = perf_view(p, id, owner, true);
    if composed.returned < 0 { return composed; }
    let v = PerfView {};
    var call = composed.returned;
    if x.changed[composed.root] || x.changed[p.nodes[id].symbol] { return v; }
    for _i in 12 {
        if !perf_call(p, call) { return v; }
        let arg = p.nodes[call].first;
        let range = perf_return_view(p, x, call, arg, false, PerfViewBounds {}, 12, fuel);
        if range.root < 0 || fuel <= 0 ||
            !perf_compose_view(composed, range.low, range.high) { return v; }
        if composed.high >= 0 {
            return PerfView { root: p.nodes[id].symbol, high: composed.high - composed.low };
        }
        // A tail can inherit a finite end from its actual argument.
        // Do not infer this extent from one observed caller or a test.
        call = arg;
    }
    return v;
}

// Nested selections have already passed perf_embed at each step.
fn perf_inline_field(p: const Program&, r: PerfRegion) -> bool {
    return r.field < 0 || r.nesting > 0 || r.nesting == 0 && perf_byte_field(p, r.field);
}

// perf_region can use contextual estimates for cost vetoes. A query
// rewrite needs a source-level invariant under all future callers.
// Only a literal counted loop or literal half-open range can supply
// an induction variable for a semantic non-overlap proof.
fn perf_static_axis(p: const Program&, x: const PerfContext&, symbol: i64) -> bool {
    if symbol < 0 { return symbol == -1; }
    let s = p.symbols[symbol];
    if s.node < 0 || s.flags != 0 || x.changed[symbol] { return false; }
    let parent = x.links[s.node].parent;
    if parent < 0 { return false; }
    let loop_node = p.nodes[parent];
    if loop_node.kind != N_FOR ||
        loop_node.first != s.node ||
        loop_node.left < 0 ||
        (loop_node.flags & (F_DISPATCH | F_REFERENCE | F_SYNTHETIC)) != 0 { return false; }
    if perf_endpoint(p, loop_node.left) >= 0 { return true; }
    let range = p.nodes[loop_node.left];
    return range.kind == N_RANGE &&
        (range.flags & (F_INCLUSIVE | F_UNSIGNED |
            F_DISPATCH | F_SYNTHETIC | F_FROM_END | F_TO_END)) == 0 &&
        perf_endpoint(p, range.left) >= 0 &&
        perf_endpoint(p, range.right) >= 0;
}

// Can a single nonnegative term land in [lo, hi)? Clip before
// dividing so negative endpoints never change the rounding rule.
fn perf_term_hits(offsets: PerfOffsets, lo: i64, hi: i64) -> bool {
    if lo > offsets.upper || hi <= 0 { return false; }
    let first = (max(0, lo) + offsets.stride - 1) / offsets.stride;
    var last = min(offsets.upper, hi - 1) / offsets.stride;
    if offsets.mask >= 0 {
        // Find the greatest submask <= last. At its highest forbidden
        // set bit every submask with that prefix must choose zero.
        // Set all lower allowed bits. The maximum is now strictly below
        // last, and no submask with a smaller prefix could be greater.
        var bit = 1;
        while bit <= last / 2 { bit *= 2; }
        while bit > 0 {
            if (last & bit) != 0 && (offsets.mask & bit) == 0 {
                last = (last & offsets.mask) | (offsets.mask & (bit - 1));
                break;
            }
            bit /= 2;
        }
    }
    return last >= first;
}

// Is the entire half-open read window unreachable by the sum of two
// terms? Enumerate one axis, testing the other against the translated
// window. Treat both as independent even if they read the very same
// index. Any correlation can only remove pairs from this product.
fn perf_terms_miss(
    left: PerfOffsets,
    right: PerfOffsets,
    lo: i64,
    hi: i64,
    fuel: i64&
) -> bool {
    let smaller = left.upper / left.stride <= right.upper / right.stride;
    let a = if smaller { left } else { right };
    let b = if smaller { right } else { left };
    var i = a.upper / a.stride;
    while fuel > 0 {
        fuel--;
        let delta = a.stride * i;
        if perf_term_hits(b, lo - delta, hi - delta) { return false; }
        if i == 0 { return true; }
        // (i - 1) & mask is the next smaller submask. It clears
        // the lowest set bit and sets all allowed bits below it.
        i = if a.mask < 0 { i - 1 } else { (i - 1) & a.mask };
    }
    return false;
}

// The continuous envelope intersects the read. Both extremes of
// the independent product must be outside it. Require the terms to
// account for every byte of variation before refining that envelope.
fn perf_misses_window(
    p: const Program&,
    dst: PerfRegion,
    start: i64,
    width: i64,
    e: PerfEvidence&,
    fuel: i64&
) -> bool {
    if dst.axis != -1 ||
        dst.displacement < 0 ||
        dst.low != dst.offset ||
        width <= 0 ||
        start <= dst.low ||
        start + width > dst.high { return false; }
    let a = perf_index_offsets(p, dst.displacement);
    let extent = dst.high - dst.low;
    let lo = start - dst.low;
    let hi = lo + width;
    if a.upper <= 0 || a.stride <= 0 || extent > PERF_SPREAD_LIMIT { return false; }
    if dst.other_displacement < 0 {
        if a.upper != extent || perf_term_hits(a, lo, hi) { return false; }
    } else {
        let b = perf_index_offsets(p, dst.other_displacement);
        if b.upper <= 0 ||
            b.stride <= 0 ||
            a.upper + b.upper != extent ||
            !perf_terms_miss(a, b, lo, hi, fuel) { return false; }
    }
    e.store_term = dst.displacement;
    e.store_other = dst.other_displacement;
    return true;
}

// A plain byte store can touch a disjoint allocation, or a byte before
// or after a checked view of the same parameter. Keep its evaluation,
// bounds check, store and position, including on failure.
fn perf_gap_clear(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    call: i64,
    hash_store: bool,
    e: PerfEvidence&,
    fuel: i64&
) -> bool {
    let target = p.nodes[site].left;
    // A later failure must never inherit an earlier store's bounds.
    e.read_start = -1;
    e.store_term = -1;
    e.store_other = -1;
    let dst = perf_region(p, x, path, target, fuel, hash_store);
    if dst.root < 0 ||
        x.changed[dst.root] ||
        !perf_inline_field(p, dst) ||
        !perf_static_axis(p, x, dst.axis) { return false; }
    let owner = p.symbols[dst.root].owner;
    if owner < 0 { return false; }
    var arg = p.nodes[call].first;
    while arg >= 0 && fuel > 0 {
        fuel--;
        let n = p.nodes[arg];
        if n.type_id != TYPE_U8 {
            let view = perf_query_view(p, x, arg, owner, fuel);
            if view.root < 0 { return false; }
            let src = perf_region(p, x, PerfPath {}, arg, fuel);
            if src.root < 0 ||
                !perf_inline_field(p, src) ||
                src.axis != -1 ||
                p.symbols[src.root].owner != owner ||
                x.changed[src.root] { return false; }
            if !perf_separate(p, src, dst) {
                if src.root != dst.root || src.field != dst.field { return false; }
                let width = perf_snapshot_width(p, view);
                let conflict = dst.high >= src.offset && (width < 0 || dst.low - src.offset < width);
                if width > 0 && (conflict || hash_store) {
                    e.read_start = src.offset;
                    e.read_end = src.offset + width;
                    e.store_start = dst.low;
                    e.store_end = dst.high + 1;
                    if conflict && dst.low >= e.read_start && dst.high < e.read_end {
                        e.skipped = "overlapping-store";
                    }
                }
                if conflict &&
                    (!hash_store || !perf_misses_window(p, dst, src.offset, width, e, fuel)) {
                    return false;
                }
            }
        }
        arg = n.next;
    }
    return fuel > 0;
}

// Descend from this statement to each store. Never look outwards to
// infer that the enclosing function's parameters cannot alias.
fn perf_gap_stores(
    p: const Program&,
    x: const PerfContext&,
    owner: i64,
    site: i64,
    hash_store: bool,
    e: PerfEvidence&,
    calls: i64&,
    fuel: i64&
) -> i64 {
    if perf_plain_store(p, site) {
        return if perf_gap_clear(p, x, PerfPath {}, site, e.query, hash_store, e, fuel) { 1 } else { -1 };
    }
    var path = PerfPath {};
    var at = perf_store_helper(p, site, owner, path);
    if at < 0 || path.count > 1 && !hash_store { return -1; }
    calls += path.count;
    var count = 0;
    while at >= 0 {
        if !perf_gap_clear(p, x, path, at, e.query, hash_store, e, fuel) { return -1; }
        count++;
        at = p.nodes[at].next;
    }
    return count;
}

fn perf_same_bytes(p: const Program&, x: const PerfContext&, row: LintRow&) -> bool {
    let a = perf_binding_for(p, x, row.evidence.query);
    let b = perf_binding_for(p, x, row.evidence.also);
    if a < 0 || b < 0 || x.links[a].parent < 0 || x.links[a].parent != x.links[b].parent {
        return false;
    }
    var at = p.nodes[a].next;
    var fuel = 512;
    let owner = p.symbols[p.nodes[a].symbol].owner;
    let input = row.evidence.input;
    let view = if row.rule == "duplicate-hash" {
        perf_view(p, input, owner, true)
    } else { PerfView {} };
    if view.returned >= 0 {
        let other = p.nodes[row.evidence.also].first;
        if other < 0 { return false; }
        // A shared return value permits two names only if composition
        // selects the same relative interval. Require the complete
        // storage walk as well, including exposure checks on each
        // intermediate descriptor. Keep both sets of slice checks.
        if p.nodes[other].symbol != view.root || p.nodes[input].symbol != view.root {
            let second = perf_view(p, other, owner, true);
            if second.root != view.root ||
                second.returned != view.returned ||
                second.low != view.low ||
                second.high != view.high { return false; }
            let left = perf_region(p, x, PerfPath {}, input, fuel);
            let right = perf_region(p, x, PerfPath {}, other, fuel);
            if left.root < 0 ||
                left.root != right.root ||
                left.field != right.field ||
                left.axis != -1 ||
                right.axis != -1 ||
                left.offset != right.offset ||
                !left.returned_view ||
                !right.returned_view {
                return false;
            }
        }
        let v = perf_query_view(p, x, input, owner, fuel);
        if v.root < 0 { return false; }
        let width = perf_snapshot_width(p, v);
        row.evidence.minimum = width;
        row.evidence.threshold = 25;
        row.evidence.metric = "bytes in the returned hash input";
        if width < 25 {
            row.evidence.skipped = "short-input";
            row.detail = "No edit. A returned window of at most 24 bytes takes the short hash path. Sharing a short hash can lengthen the dependency chain.";
            return false;
        }
        row.evidence.ownership = if p.nodes[other].symbol == view.root &&
            p.nodes[input].symbol == view.root {
            "same immutable returned slice binding"
        } else {
            "same byte window of one immutable returned slice"
        };
    }
    var count = 0;
    var calls = 0;
    for _i in 8 {
        if at == b {
            if count > 0 {
                // One interval cannot describe several unrelated writes.
                if count > 1 { row.evidence.read_start = -1; }
                row.evidence.disjoint = count;
                row.evidence.store_calls = calls;
                row.evidence.ownership = "intervening byte stores outside all input ranges";
            }
            return true;
        }
        if at < 0 { return false; }
        if p.nodes[at].kind != N_VARIABLE {
            let stores = perf_gap_stores(
                p,
                x,
                owner,
                at,
                row.rule == "duplicate-hash",
                row.evidence,
                calls,
                fuel
            );
            if stores < 0 {
                row.evidence.blocker = p.nodes[at].token;
                row.evidence.ownership = "";
                if row.evidence.skipped.len == 0 {
                    row.evidence.skipped = if fuel <= 0 { "analysis-limit" } else {
                        "possible-overlap"
                    };
                }
                row.detail = if row.evidence.skipped == "overlapping-store" {
                    "No edit. A write between the two queries targets the bytes being read. The earlier result may be stale."
                } else {
                    "No edit. A write between the two queries might reach an input. An earlier result cannot safely replace the later read without proving separation."
                };
                return false;
            }
            count += stores;
        }
        at = p.nodes[at].next;
    }
    return false;
}
