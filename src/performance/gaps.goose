// A query replacement must remain correct even if a future caller
// passes two aliases. Never use observed call sites or sampled lengths
// as a semantic proof that an intervening write is harmless.
import performance.origin;
import performance.views;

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

fn perf_inline_field(p: const Program&, id: i64) -> bool {
    if id < 0 { return true; }
    let field = p.nodes[id];
    if field.kind != N_FIELD || field.type_id < 0 || field.symbol < 0 { return false; }
    let t = p.types[field.type_id];
    // Never use a descriptor's offset to separate two backing stores.
    let owner = p.symbols[field.symbol].owner;
    return owner >= 0 &&
        (p.nodes[owner].flags & F_ROOT) == 0 &&
        t.kind == TY_ARRAY &&
        t.array_kind == A_FIXED &&
        t.storage == 0 &&
        t.element == TYPE_U8;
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

// A plain byte store can touch a disjoint allocation, or a byte before
// or after a checked view of the same parameter. Keep its evaluation,
// bounds check, store and position, including on failure.
fn perf_gap_clear(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    call: i64,
    e: PerfEvidence&,
    fuel: i64&
) -> bool {
    let target = p.nodes[site].left;
    let dst = perf_region(p, x, path, target, fuel);
    if dst.root < 0 ||
        x.changed[dst.root] ||
        !perf_inline_field(p, dst.field) ||
        !perf_static_axis(p, x, dst.axis) { return false; }
    let owner = p.symbols[dst.root].owner;
    if owner < 0 { return false; }
    var arg = p.nodes[call].first;
    while arg >= 0 && fuel > 0 {
        fuel--;
        let n = p.nodes[arg];
        if n.type_id != TYPE_U8 {
            let view = perf_view(p, arg, owner);
            if view.root < 0 { return false; }
            let src = perf_region(p, x, PerfPath {}, arg, fuel);
            if src.root < 0 ||
                !perf_inline_field(p, src.field) ||
                src.axis != -1 ||
                p.symbols[src.root].owner != owner ||
                x.changed[src.root] { return false; }
            if !perf_separate(p, src, dst) {
                if src.root != dst.root || src.field != dst.field { return false; }
                let width = perf_snapshot_width(p, view);
                if dst.high >= src.offset && (width < 0 || dst.low - src.offset < width) {
                    if width > 0 {
                        e.read_start = src.offset;
                        e.read_end = src.offset + width;
                        e.store_start = dst.low;
                        e.store_end = dst.high + 1;
                        if dst.low >= e.read_start && dst.high < e.read_end {
                            e.skipped = "overlapping-store";
                        }
                    }
                    return false;
                }
            }
        }
        arg = n.next;
    }
    return fuel > 0;
}

// Use only the immediate, fully inspected call in this statement
// list. Stop at this caller's parameters, even when today's callers
// of the enclosing function would resolve them to distinct objects.
fn perf_gap_stores(
    p: const Program&,
    x: const PerfContext&,
    owner: i64,
    site: i64,
    e: PerfEvidence&,
    fuel: i64&
) -> i64 {
    if perf_plain_store(p, site) {
        return if perf_gap_clear(p, x, PerfPath {}, site, e.query, e, fuel) { 1 } else { -1 };
    }
    var at = perf_store_helper(p, site, owner);
    if at < 0 { return -1; }
    let path = perf_prepend(PerfPath {}, site);
    var count = 0;
    while at >= 0 {
        if !perf_gap_clear(p, x, path, at, e.query, e, fuel) { return -1; }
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
    var count = 0;
    var calls = 0;
    for _i in 8 {
        if at == b {
            if count > 0 {
                row.evidence.disjoint = count;
                row.evidence.store_calls = calls;
                row.evidence.ownership = "intervening byte stores outside all input ranges";
            }
            return true;
        }
        if at < 0 { return false; }
        if p.nodes[at].kind != N_VARIABLE {
            let owner = p.symbols[p.nodes[a].symbol].owner;
            let stores = perf_gap_stores(p, x, owner, at, row.evidence, fuel);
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
            if p.nodes[at].kind == N_CALL { calls++; }
        }
        at = p.nodes[at].next;
    }
    return false;
}
