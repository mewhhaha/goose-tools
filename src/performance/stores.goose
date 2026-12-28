// Wide loads can stall behind a narrower, partially overlapping store.
// Work backwards to the owner, inspecting every branch and loop back
// edge and descending into helpers with the actual argument mapping.
import performance.traffic;

struct PerfRead {
    region: PerfRegion,
    width: i64,
    carried: i64 = -1,
    seed: i64 = -1,
    wide: bool = false,
    // Nonnegative only when counting refill traffic. Reuse the same
    // effect walk, actual arguments and alias checks as a read hazard.
    visits: i64 = -1,
}

struct PerfAudit {
    fuel: i64 = 16384,
    paths: i64 = 0,
    ended: bool = false,
    separate_bindings: bool = false,
    value_input: bool = false,
    blocker: i64 = -1,
    reason: const u8[:] = "unknown-effect",
    read_start: i64 = -1,
    read_end: i64 = -1,
    store_start: i64 = -1,
    store_end: i64 = -1,
    carried: bool = false,
    requested: i64 = -1,
    competing: i64 = 0,
    other_blocker: i64 = -1,
    variable_path: i64 = -1,
    competing_work: i64 = -1,
    feedback: i64 = -1,
    destination: i64 = -1,
    another_destination: i64 = -1,
    scalar_writes: i64 = 0,
    repeated_update: i64 = -1,
    indexed_work: i64 = -1,
    expressions: i64 = 0,
    expression_blocker: i64 = -1,
}

// A disjoint store cannot clobber the receiver. Its cost still
// competes with the reset. Keep these two vetoes distinguishable.
fn perf_count_write(
    p: const Program&,
    read: PerfRead,
    dst: PerfRegion,
    count: i64,
    token: i64,
    audit: PerfAudit&
) -> bool {
    if !perf_separate(p, read.region, dst) {
        return perf_requested(read.visits, count, token, audit.requested, audit.blocker);
    }
    if perf_requested(read.visits, count, token, audit.competing, audit.other_blocker) {
        return true;
    }
    audit.competing = -1;
    return false;
}

// A call in a helper whose only invocations are in literal dead arms
// cannot witness a store or introduce a competing use. Unknown roots,
// escaped functions and exhausted budgets never count as dead.
recursive fn perf_dead_caller(
    p: const Program&,
    x: const PerfContext&,
    site: i64,
    depth: i64,
    fuel: i64&
) -> bool {
    if depth <= 0 || fuel <= 0 || site < 0 { return false; }
    if perf_dead_arm(p, x, site) { return true; }
    var at = site;
    while at >= 0 && fuel > 0 {
        fuel--;
        at = x.links[at].parent;
        if at < 0 { return false; }
        let k = p.nodes[at].kind;
        if k == N_FUNCTION_VALUE { return false; }
        if k != N_FUNCTION { continue; }
        let edge = perf_incoming(p, x, at);
        if edge < 0 { return false; }
        var caller = edge;
        while caller >= 0 && fuel > 0 {
            fuel--;
            if !perf_dead_caller(p, x, x.callers[caller].id, depth - 1, fuel) { return false; }
            caller = x.callers[caller].next;
        }
        return fuel > 0;
    }
    return false;
}

// Removing a reset saves very little. While walking the checked
// iteration, record control flow and competing costs even when they
// cannot affect the receiver. Keep visiting to establish write bounds.
fn perf_iteration_cost(p: const Program&, n: Node, query: bool, audit: PerfAudit&) {
    let k = n.kind;
    if audit.variable_path < 0 &&
        (
            k == N_IF &&
            perf_literal_arm(p, n) < 0 ||
            k == N_BINARY &&
            (n.integer == T_ANDAND || n.integer == T_OROR) ||
            k == N_CONTINUE ||
            k == N_BREAK ||
            k == N_DEFER
        ) {
        audit.variable_path = n.token;
    }
    // Even without a read of an earlier result, keeping multiple
    // scalar destinations live can make this small edit lose time.
    // A long chain of writes to the same binding can also cost
    // more after removing the reset. Track destinations and write
    // count separately, per iteration and per actual call path.
    if k == N_ASSIGN && audit.another_destination < 0 {
        let target = p.nodes[n.left];
        if target.kind == N_NAME &&
            target.symbol >= 0 &&
            target.type_id >= TYPE_BOOL &&
            target.type_id <= TYPE_F64 {
            audit.scalar_writes++;
            if audit.scalar_writes > 2 && audit.repeated_update < 0 {
                audit.repeated_update = target.token;
            }
            if audit.destination < 0 {
                audit.destination = target.symbol;
            }
            else if target.symbol != audit.destination {
                audit.another_destination = target.token;
            }
        }
    }
    if k == N_INDEX && audit.indexed_work < 0 { audit.indexed_work = n.token; }
    if perf_reset_expression(p, n) {
        audit.expressions++;
        if audit.expressions > PERF_RESET_EXPRESSIONS && audit.expression_blocker < 0 {
            audit.expression_blocker = n.token;
        }
    }
    if audit.competing_work >= 0 { return; }
    if (k == N_BINARY || k == N_ASSIGN) &&
        perf_divides(p, n) ||
        k == N_ARRAY ||
        k == N_FILL ||
        query {
        audit.competing_work = n.token;
    }
    if k == N_CALL && n.symbol >= 0 {
        let s = p.symbols[n.symbol];
        if (s.flags & S_BUILTIN) != 0 && (s.index == 0 || s.index == 3) {
            audit.competing_work = n.token;
        }
    }
}

recursive fn perf_call_clear(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    read: PerfRead,
    id: i64,
    depth: i64,
    audit: PerfAudit&
) -> bool {
    let n = p.nodes[id];
    if n.symbol < 0 || n.third >= 0 { return false; }
    // Only the exact call already validated by perf_query. Arguments
    // have been walked independently, even on a known read-only call.
    if x.links[id].query { return true; }
    let s = p.symbols[n.symbol];
    if (s.flags & S_BUILTIN) != 0 {
        if s.index == 21 || s.index == 22 || s.index == 3 { return true; }
        if s.index == 0 { return perf_print_values(p, n); }
        if n.first < 0 || s.index < 24 || s.index > 29 { return false; }
        let dst = perf_region(p, x, path, n.first, audit.fuel);
        if read.visits >= 0 {
            let count = perf_transfer_size(p, x, id, s.index, audit.fuel);
            return perf_count_write(p, read, dst, count, n.token, audit);
        }
        if perf_separate(p, read.region, dst) { return true; }
        // A byte search only needs the known contents of its first
        // four bytes. A wide load also needs to avoid short scalar
        // stores. Only skip the exact initializer proved for a search.
        if id == read.seed || perf_bulk_seed_size(p, x, id, 16, audit.fuel) { return true; }
        audit.reason = "possible-overlap";
        audit.blocker = n.token;
        return false;
    }
    if (s.flags & (S_EXTERN | S_FUNCTION)) != S_FUNCTION ||
        s.node < 0 ||
        path.count >= path.calls.len { return false; }
    let f = p.nodes[s.node];
    if f.kind != N_FUNCTION ||
        f.right < 0 ||
        (f.flags & (F_CHECKED | F_RECURSIVE | F_CORO | F_TRUSTED | F_CHECKFREE | F_CAPTURE)) != F_CHECKED {
        return false;
    }
    var inner = path;
    inner.calls[inner.count] = id;
    inner.count++;
    return perf_store_clear(p, x, inner, read, f.right, depth - 1, audit);
}

fn perf_target_clear(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    read: PerfRead,
    id: i64,
    audit: PerfAudit&
) -> bool {
    if id < 0 { return false; }
    let target = p.nodes[id];
    // Ordinary scalar locals have their own slots. A reference, a loop
    // reference binding or a field is not such a local.
    if target.kind == N_NAME &&
        target.symbol >= 0 &&
        target.type_id >= TYPE_BOOL &&
        target.type_id <= TYPE_F64 {
        let s = p.symbols[target.symbol];
        if s.node >= 0 &&
            s.type_id == target.type_id &&
            p.nodes[s.node].kind == N_VARIABLE &&
            (p.nodes[s.node].flags & F_REFERENCE) == 0 { return true; }
    }
    let dst = perf_region(p, x, path, id, audit.fuel);
    if read.visits >= 0 {
        if target.kind != N_INDEX ||
            target.type_id < TYPE_BOOL ||
            target.type_id > TYPE_F64 { return false; }
        return perf_count_write(p, read, dst, 1, target.token, audit);
    }
    let byte = target.type_id == TYPE_U8 ||
        target.type_id >= 0 &&
        p.types[target.type_id].kind == TY_REF &&
        p.types[target.type_id].element == TYPE_U8;
    let possible = if byte {
        perf_byte_hazard(p, read.region, read.width, dst, read.carried)
    } else {
        !perf_separate(p, read.region, dst)
    };
    var src_base = 0;
    var dst_base = 0;
    let src = read.region;
    let page = !possible &&
        byte &&
        read.wide &&
        perf_page_hazard(p, src, read.width, dst, read.carried, src_base, dst_base);
    // Even disjoint bytes can lose time on a hot two-byte read when
    // both views cross return boundaries. Restrict this empirical veto
    // to the repeated store/load pair. Preserve stronger alias evidence.
    let pair = !possible &&
        byte &&
        read.wide &&
        read.width == 2 &&
        read.carried >= 0 &&
        src.returned_view &&
        dst.returned_view &&
        src.root >= 0 &&
        src.root == dst.root &&
        src.field == dst.field;
    if !possible && !page && !pair { return true; }
    // These are enclosing intervals, never a claim that every address
    // in the interval is touched, or that a stall is inevitable.
    if byte &&
        src.root >= 0 &&
        dst.root == src.root &&
        (src.field == dst.field || !possible) &&
        src.axis != -2 &&
        dst.axis != -2 {
        audit.read_start = src_base + src.low;
        audit.read_end = src_base + src.high + read.width;
        audit.store_start = dst_base + dst.low;
        audit.store_end = dst_base + dst.high + 1;
        audit.carried = read.carried >= 0;
    }
    audit.reason = if page { "page-offset" } else if pair { "paired-views" }
    else if dst.root < 0 { "unknown-storage" } else {
        "possible-overlap"
    };
    return false;
}

recursive fn perf_store_clear(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    read: PerfRead,
    id: i64,
    depth: i64,
    audit: PerfAudit&
) -> bool {
    if id < 0 { return true; }
    if depth <= 0 || audit.fuel <= 0 { return false; }
    audit.fuel--;
    let n = p.nodes[id];
    if (n.flags & (F_DISPATCH | F_LINEAR_MOVE | F_RETURN_MOVE | F_REUSABLE)) != 0 { return false; }
    let k = n.kind;
    if read.visits > 0 {
        perf_iteration_cost(p, n, x.links[id].query, audit);
        if audit.feedback < 0 && perf_feedback(p, x, id) { audit.feedback = n.token; }
    }
    if k == N_INTEGER ||
        k == N_BOOL ||
        k == N_NAME ||
        k == N_FLOAT ||
        k == N_NULL ||
        k == N_STRING ||
        k == N_CONTINUE ||
        k == N_EMPTY { return true; }
    if k == N_BLOCK ||
        k == N_VARIABLE ||
        k == N_CALL ||
        k == N_RETURN ||
        k == N_ARRAY ||
        k == N_FILL ||
        k == N_TUPLE ||
        k == N_RECORD {
        // [value; count] and [..capacity] can run code in any of
        // three positions. The value is in the ordinary element list.
        if (k == N_ARRAY || k == N_FILL) &&
            (!perf_store_clear(p, x, path, read, n.right, depth - 1, audit) ||
                !perf_store_clear(p, x, path, read, n.third, depth - 1, audit)) { return false; }
        var a = if k == N_VARIABLE { n.right } else { n.first };
        while a >= 0 {
            if !perf_store_clear(p, x, path, read, a, depth - 1, audit) { return false; }
            a = p.nodes[a].next;
        }
        if k == N_CALL {
            let ok = perf_call_clear(p, x, path, read, id, depth, audit);
            if !ok && audit.blocker < 0 { audit.blocker = n.token; }
            return ok;
        }
        return k != N_BLOCK || perf_store_clear(p, x, path, read, n.right, depth - 1, audit);
    }
    if k == N_BINDING || k == N_DEFER {
        return perf_store_clear(p, x, path, read, n.right, depth - 1, audit);
    }
    if read.visits >= 0 && (k == N_WHILE || k == N_LOOP || k == N_FOR) {
        // A loop may contribute no writes but still dominate the reset.
        let count = perf_loop_count(p, x, id, audit.fuel);
        if read.visits > 0 && audit.competing_work < 0 &&
            (count.high < 0 || count.high > 1) {
            audit.competing_work = n.token;
        }
        var inner = read;
        inner.visits = perf_product(read.visits, count.high);
        let control = if k == N_FOR { read } else { inner };
        return perf_store_clear(p, x, path, control, n.left, depth - 1, audit) &&
            perf_store_clear(p, x, path, inner, n.right, depth - 1, audit);
    }
    if k == N_ASSIGN {
        if !perf_target_clear(p, x, path, read, n.left, audit) {
            audit.blocker = n.token;
            return false;
        }
    } else if k == N_UNARY ||
        k == N_MEMBER ||
        k == N_CAST ||
        k == N_EXPR_STMT ||
        k == N_BREAK {
        return perf_store_clear(p, x, path, read, n.left, depth - 1, audit);
    } else if k != N_BINARY &&
        k != N_INDEX &&
        k != N_SLICE &&
        k != N_RANGE &&
        k != N_IF &&
        k != N_FOR &&
        k != N_WHILE &&
        k != N_LOOP {
        return false;
    }
    if !perf_store_clear(p, x, path, read, n.left, depth - 1, audit) { return false; }
    let arm = perf_literal_arm(p, n);
    if arm != 0 && !perf_store_clear(p, x, path, read, n.right, depth - 1, audit) { return false; }
    return (k != N_IF && k != N_SLICE) ||
        arm == 1 ||
        perf_store_clear(p, x, path, read, n.third, depth - 1, audit);
}

// Walk to the containing function, accounting for sibling effects. Scan
// the whole body on a back edge, including statements after the use.
// A guard, a print or a declaration between a store and a load is no fence.
fn perf_prefix_clear(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    read: PerfRead,
    site: i64,
    audit: PerfAudit&
) -> bool {
    var at = site;
    if p.nodes[at].kind == N_CALL {
        var arg = p.nodes[at].first;
        while arg >= 0 {
            if !perf_store_clear(p, x, path, read, arg, 32, audit) { return false; }
            arg = p.nodes[arg].next;
        }
    }
    while at >= 0 && audit.fuel > 0 {
        audit.fuel--;
        let edge = x.links[at];
        if edge.parent < 0 { return false; }
        let parent = p.nodes[edge.parent];
        let k = parent.kind;
        if k == N_FUNCTION { return true; }
        if k == N_BLOCK {
            var prev = edge.previous;
            while prev >= 0 {
                let stmt = p.nodes[prev];
                if stmt.kind == N_VARIABLE && stmt.symbol == read.region.root {
                    let bytes = perf_payload(p, stmt, read.region, audit.fuel);
                    if perf_initial_bytes(p, bytes, audit.fuel) { return true; }
                    audit.reason = "initializer-stores";
                    audit.blocker = stmt.token;
                    return false;
                }
                if !perf_store_clear(p, x, path, read, prev, 40, audit) { return false; }
                prev = x.links[prev].previous;
            }
        } else if k == N_FOR || k == N_WHILE || k == N_LOOP {
            if at != parent.left || k != N_FOR {
                var prior = read;
                prior.carried = edge.parent;
                if !perf_store_clear(p, x, path, prior, edge.parent, 40, audit) { return false; }
            }
        } else if k == N_IF {
            if at != parent.left && !perf_store_clear(p, x, path, read, parent.left, 32, audit) {
                return false;
            }
        } else if k == N_VARIABLE ||
            k == N_CALL ||
            k == N_RETURN ||
            k == N_TUPLE ||
            k == N_ARRAY ||
            k == N_FILL {
            if k == N_ARRAY || k == N_FILL {
                if at != parent.right && !perf_store_clear(
                    p,
                    x,
                    path,
                    read,
                    parent.right,
                    32,
                    audit
                ) { return false; }
                if at != parent.third && !perf_store_clear(
                    p,
                    x,
                    path,
                    read,
                    parent.third,
                    32,
                    audit
                ) { return false; }
            }
            var arg = if k == N_VARIABLE { parent.right } else { parent.first };
            while arg >= 0 {
                if arg != at && !perf_store_clear(p, x, path, read, arg, 32, audit) {
                    return false;
                }
                arg = p.nodes[arg].next;
            }
        } else if k == N_BINARY || k == N_ASSIGN || k == N_INDEX {
            let other = if at == parent.left { parent.right } else { parent.left };
            if !perf_store_clear(p, x, path, read, other, 32, audit) { return false; }
        } else if k != N_CAST && k != N_UNARY && k != N_EXPR_STMT && k != N_MEMBER {
            return false;
        }
        at = edge.parent;
    }
    return false;
}

// Check the read in every enclosing frame. A literal cannot be the
// target of a store, even when both arguments use the same literal.
fn perf_read_unchanged(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    read: PerfRead,
    at: i64,
    audit: PerfAudit&
) -> bool {
    if read.region.literal >= 0 { return true; }
    if read.region.root < 0 || perf_base_parameter(p, read.region) { return false; }
    var current = path;
    var site = at;
    loop {
        if !perf_prefix_clear(p, x, current, read, site, audit) { return false; }
        if current.count == 0 { break; }
        current.count--;
        site = current.calls[current.count];
    }
    return audit.fuel > 0;
}

recursive fn perf_read_paths(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    row: LintRow,
    audit: PerfAudit&,
    span: i64 = -1
) -> bool {
    if audit.fuel <= 0 { return false; }
    let region = perf_region(p, x, path, row.evidence.input, audit.fuel);
    if region.root == -1 {
        audit.reason = "unknown-storage";
        return false;
    }
    if perf_base_parameter(p, region) {
        let owner = p.symbols[region.root].owner;
        var edge = perf_incoming(p, x, owner);
        if edge < 0 || path.count >= path.calls.len {
            audit.reason = "open-caller";
            return false;
        }
        var followed = false;
        while edge >= 0 {
            let call = x.callers[edge].id;
            if !perf_dead_caller(p, x, call, path.calls.len - path.count, audit.fuel) {
                let outer = perf_prepend(path, call);
                if !perf_read_paths(p, x, outer, row, audit, span) { return false; }
                followed = true;
            }
            edge = x.callers[edge].next;
        }
        return followed;
    }
    let probe = row.evidence.query >= 0;
    var seed = -1;
    let width = if probe {
        let input = row.evidence.input;
        if input < 0 { return false; }
        let target = perf_byte_source(p, x, path, p.nodes[input].next, audit.fuel);
        perf_probe_width(
            p,
            x,
            region,
            target.value,
            row.evidence.threshold,
            span,
            audit.fuel,
            seed
        )
    } else { row.evidence.operations };
    if probe && width < 0 {
        audit.reason = "early-hit";
        if region.literal >= 0 {
            audit.blocker = p.nodes[region.literal].token;
        } else if path.count > 0 {
            audit.blocker = p.nodes[path.calls[0]].token;
        } else if region.root >= 0 && p.symbols[region.root].node >= 0 {
            audit.blocker = p.nodes[p.symbols[region.root].node].token;
        }
        return false;
    }
    let read = PerfRead { region: region, width: width, seed: seed, wide: !probe };
    let site = if probe { row.evidence.query } else { row.site };
    if !perf_read_unchanged(p, x, path, read, site, audit) { return false; }
    if read.wide && width == 2 && region.scattered_at >= 0 {
        audit.reason = "scattered-load";
        audit.blocker = region.scattered_at;
        return false;
    }
    audit.paths++;
    return audit.fuel > 0;
}

fn perf_store_evidence(audit: PerfAudit, e: PerfEvidence&) {
    e.blocker = audit.blocker;
    if audit.read_start < 0 { return; }
    e.read_start = audit.read_start;
    e.read_end = audit.read_end;
    e.store_start = audit.store_start;
    e.store_end = audit.store_end;
    e.back_edge = audit.carried;
    e.ownership = if audit.reason == "page-offset" {
        "disjoint accesses within one owner can share an offset modulo 4096"
    } else if audit.reason == "paired-views" {
        "disjoint read and store through two returned views of one buffer in a loop"
    } else if audit.carried {
        "possible overlap in the same storage across loop iterations"
    } else {
        "possible overlap in the same storage"
    };
}

fn perf_read_cost(p: const Program&, x: const PerfContext&, row: LintRow&) -> bool {
    var audit = PerfAudit {};
    if perf_read_paths(p, x, PerfPath {}, row, audit) && audit.paths > 0 {
        row.evidence.paths = audit.paths;
        return true;
    }
    perf_store_evidence(audit, row.evidence);
    row.evidence.skipped = if audit.fuel <= 0 { "analysis-limit" } else { audit.reason };
    if row.evidence.skipped == "scattered-load" {
        row.evidence.metric = "maximum irregular displacement in bytes";
        row.evidence.ceiling = PERF_SPREAD_LIMIT;
        row.detail = "No edit. A two-byte load has lost time on scattered reads. Could not establish a fixed offset, a simple increasing index or a small displacement window on every path.";
        return false;
    }
    row.detail = if audit.reason == "paired-views" {
        "No edit. A two-byte load and a byte store use separate ranges of the same buffer through returned views in a loop. Combining the loads saved one read but increased elapsed time in some x86-64 runs."
    } else if audit.reason == "page-offset" {
        "No edit. The write and read are disjoint, but bytes can have matching offsets within 4 KiB pages. Wide loads lost time in this pattern on x86-64."
    } else {
        "No edit. A wide load can stall behind a smaller overlapping store. Storage, write order and disjointness could not all be established on every path."
    };
    return false;
}
