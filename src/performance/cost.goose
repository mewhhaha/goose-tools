// A matching rewrite can preserve every value and still lose time.
// Gate the recommendation separately, before making even a preview.
// These policy margins come from matched Wasm/AOT controls, not proofs
// about cycles, cache state or the user's workload.
import performance.ownership;
import performance.consumers;
import performance.gaps;
import performance.trim_cost;
import performance.removal;

fn perf_predecessor(p: const Program&, x: const PerfContext&, site: i64) -> i64 {
    let edge = x.links[site];
    if edge.parent < 0 { return -1; }
    let parent = p.nodes[edge.parent];
    if parent.kind == N_BLOCK { return edge.previous; }
    if parent.kind == N_RETURN && (parent.flags & F_IMPLICIT_RETURN) != 0 {
        return x.links[edge.parent].previous;
    }
    return -1;
}

// A length check proves safety inside a branch. It cannot prove that
// the branch ever succeeds. Establish a separate bound before evaluating
// the condition. Earlier batches may each consume their entire count.
fn perf_before_guard(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    root: i64,
    fuel: i64&
) -> PerfBounds {
    var at = id;
    var spent = 0;
    while fuel > 0 {
        fuel--;
        let previous = perf_predecessor(p, x, at);
        if previous < 0 { break; }
        let arm = p.nodes[previous];
        if arm.kind != N_IF ||
            arm.third >= 0 ||
            arm.right < 0 ||
            !perf_keeps_length(p, x, arm.left, 16, fuel) { break; }
        let body = p.nodes[arm.right];
        if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { break; }
        var item = body.first;
        var count = 0;
        while item >= 0 && fuel > 0 {
            fuel--;
            let d = perf_discard(p, item);
            if d.count <= 0 ||
                d.count > PERF_MAX - count ||
                !perf_same_place(p, root, p.nodes[item].first) { break; }
            count += d.count;
            item = p.nodes[item].next;
        }
        if item >= 0 || spent > PERF_MAX - count { break; }
        spent += count;
        at = previous;
    }
    let b = perf_width(p, x, root, at, 24, fuel);
    if b.high < b.low || fuel <= 0 { return PerfBounds {}; }
    return PerfBounds { low: max(0, b.low - spent), high: b.high };
}

fn perf_guard_cost(p: const Program&, x: const PerfContext&, row: LintRow&, fuel: i64&) -> bool {
    let n = row.site;
    if n < 0 { return false; }
    var branch = perf_predecessor(p, x, n);
    let enter = branch < 0;
    if enter {
        let suite = x.links[n].parent;
        if suite < 0 || p.nodes[suite].kind != N_BLOCK { return false; }
        branch = x.links[suite].parent;
        if branch < 0 || p.nodes[branch].right != suite { return false; }
    } else if p.nodes[branch].kind != N_IF {
        // A successful preceding load or store can supply the bound
        // without adding a condition on whether the batch runs.
        return true;
    }
    let control = p.nodes[branch];
    if control.kind != N_IF && control.kind != N_WHILE || control.left < 0 { return false; }
    let test = p.nodes[control.left];
    let receiver = row.evidence.receiver;
    if test.kind != N_BINARY || test.integer == T_ANDAND || receiver < 0 { return false; }
    let required = perf_guard_floor(p, control.left, receiver, enter);
    if required <= 0 || required < row.expression { return false; }
    let width = perf_before_guard(p, x, branch, receiver, fuel);
    row.evidence.metric = "elements before the guard";
    row.evidence.minimum = if width.high >= width.low { width.low } else { -1 };
    row.evidence.maximum = if width.high > width.low && width.high < PERF_MAX { width.high } else { -1 };
    row.evidence.threshold = required;
    if width.high < width.low || width.low < required || fuel <= 0 { return false; }
    // A lower bound alone cannot prove equality.
    if test.integer == T_EQ || test.integer == T_NEQ {
        return width.low == required && width.high == required;
    }
    return true;
}

fn perf_minimum_work(
    p: const Program&,
    x: const PerfContext&,
    row: LintRow,
    fuel: i64&
) -> i64 {
    let site = row.site;
    if site < 0 { return -1; }
    let n = p.nodes[site];
    let receiver = row.evidence.receiver;
    if n.left < 0 || receiver < 0 { return -1; }
    let seq = p.nodes[n.left];
    if row.rule == "counted-pop" && row.evidence.iterations > 0 {
        return row.evidence.iterations;
    }
    let width = perf_width(p, x, receiver, site, 28, fuel);
    if width.low > width.high { return -1; }
    var top = width.low;
    var limit = -1;
    if row.rule == "shift-right" {
        if seq.left < 0 || p.nodes[seq.left].symbol < 0 { return -1; }
        let counter = p.symbols[p.nodes[seq.left].symbol].node;
        if counter < 0 || perf_predecessor(p, x, site) != counter { return -1; }
        let init = p.nodes[counter].right;
        if init < 0 { return -1; }
        let initial = perf_amount(p, x, init, counter, 28, fuel);
        if initial.high < initial.low { return -1; }
        let v = p.nodes[init];
        let last = v.kind == N_BINARY &&
            v.integer == T_MINUS &&
            perf_builtin(p, v.left, 21) &&
            perf_number(p, v.right, 1) &&
            perf_same_place(p, p.nodes[v.left].first, receiver);
        if !last && initial.high >= width.low { return -1; }
        top = initial.low;
        limit = seq.right;
    } else if row.rule == "shift-left" {
        limit = if seq.kind == N_RANGE { seq.left } else { seq.right };
    } else if row.rule == "counted-pop" {
        if seq.kind != N_RANGE { return top; }
        limit = seq.left;
    } else {
        limit = seq.right;
    }
    let stop = perf_amount(p, x, limit, site, 28, fuel);
    if stop.high < stop.low || fuel <= 0 { return -1; }
    return if stop.high >= top { 0 } else { top - stop.high };
}

recursive fn perf_insert_value(p: const Program&, id: i64, fuel: i64&) -> bool {
    if id < 0 || fuel <= 0 { return false; }
    let n = p.nodes[id];
    if n.kind == N_BINARY &&
        n.type_id >= TYPE_I8 &&
        n.type_id <= TYPE_U64 &&
        (n.flags & (F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) == 0 {
        fuel--;
        return perf_insert_value(p, n.left, fuel) && perf_insert_value(p, n.right, fuel);
    }
    return perf_cursor_read(p, id, fuel);
}

// A probe is duplicated only on a hit. For the pinned dictionary, insert
// leaves its integer key present both on a new entry and on replacement.
// Accept a point insertion or a contiguous run, with no possible side
// effects in the value expression and no intervening write.
fn perf_inserted(
    p: const Program&,
    dict: i64,
    at: i64,
    receiver: i64
) -> i64 {
    if at < 0 ||
        perf_std(p, dict, at) != "insert" ||
        !perf_same_place(p, receiver, perf_borrowed_place(p, at)) { return -1; }
    let key = perf_second(p, at);
    if key < 0 || p.nodes[key].next < 0 { return -1; }
    let value = p.nodes[key].next;
    var fuel = 48;
    if p.nodes[value].next >= 0 || !perf_insert_value(p, value, fuel) { return -1; }
    return key;
}

fn perf_probe_hits(
    p: const Program&,
    x: const PerfContext&,
    dict: i64,
    row: LintRow,
    fuel: i64&
) -> i64 {
    let key = row.evidence.input;
    let receiver = row.evidence.receiver;
    if row.site < 0 || key < 0 || receiver < 0 || p.nodes[receiver].kind != N_NAME { return -1; }
    let repeated = row.rule == "remove-loop";
    var before = perf_predecessor(p, x, row.site);
    if before < 0 && !repeated {
        let outer = x.links[row.site].parent;
        if outer >= 0 &&
            p.nodes[outer].kind == N_IF &&
            p.nodes[outer].third == row.site &&
            perf_quiet(p, p.nodes[outer].left) {
            before = perf_predecessor(p, x, outer);
        }
    }
    if before < 0 { return -1; }
    if !repeated {
        let single = perf_inserted(p, dict, before, receiver);
        if single >= 0 && perf_equal_value(p, single, key) { return 1; }
    }
    var start = key;
    if repeated {
        let cursor = p.nodes[key].symbol;
        let decl = p.nodes[before];
        if cursor < 0 ||
            decl.kind != N_VARIABLE ||
            decl.symbol != cursor ||
            decl.first >= 0 ||
            decl.right < 0 ||
            (decl.flags & (F_REFERENCE | F_LINEAR_MOVE | F_SYNTHETIC | F_MULTI)) != 0 { return -1; }
        start = decl.right;
        before = perf_predecessor(p, x, before);
    }
    if before < 0 { return -1; }
    let init = p.nodes[before];
    if init.kind != N_FOR ||
        init.first < 0 ||
        init.left < 0 ||
        init.right < 0 ||
        p.nodes[init.first].next >= 0 ||
        (init.flags & (F_REFERENCE | F_SYNTHETIC | F_DIVERGES)) != 0 { return -1; }
    let body = p.nodes[init.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        body.right >= 0 ||
        p.nodes[body.first].next >= 0 { return -1; }
    let inserted = perf_inserted(p, dict, body.first, receiver);
    if !perf_binding(p, inserted, p.nodes[init.first].symbol) { return -1; }
    let count = perf_amount(p, x, init.left, before, 24, fuel);
    let at = perf_amount(p, x, start, row.site, 24, fuel);
    if at.high < at.low || count.high < count.low || at.high >= count.low { return -1; }
    if !repeated { return 1; }
    let update = p.nodes[p.nodes[p.nodes[row.site].right].first].next;
    if update < 0 { return -1; }
    return if p.nodes[update].integer == T_PLUSEQ { count.low - at.high } else { at.low + 1 };
}

fn perf_needs_context(rule: const u8[:]) -> bool {
    return perf_growth(rule) ||
        perf_sub_probe(rule) ||
        perf_byte_probe(rule) ||
        rule == "resize-zero" ||
        rule == "guarded-pop" ||
        rule == "wide-byte-load" ||
        rule == "shift-left" ||
        rule == "shift-right" ||
        rule == "bounded-truncate" ||
        rule == "counted-pop" ||
        rule == "drain-loop" ||
        rule == "remove-once" ||
        rule == "remove-loop";
}

// Scratch is shared by the demand walk. A recursive step owns just
// the suffix it appended. Restore it before exploring the next path.
recursive fn perf_any_observed(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    start: i64,
    depth: i64,
    fuel: i64&,
    lost: i64&,
    pending: PerfUse[>..]&,
    view: bool
) -> bool {
    var used = false;
    var reason = -1;
    while !used && pending.len > start && fuel > 0 {
        fuel--;
        let use = pending.pop();
        used = use.witness &&
            perf_observed(
                p,
                scopes,
                x,
                use.path,
                use.id,
                depth - 1,
                fuel,
                reason,
                pending,
                view
            );
    }
    pending.pop_n(pending.len - start);
    if !used && reason >= 0 { lost = reason; }
    return used;
}

// Inside one invocation, any later read of this exact slot can witness
// demand. Across invocations, require a witness for every caller. If
// the callee itself consumes the value, still check aliases in callers.
recursive fn perf_slot_observed(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    slot: PerfSlot,
    through: i64,
    depth: i64,
    fuel: i64&,
    lost: i64&,
    pending: PerfUse[>..]&,
    view: bool,
    needed: bool
) -> bool {
    if depth <= 0 || slot.symbol < 0 || fuel <= 0 { return false; }
    let start = pending.len;
    if !perf_direct_reads(p, x, slot, through, pending, fuel) {
        pending.pop_n(pending.len - start);
        return false;
    }
    let used = !needed ||
        perf_any_observed(
            p,
            scopes,
            x,
            start,
            depth,
            fuel,
            lost,
            pending,
            view
        );
    if !needed {
        pending.pop_n(pending.len - start);
    }
    let s = p.symbols[slot.symbol];
    if s.flags != S_PARAMETER { return used && fuel > 0; }
    var edge = perf_incoming(p, x, s.owner);
    var followed = false;
    while edge >= 0 && fuel > 0 {
        fuel--;
        let call = x.callers[edge].id;
        edge = x.callers[edge].next;
        let count = slot.path.count;
        if count > 0 && slot.path.calls[count - 1] != call { continue; }
        if perf_dead_caller(p, x, call, depth, fuel) { continue; }
        let dst = perf_caller_slot(p, slot, call);
        var reason = -1;
        if !perf_slot_observed(
            p,
            scopes,
            x,
            dst,
            slot.symbol,
            depth - 1,
            fuel,
            reason,
            pending,
            view,
            !used
        ) {
            lost = if reason >= 0 { reason } else { p.nodes[call].token };
            return false;
        }
        followed = true;
    }
    return followed && fuel > 0;
}

// A chain of scalar lets is not itself a reason to keep a result live.
// Follow a by-value argument to the exact formal. If it is returned,
// resume at that same invocation, not at another caller that might
// happen to use its result. With no pending call, every live invocation
// of the enclosing function needs a witness. One cold use must not
// justify editing the same helper on a hot, discarded path.
// This necessary use test is deliberately weaker than whole-program DCE.
recursive fn perf_observed(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    path: PerfPath,
    id: i64,
    depth: i64,
    fuel: i64&,
    lost: i64&,
    pending: PerfUse[>..]&,
    view: bool
) -> bool {
    if depth <= 0 || fuel <= 0 || id < 0 { return false; }
    var at = id;
    while at >= 0 && fuel > 0 {
        fuel--;
        let up = if p.nodes[at].kind == N_ASSIGN { at } else { x.links[at].parent };
        if up < 0 { return false; }
        let n = p.nodes[up];
        let k = n.kind;
        if (n.flags & (F_DISPATCH | F_LINEAR_MOVE)) != 0 { return false; }
        if k == N_RETURN {
            let owner = perf_owner(p, scopes, up);
            if n.first != at || p.nodes[at].next >= 0 || owner < 0 { return false; }
            if path.count > 0 {
                var outer = path;
                outer.count--;
                let site = outer.calls[outer.count];
                if p.symbols[p.nodes[site].symbol].node != owner { return false; }
                return perf_observed(
                    p,
                    scopes,
                    x,
                    outer,
                    site,
                    depth - 1,
                    fuel,
                    lost,
                    pending,
                    view
                );
            }
            var caller = perf_incoming(p, x, owner);
            var observed = false;
            while caller >= 0 && fuel > 0 {
                fuel--;
                let site = x.callers[caller].id;
                caller = x.callers[caller].next;
                if perf_dead_arm(p, x, site) { continue; }
                var reason = -1;
                if !x.links[site].live ||
                    !perf_observed(
                        p,
                        scopes,
                        x,
                        path,
                        site,
                        depth - 1,
                        fuel,
                        reason,
                        pending,
                        view
                    ) {
                    lost = if reason >= 0 { reason } else { p.nodes[site].token };
                    return false;
                }
                observed = true;
            }
            return observed && fuel > 0;
        }
        if k == N_ASSIGN {
            if n.left == at { return false; }
            var slot = perf_written_slot(p, up);
            slot.path = path;
            return perf_slot_observed(
                p,
                scopes,
                x,
                slot,
                -1,
                depth,
                fuel,
                lost,
                pending,
                view,
                true
            );
        }
        if k == N_IF && n.left == at && n.type_id == TYPE_VOID {
            let start = pending.len;
            let v = PerfUse { id: at, path: path };
            let choice = perf_control_uses(p, v, n, pending);
            if !choice.known || choice.visible {
                pending.pop_n(pending.len - start);
                return choice.known && choice.visible;
            }
            let used = perf_any_observed(
                p,
                scopes,
                x,
                start,
                depth,
                fuel,
                lost,
                pending,
                view
            );
            if !used && lost < 0 { lost = n.token; }
            return used;
        }
        if k == N_WHILE ||
            k == N_FOR ||
            perf_builtin(p, up, 0) ||
            perf_builtin(p, up, 3) { return true; }
        if view && (perf_builtin(p, up, 21) || perf_builtin(p, up, 22)) {
            at = up;
            continue;
        }
        if k == N_CALL || k == N_VARIABLE {
            var inner = path;
            var symbol: i64 = n.symbol;
            if k == N_CALL {
                symbol = perf_value_formal(p, up, at, fuel);
                if symbol < 0 || inner.count >= inner.calls.len { return false; }
                inner.calls[inner.count] = up;
                inner.count++;
            } else if n.first >= 0 { return false; }
            if symbol < 0 || x.changed[symbol] { return false; }
            let s = p.symbols[symbol];
            let scalar = (s.flags & ~(S_MUTABLE | S_PARAMETER)) == 0 &&
                s.type_id >= TYPE_BOOL &&
                s.type_id <= TYPE_F64;
            if !scalar && (!view || !perf_view_consumer(p, symbol, x.links[at].query)) {
                return false;
            }
            var edge = x.first_read[symbol];
            while edge >= 0 && fuel > 0 {
                fuel--;
                let use = x.reads[edge].id;
                if x.links[use].live &&
                    perf_observed(
                        p,
                        scopes,
                        x,
                        inner,
                        use,
                        depth - 1,
                        fuel,
                        lost,
                        pending,
                        view
                    ) { return true; }
                edge = x.reads[edge].next;
            }
            return false;
        }
        let yields = k == N_BLOCK &&
            (at == n.right ||
                (p.nodes[at].flags & F_TAIL) != 0 && p.nodes[at].next < 0);
        if k != N_IF &&
            k != N_BINARY &&
            k != N_UNARY &&
            k != N_CAST &&
            k != N_INDEX &&
            k != N_MEMBER &&
            k != N_SLICE &&
            k != N_RANGE &&
            k != N_RESULT &&
            k != N_TUPLE &&
            k != N_ARRAY &&
            k != N_FILL &&
            k != N_RECORD &&
            k != N_BINDING &&
            !yields { return false; }
        at = up;
    }
    return false;
}

fn perf_result_read(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    call: i64,
    blocker: i64&,
    view: bool = false
) -> bool {
    var fuel = 2048;
    var lost = -1;
    var pending: PerfUse[>..] = [];
    if perf_observed(
        p,
        scopes,
        x,
        PerfPath {},
        call,
        20,
        fuel,
        lost,
        pending,
        view
    ) &&
        fuel > 0 {
        return true;
    }
    if lost >= 0 { blocker = lost; }
    return false;
}

fn perf_load_cost(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    row: LintRow&
) -> bool {
    if !perf_read_cost(p, x, row) { return false; }
    var skip = perf_consumer_cost(
        p,
        scopes,
        x,
        row.expression,
        row.evidence.blocker,
        false,
        row.evidence.operations
    );
    if skip.len == 0 || skip == "unused-result" || skip == "narrow-choice" {
        if !perf_result_read(p, scopes, x, row.expression, row.evidence.blocker, true) {
            skip = "unused-result";
        }
    }
    if skip.len == 0 { return true; }
    row.evidence.skipped = skip;
    row.detail = if skip == "division-chain" {
        "No edit. The loaded word can feed a divide or remainder. Fewer loads do not establish lower cost along this path."
    } else if skip == "narrow-choice" {
        "No edit. Two bytes control a conditional or loop. Combining the loads saved one read but sometimes increased elapsed time for this use."
    } else {
        "No edit. The analysis could not establish a live scalar use of the assembled word on every traced invocation."
    };
    return false;
}

// Keeping the first result live across a store can cost registers.
// The pinned byte hash takes the longer hash_lanes path above 24 bytes.
// Other short and early-exit cases use a separate measured floor.
fn perf_pair_width(p: const Program&, x: const PerfContext&, row: LintRow&) -> bool {
    let rule = row.rule;
    if rule != "duplicate-hash" &&
        rule != "duplicate-comparison" &&
        rule != "reverse-comparison" &&
        rule != "duplicate-reduction" &&
        rule != "duplicate-scan" &&
        rule != "duplicate-membership" &&
        rule != "duplicate-boundary" {
        row.evidence.skipped = "unmeasured-pair";
        row.detail = "No edit. The store is disjoint, but this combination of different queries can keep the earlier value live longer. Its cost has not been measured.";
        return false;
    }
    var fuel = 4096;
    // min and max conditionally select a new best value. Alternating
    // that decision on short inputs can lose time even with no
    // intervening stores. Leave room above the eight-byte regressions
    // seen across calls. sum has no such branch.
    let floor = if rule == "duplicate-hash" { 25 }
    else if row.evidence.extremum { 16 } else { 4 };
    var minimum = PERF_MAX;
    var first = PerfBounds {};
    var at = row.evidence.input;
    row.evidence.threshold = floor;
    row.evidence.metric = "bytes per queried slice";
    while at >= 0 && fuel > 0 {
        fuel--;
        let n = p.nodes[at];
        if n.type_id != TYPE_U8 && n.symbol >= 0 {
            let view = perf_query_view(p, x, at, p.symbols[n.symbol].owner, fuel);
            let width = perf_snapshot_width(p, view);
            let b = if width >= 0 { perf_exact(width) } else {
                perf_argument_width(p, x, at, row.evidence.query, fuel)
            };
            if at == row.evidence.input { first = b; }
            // A longer needle lets a boundary test or search exit
            // without touching any bytes.
            if b.high < b.low ||
                (at != row.evidence.input &&
                    (rule == "duplicate-boundary" || rule == "duplicate-scan") &&
                    b.high > minimum) {
                minimum = -1;
                break;
            }
            minimum = min(minimum, b.low);
        }
        at = n.next;
    }
    if fuel <= 0 || minimum == PERF_MAX { minimum = -1; }
    row.evidence.minimum = minimum;
    if minimum >= floor {
        let next = p.nodes[row.evidence.input].next;
        if (rule == "duplicate-scan" || rule == "duplicate-membership") &&
            next >= 0 &&
            p.nodes[next].type_id == TYPE_U8 {
            var audit = PerfAudit { reason: "early-hit" };
            return perf_byte_cost(p, x, row, first, audit);
        }
        return true;
    }
    row.evidence.skipped = if fuel <= 0 { "analysis-limit" } else { "short-input" };
    row.detail = if row.evidence.extremum {
        "No edit. Reusing the result of a small byte minimum or maximum can lose time as the input changes. At least 16 input bytes were not established."
    } else {
        "No edit. Keeping the earlier result across a write can cost more than repeating a short query. Sufficient input bytes were not established."
    };
    return false;
}

// Reusing a value can serialize its downstream consumers even when
// the two queries are independent. Follow both sides of every pair,
// including a boolean turned into a number by a conditional. Treat a
// long byte hash separately. Above 24 bytes std.hash takes hash_lanes.
fn perf_pair_cost(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    row: LintRow&
) -> bool {
    let e = row.evidence;
    let hashing = row.rule == "duplicate-hash";
    var size = PerfBounds {};
    if hashing {
        // For this rule a minimum can already have been established
        // from the exact returned window or all disjoint-store inputs.
        // Do not discard it and guess again from current callers.
        if e.minimum >= 25 { return true; }
        var fuel = 4096;
        size = perf_argument_width(p, x, e.input, e.query, fuel);
        if fuel <= 0 { size = PerfBounds {}; }
        if size.high >= size.low && size.low >= 25 { return true; }
    }
    var skip = perf_consumer_cost(p, scopes, x, e.query, row.evidence.blocker, true);
    if skip.len == 0 {
        skip = perf_consumer_cost(p, scopes, x, e.also, row.evidence.blocker, true);
    }
    if skip.len == 0 { return true; }
    row.evidence.skipped = skip;
    if hashing {
        row.evidence.metric = "input bytes for hash_lanes";
        row.evidence.threshold = 25;
        if size.high >= size.low { row.evidence.minimum = size.low; }
    }
    row.detail = if skip != "division-chain" {
        "No edit. The analysis could not follow all dependent uses of the query results."
    } else if hashing {
        "No edit. A hash result can feed a divide or remainder. Sharing one short hash can lengthen the dependency chain. Inputs above 24 bytes were not established."
    } else {
        "No edit. A result can feed a divide or remainder. Sharing one query can lengthen the dependency chain even when it removes instructions."
    };
    return false;
}

// A proven capacity rules out a growth failure. It does not pay for
// setting up a resize or append. Apply the same volume check to a loop
// inside a helper as to one written directly at the call site.
fn perf_push_cost(p: const Program&, x: const PerfContext&, row: LintRow&) -> bool {
    let rule = row.rule;
    let fill = rule == "bounded-fill" ||
        rule == "fill-loop" ||
        rule == "multiple-fills" ||
        rule == "bulk-push";
    let convert = rule == "indexed-conversion" || rule == "convert-push";
    let copy = rule == "bounded-append" ||
        rule == "push-loop" ||
        rule == "indexed-append" ||
        rule == "offset-append";
    if !fill && !copy && !convert { return true; }
    var fuel = 4096;
    let amount = perf_push_count(p, x, row, fuel);
    let known = fuel > 0 && amount.high >= amount.low;
    let floor = if copy { 8 } else { 16 };
    row.evidence.metric = if copy { "copied elements" } else if fill { "fill elements" } else {
        "converted elements"
    };
    row.evidence.threshold = floor;
    if known {
        row.evidence.minimum = amount.low;
        if amount.high > amount.low && amount.high < PERF_MAX {
            row.evidence.maximum = amount.high;
        }
    }
    if known && amount.low >= floor { return true; }
    // An opt-in cost observation can still be useful on mixed or
    // unknown workloads. Do not prescribe a change for them.
    if row.advice && (!known || amount.high >= floor) {
        row.detail = if convert {
            "Every converted element updates the output length. Pre-sizing can add a full initialization pass and has mixed timings even on large inputs. Profile both the conversion and the destination writes."
        } else if copy {
            "Each copied element updates the output length. A bulk append can cost more on short runs. Measure the input lengths and check overlap, bounds and failure order before changing the loop."
        } else {
            "Each push updates the output length. A resize can cost more on short runs. Measure trip counts and check loans, overflow and failure order before changing the loop."
        };
        return true;
    }
    row.evidence.skipped = if copy { "short-copy" } else if fill { "short-fill" } else {
        "short-conversion"
    };
    row.detail = if copy {
        "No recommendation. On short copies, setting up a bulk append can cost more than the individual pushes."
    } else if fill {
        "No recommendation. On short fills the resize setup can cost more than the individual pushes, even with proven capacity."
    } else {
        "No recommendation. A resize can initialize every slot before conversion overwrites it. Short runs cannot reliably cover that work."
    };
    return false;
}

// Once the receiver has been traced to its real owner, inspect the
// innermost iteration containing the reset. A write after the reset
// can be part of the next cycle. Charge the whole iteration, following
// calls and shared actuals. Exclude the once-only input of a for-loop.
fn perf_refill_path(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    receiver: PerfRegion,
    audit: PerfAudit&
) -> bool {
    var current = path;
    var at = site;
    while at >= 0 && audit.fuel > 0 {
        audit.fuel--;
        let up = x.links[at].parent;
        if up < 0 { return false; }
        let n = p.nodes[up];
        if n.kind == N_FUNCTION {
            if current.count == 0 { return true; }
            current.count--;
            at = current.calls[current.count];
            continue;
        }
        if n.kind == N_WHILE || n.kind == N_LOOP || n.kind == N_FOR && n.left != at {
            let read = PerfRead { region: receiver, width: 0, visits: 1 };
            var scan = PerfAudit { fuel: audit.fuel, requested: 0 };
            let ok = (n.kind != N_WHILE ||
                perf_store_clear(p, x, current, read, n.left, 40, scan)) &&
                perf_store_clear(p, x, current, read, n.right, 40, scan);
            audit.fuel = scan.fuel;
            if !ok {
                audit.reason = if scan.competing < 0 { "competing-writes" } else { "refill-cost" };
                audit.requested = -1;
                audit.competing = scan.competing;
                audit.blocker = if scan.blocker >= 0 { scan.blocker } else { n.token };
                if scan.competing < 0 {
                    audit.other_blocker = scan.other_blocker;
                }
                return false;
            }
            if audit.variable_path < 0 {
                audit.variable_path = scan.variable_path;
            }
            if audit.competing_work < 0 {
                audit.competing_work = scan.competing_work;
            }
            if audit.feedback < 0 { audit.feedback = scan.feedback; }
            if audit.another_destination < 0 {
                audit.another_destination = scan.another_destination;
            }
            if audit.repeated_update < 0 {
                audit.repeated_update = scan.repeated_update;
            }
            if audit.indexed_work < 0 {
                audit.indexed_work = scan.indexed_work;
            }
            if scan.expressions > audit.expressions {
                audit.expressions = scan.expressions;
                audit.expression_blocker = scan.expression_blocker;
            }
            if scan.competing > audit.competing {
                audit.competing = scan.competing;
                audit.other_blocker = scan.other_blocker;
            }
            if scan.requested > audit.requested {
                audit.requested = scan.requested;
                audit.blocker = scan.blocker;
            }
            return audit.fuel > 0;
        }
        at = up;
    }
    return false;
}

// A fresh allocation inside the measured loop can dominate both
// reset variants. Resolve the real owner through each caller, then
// trace the *declaration* outwards. A reused buffer reset in a loop
// is different from a buffer created anew on each iteration.
recursive fn perf_reset_paths(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    receiver: i64,
    site: i64,
    audit: PerfAudit&
) -> bool {
    if audit.fuel <= 0 { return false; }
    let r = perf_region(p, x, path, receiver, audit.fuel);
    if r.root < 0 { return false; }
    let symbol = p.symbols[r.root];
    if !perf_base_parameter(p, r) {
        let depth = path.calls.len - path.count;
        var check = PerfAudit { fuel: audit.fuel };
        let ok = perf_outside_loops(p, x, PerfPath {}, symbol.node, depth, check);
        audit.fuel = check.fuel;
        if !ok {
            audit.blocker = check.blocker;
            if audit.blocker >= 0 { audit.reason = "repeated-setup"; }
            return false;
        }
        audit.paths += check.paths;
        return perf_refill_path(p, x, path, site, r, audit);
    }
    if path.count >= path.calls.len { return false; }
    var edge = perf_incoming(p, x, symbol.owner);
    var followed = false;
    while edge >= 0 && audit.fuel > 0 {
        audit.fuel--;
        let call = x.callers[edge].id;
        if !perf_dead_arm(p, x, call) {
            let outer = perf_prepend(path, call);
            if !perf_reset_paths(p, x, outer, receiver, site, audit) { return false; }
            followed = true;
        }
        edge = x.callers[edge].next;
    }
    return followed && audit.fuel > 0;
}

fn perf_reset_cost(p: const Program&, x: const PerfContext&, row: LintRow&) -> bool {
    let receiver = row.evidence.receiver;
    var audit = PerfAudit { reason: "unknown-storage" };
    let size = perf_width(p, x, receiver, row.site, 24, audit.fuel);
    if size.high != 0 || size.low != 0 || row.evidence.operations != 2 {
        row.evidence.skipped = if audit.fuel <= 0 { "analysis-limit" } else { "buffer-history" };
        row.detail = "No edit. Replacing a resize with a clear has mixed timings even at length zero. Require a removable reset immediately after an empty declaration or a clear.";
        return false;
    }
    let traced = perf_reset_paths(p, x, PerfPath {}, receiver, row.site, audit) &&
        audit.paths > 0 &&
        audit.fuel > 0;
    if traced {
        row.evidence.paths = audit.paths;
        row.evidence.ownership = "owner declared outside repeated code on all traced paths";
        if audit.requested < 0 { return true; }
    }
    if traced || audit.reason == "refill-cost" || audit.reason == "competing-writes" {
        let peer = if traced {
            audit.requested <= PERF_REFILL_LIMIT && audit.competing > PERF_REFILL_LIMIT
        } else {
            audit.reason == "competing-writes"
        };
        row.evidence.metric = if peer {
            "elements requested by other buffers per iteration"
        } else {
            "elements requested by buffer writes per iteration"
        };
        row.evidence.minimum = 0;
        row.evidence.maximum = if peer { audit.competing } else { audit.requested };
        row.evidence.ceiling = PERF_REFILL_LIMIT;
        if traced && !peer && audit.requested <= PERF_REFILL_LIMIT {
            if audit.variable_path >= 0 {
                row.evidence.skipped = "variable-path";
                row.evidence.blocker = audit.variable_path;
                row.detail = "No edit. Control flow in the iteration prevents a steady cost estimate. A rarely executed reset has mixed timings.";
                return false;
            }
            if audit.competing_work >= 0 {
                row.evidence.skipped = "competing-work";
                row.evidence.blocker = audit.competing_work;
                row.detail = "No edit. Other work in the iteration can dominate this reset. Removing it sometimes costs time even without competing writes.";
                return false;
            }
            if audit.feedback >= 0 {
                row.evidence.skipped = "scalar-feedback";
                row.evidence.blocker = audit.feedback;
                row.detail = "No edit. A scalar update or read may feed the next operation. Removing a reset lost time even when the dependency used only a mask and addition.";
                return false;
            }
            if audit.another_destination >= 0 {
                row.evidence.skipped = "multiple-destinations";
                row.evidence.blocker = audit.another_destination;
                row.detail = "No edit. This iteration writes several scalar bindings. Removing a reset has lost time with independent accumulators even when the buffer stays empty.";
                return false;
            }
            if audit.repeated_update >= 0 {
                row.evidence.skipped = "repeated-updates";
                row.evidence.blocker = audit.repeated_update;
                row.detail = "No edit. This iteration writes a scalar binding more than twice. Removing the reset lost time even with just one accumulator and no buffer writes.";
                return false;
            }
            if audit.indexed_work >= 0 {
                row.evidence.skipped = "indexed-work";
                row.evidence.blocker = audit.indexed_work;
                row.detail = "No edit. The iteration indexes another value. Removing the reset has lost time even with one array read and no writes to the payload.";
                return false;
            }
            if audit.expressions > PERF_RESET_EXPRESSIONS {
                row.evidence.skipped = "expression-cost";
                row.evidence.blocker = audit.expression_blocker;
                row.evidence.metric = "checked expression nodes per iteration";
                row.evidence.maximum = audit.expressions;
                row.evidence.ceiling = PERF_RESET_EXPRESSIONS;
                row.detail = "No edit. The iteration contains enough other work to obscure the reset cost. Even a single assignment can be slower after this change.";
                return false;
            }
            return true;
        }
        row.evidence.skipped = if audit.fuel <= 0 { "analysis-limit" }
        else if peer { "competing-writes" } else { "refill-cost" };
        row.evidence.blocker = if peer { audit.other_blocker } else { audit.blocker };
        row.detail = if peer {
            "No edit. A different buffer receives writes in this loop. Removing the reset had mixed timings even with separate storage."
        } else {
            "No edit. The loop may write elements to this buffer. Removing a reset lost time even with a single-byte append."
        };
        return false;
    }
    row.evidence.skipped = if audit.fuel <= 0 { "analysis-limit" } else { audit.reason };
    row.evidence.blocker = audit.blocker;
    row.detail = "No edit. Removing a redundant reset has mixed timings when the program also creates the buffer on each iteration. A declaration outside repeated code was not established.";
    return false;
}

fn perf_cost(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    dict: i64,
    single_thread: bool,
    row: LintRow&
) -> bool {
    let rule = row.rule;
    let e = row.evidence;
    if e.query >= 0 &&
        !perf_result_read(p, scopes, x, e.query, row.evidence.blocker, rule == "repeat-trim") ||
        e.also >= 0 &&
        !perf_result_read(p, scopes, x, e.also, row.evidence.blocker) ||
        e.update_value >= 0 &&
        !perf_result_read(p, scopes, x, e.update_value, row.evidence.blocker) {
        row.evidence.skipped = "unused-result";
        row.detail = if e.update_value >= 0 {
            "No recommendation. The analysis could not trace the loop's accumulator to a use after the update. Caching the query may leave unnecessary work."
        } else if rule == "repeat-trim" {
            "No edit. The analysis could not trace the trimmed view to a use on every caller path."
        } else if e.also >= 0 {
            "No edit. Both query results need an observed use. A caller that discards the result can pay for an extra dependency."
        } else {
            "No recommendation. The search result could be discarded. The analysis could not trace it to a use on every caller path."
        };
        return false;
    }
    if (e.disjoint > 0 || e.extremum) && !perf_pair_width(p, x, row) { return false; }
    if e.also >= 0 && !perf_pair_cost(p, scopes, x, row) { return false; }
    if e.disjoint > 0 { return true; }
    if rule == "repeat-trim" {
        return perf_trim_cost(p, x, row);
    }
    if perf_sub_probe(rule) || perf_byte_probe(rule) {
        return perf_search_cost(p, x, row);
    }
    if perf_growth(rule) {
        if !perf_growth_safe(p, scopes, x, single_thread, row) { return false; }
        return perf_push_cost(p, x, row);
    }
    if rule == "wide-byte-load" {
        return perf_load_cost(p, scopes, x, row);
    }
    if !perf_needs_context(rule) { return true; }
    var fuel = 4096;
    if rule == "guarded-pop" {
        row.evidence.minimum = row.evidence.operations;
        row.evidence.threshold = 4;
        row.evidence.metric = "adjacent removals";
        if row.evidence.operations >= 4 {
            if perf_guard_cost(p, x, row, fuel) { return true; }
            row.evidence.skipped = if fuel <= 0 { "analysis-limit" } else { "guard-frequency" };
            row.detail = "No edit. A rarely taken removal branch can run slower after batching. The condition proves the removals fit inside the branch, but the input length did not establish that the branch runs.";
            return false;
        }
        row.evidence.skipped = "short-run";
        row.detail = "No edit. A shorter instruction sequence for a small number of removals can still take more time on x64.";
        return false;
    }
    if rule == "resize-zero" {
        return perf_reset_cost(p, x, row);
    }
    if rule == "remove-once" || rule == "remove-loop" {
        let hits = perf_probe_hits(p, x, dict, row, fuel);
        let threshold = if rule == "remove-loop" { 4 } else { 1 };
        row.evidence.minimum = hits;
        row.evidence.threshold = threshold;
        row.evidence.metric = "successful probes";
        if hits >= threshold && fuel > 0 { return true; }
        row.evidence.skipped = "hit-rate";
        row.detail = "No edit. Only successful lookups repeat the probe. Too few hits are established to rule out the slower miss path.";
        return false;
    }
    let forward = rule == "shift-left";
    let move = forward || rule == "shift-right";
    let threshold = if forward { 64 } else if move { 32 } else { 4 };
    let work = perf_minimum_work(p, x, row, fuel);
    row.evidence.minimum = work;
    row.evidence.threshold = threshold;
    row.evidence.metric = if move { "element transfers" } else { "discarded pops" };
    if move && row.evidence.element_bytes > 16 {
        row.evidence.skipped = "record-width";
        row.detail = "No edit. Wide records can favor the individual copies even on long runs.";
        return false;
    }
    if work >= threshold && fuel > 0 { return true; }
    row.evidence.skipped = if fuel <= 0 { "analysis-limit" } else { "trip-count" };
    row.detail = if move {
        "No edit. The lower bound on useful transfers does not cover the setup cost of a bulk move on short tails."
    } else {
        "No edit. Too few discarded pops are established to cover the cost of changing the length in bulk."
    };
    return false;
}

fn perf_screen(
    p: const Program&,
    scopes: const Scopes&,
    walked: const bool[:],
    dict: i64,
    single_thread: bool,
    rows: LintRow[>..]&,
    explain: bool
) {
    var x = PerfContext {};
    var kept = 0;
    for i in rows.len {
        var row = rows[i];
        if row.rule.len > 0 &&
            (row.evidence.query >= 0 ||
                row.evidence.update_value >= 0 ||
                perf_needs_context(row.rule)) {
            if x.links.len == 0 {
                perf_context(p, scopes, walked, x);
                for &candidate in rows {
                    let e = candidate.evidence;
                    if e.query >= 0 { x.links[e.query].query = true; }
                    // perf_bounded has already matched one push on
                    // every visit, a fixed trip count and enough room.
                    // Record that fact even if its own edit is vetoed.
                    if candidate.site >= 0 &&
                        (candidate.rule == "bounded-fill" || candidate.rule == "bounded-append") {
                        x.links[candidate.site].bounded_growth = true;
                    }
                    if e.also >= 0 { x.links[e.also].query = true; }
                }
            }
            // Store separation is a semantic prerequisite. A possible
            // alias never becomes a recommendation, even in a preview.
            let separated = row.evidence.also < 0 || perf_same_bytes(p, x, row);
            if perf_growth(row.rule) && x.holders.len == 0 { perf_holders(p, x); }
            if !separated || !perf_cost(p, scopes, x, dict, single_thread, row) {
                if !explain || row.evidence.skipped.len == 0 { continue; }
                row.reuse = -1;
                row.advice = true;
            }
        }
        rows[kept] = row;
        kept++;
    }
    while rows.len > kept { rows.pop(); }
}
