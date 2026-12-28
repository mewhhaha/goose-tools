// Removing a successful contains saves one probe. The terminating
// miss saves none. Compare a lower bound on useful work to an upper
// bound on the immediately preceding insertions, then check whether
// other work can dominate every execution of this batch.
import performance.removal;
import performance.extent;
import performance.context;
import performance.cursor;
import performance.traffic;

struct PerfProbeBatch {
    site: i64 = -1,
    value: i64 = -1,
    inserts: i64 = -1,
    hits: i64 = -1,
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

fn perf_probe_batch(
    p: const Program&,
    x: const PerfContext&,
    dict: i64,
    row: LintRow,
    fuel: i64&
) -> PerfProbeBatch {
    let unknown = PerfProbeBatch {};
    let key = row.evidence.input;
    let receiver = row.evidence.receiver;
    if row.site < 0 || key < 0 || receiver < 0 || p.nodes[receiver].kind != N_NAME {
        return unknown;
    }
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
    if before < 0 { return unknown; }
    if !repeated {
        let single = perf_inserted(p, dict, before, receiver);
        if single >= 0 && perf_equal_value(p, single, key) {
            return PerfProbeBatch { site: before, value: p.nodes[single].next, inserts: 1, hits: 1 };
        }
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
            (decl.flags & (F_REFERENCE | F_LINEAR_MOVE | F_SYNTHETIC | F_MULTI)) != 0 {
            return unknown;
        }
        start = decl.right;
        before = perf_predecessor(p, x, before);
    }
    if before < 0 { return unknown; }
    let init = p.nodes[before];
    if init.kind != N_FOR ||
        init.first < 0 ||
        init.left < 0 ||
        init.right < 0 ||
        p.nodes[init.first].next >= 0 ||
        (init.flags & (F_REFERENCE | F_SYNTHETIC | F_DIVERGES)) != 0 { return unknown; }
    let body = p.nodes[init.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        body.right >= 0 ||
        p.nodes[body.first].next >= 0 { return unknown; }
    let inserted = perf_inserted(p, dict, body.first, receiver);
    if !perf_binding(p, inserted, p.nodes[init.first].symbol) { return unknown; }
    let count = perf_amount(p, x, init.left, before, 24, fuel);
    let at = perf_amount(p, x, start, row.site, 24, fuel);
    if at.high < at.low || count.high < count.low || at.high >= count.low { return unknown; }
    var batch = PerfProbeBatch {
        site: before,
        value: p.nodes[inserted].next,
        inserts: count.high,
        hits: 1
    };
    if !repeated { return batch; }
    let update = p.nodes[p.nodes[p.nodes[row.site].right].first].next;
    if update < 0 { return unknown; }
    batch.hits = if p.nodes[update].integer == T_PLUSEQ { count.low - at.high } else { at.low + 1 };
    return batch;
}

// Effect-free values can still be expensive. Charge scalar operands,
// casts, field reads and arithmetic to the same budget on a caller
// path. Keep a smaller bound on values computed for every insertion.
// Units here are checked nodes, not a model of instruction latency.
let PERF_PROBE_WORK: i64 = 12;
let PERF_PROBE_VALUE: i64 = 5;

recursive fn perf_probe_value(p: const Program&, id: i64, left: i64&) -> bool {
    if id < 0 || left <= 0 { return false; }
    left--;
    let n = p.nodes[id];
    if n.type_id < TYPE_BOOL ||
        n.type_id > TYPE_U64 ||
        (n.flags & (F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE)) != 0 { return false; }
    if n.kind == N_BINARY {
        return !perf_divides(p, n) &&
            perf_probe_value(p, n.left, left) &&
            perf_probe_value(p, n.right, left);
    }
    if n.kind == N_CAST {
        return perf_probe_value(p, n.left, left);
    }
    if n.kind == N_MEMBER { return perf_place(p, id); }
    if perf_builtin(p, id, 21) || perf_builtin(p, id, 22) {
        return perf_place(p, n.first);
    }
    return n.kind == N_NAME || n.kind == N_INTEGER || n.kind == N_BOOL;
}

// Preserving a length is insufficient. A helper argument can run a
// whole inner loop without mutating its arguments. Accept borrowed
// places and scalar expressions only, never a by-value aggregate.
fn perf_probe_arguments(p: const Program&, call: i64, left: i64&, fuel: i64&) -> bool {
    var arg = p.nodes[call].first;
    while arg >= 0 && fuel > 0 {
        fuel--;
        let n = p.nodes[arg];
        if n.type_id < 0 { return false; }
        if p.types[n.type_id].kind == TY_REF {
            let at = if n.kind == N_UNARY && n.integer == T_BITAND { n.left } else { arg };
            if !perf_place(p, at) { return false; }
        } else if !perf_probe_value(p, arg, left) { return false; }
        arg = n.next;
    }
    return fuel > 0;
}

// Outside the matched setup and deletion, allow scalar bookkeeping.
// A sibling loop, opaque call or unbounded statement can make the saved
// probes a small part of an iteration even for a run of all hits.
fn perf_probe_neighbor(p: const Program&, id: i64, left: i64&) -> bool {
    let n = p.nodes[id];
    if n.kind != N_VARIABLE &&
        n.kind != N_ASSIGN ||
        n.first >= 0 ||
        n.right < 0 ||
        p.nodes[n.right].next >= 0 ||
        (n.flags & (F_MULTI | F_DISPATCH | F_REFERENCE | F_LINEAR_MOVE | F_SYNTHETIC)) != 0 {
        return false;
    }
    if n.kind == N_ASSIGN &&
        (n.left < 0 || p.nodes[n.left].kind != N_NAME || perf_divides(p, n)) { return false; }
    return perf_probe_value(p, n.right, left);
}

// Record other work on the path from the deletion up to its nearest
// repeated execution. A helper can be called both alone and in a loop.
// Inspect the whole block, including statements after the candidate.
// A one-off call has no enclosing iteration to charge these against.
recursive fn perf_probe_round(
    p: const Program&,
    x: const PerfContext&,
    site: i64,
    setup: i64,
    seen: i64,
    budget: i64,
    depth: i64,
    blocker: i64&,
    fuel: i64&
) -> bool {
    var at = site;
    var other = seen;
    var left = budget;
    while at >= 0 && fuel > 0 {
        fuel--;
        let up = x.links[at].parent;
        if up < 0 { return false; }
        let n = p.nodes[up];
        if n.kind == N_FUNCTION {
            if up == p.entry { return true; }
            if depth <= 0 { return false; }
            var edge = perf_incoming(p, x, up);
            var followed = false;
            while edge >= 0 && fuel > 0 {
                fuel--;
                let call = x.callers[edge].id;
                if !perf_dead_arm(p, x, call) {
                    var issue = other;
                    var available = left;
                    if issue < 0 && !perf_probe_arguments(p, call, available, fuel) {
                        issue = p.nodes[call].token;
                    }
                    if !perf_probe_round(
                        p,
                        x,
                        call,
                        -1,
                        issue,
                        available,
                        depth - 1,
                        blocker,
                        fuel
                    ) {
                        return false;
                    }
                    followed = true;
                }
                edge = x.callers[edge].next;
            }
            return followed && fuel > 0;
        }
        if n.kind == N_LOOP || n.kind == N_WHILE || n.kind == N_FOR && n.left != at {
            // A for range is evaluated once. A while test runs again.
            if other < 0 && n.kind == N_WHILE && !perf_probe_value(p, n.left, left) {
                other = n.token;
            }
            blocker = other;
            return other < 0;
        }
        if other < 0 {
            if n.kind == N_BLOCK {
                var item = n.first;
                while item >= 0 && fuel > 0 {
                    fuel--;
                    if item != at && item != setup && !perf_probe_neighbor(p, item, left) {
                        other = p.nodes[item].token;
                        break;
                    }
                    item = p.nodes[item].next;
                }
                if other < 0 && n.right >= 0 && n.right != at {
                    other = p.nodes[n.right].token;
                }
            } else if n.kind != N_RETURN || (n.flags & F_IMPLICIT_RETURN) == 0 {
                other = n.token;
            }
        }
        at = up;
    }
    return false;
}

fn perf_probe_cost(
    p: const Program&,
    x: const PerfContext&,
    dict: i64,
    row: LintRow&,
    fuel: i64&
) -> bool {
    let batch = perf_probe_batch(p, x, dict, row, fuel);
    let minimum = if row.rule == "remove-loop" { 4 } else { 1 };
    row.evidence.minimum = batch.hits;
    row.evidence.setup_max = batch.inserts;
    row.evidence.threshold = minimum;
    row.evidence.metric = "successful probes";
    // The setup cost repeats with the number of insertions. Use
    // ceiling division that remains safe at i64.max. A single saved
    // probe has less margin than several consecutive hits.
    let per_hit = if row.rule == "remove-loop" { 4 } else { 2 };
    if batch.inserts > 0 {
        let share = 1 + (batch.inserts - 1) / per_hit;
        if share > minimum { row.evidence.threshold = share; }
    }
    if batch.hits < minimum || fuel <= 0 {
        row.evidence.skipped = if fuel <= 0 { "analysis-limit" } else { "hit-rate" };
        row.detail = "No edit. Only successful lookups repeat the probe. Too few hits are established to rule out the slower miss path.";
        return false;
    }
    if batch.hits < row.evidence.threshold {
        row.evidence.skipped = "setup-share";
        row.evidence.blocker = p.nodes[batch.site].token;
        row.detail = "No edit. Too few saved probes relative to the preceding insertions. Short deletions after a long setup have run slower.";
        return false;
    }
    var left = PERF_PROBE_VALUE;
    let issue = if perf_probe_value(p, batch.value, left) { -1 } else { p.nodes[batch.value].token };
    if !perf_probe_round(
        p,
        x,
        row.site,
        batch.site,
        issue,
        PERF_PROBE_WORK,
        12,
        row.evidence.blocker,
        fuel
    ) ||
        fuel <= 0 {
        if row.evidence.blocker >= 0 {
            row.evidence.skipped = "competing-work";
            row.detail = "No edit. Other work in the same iteration can outweigh the saved probes. The check includes caller arguments, insertion values and scalar work.";
        } else {
            row.evidence.skipped = if fuel <= 0 { "analysis-limit" } else { "open-caller" };
            row.detail = "No edit. The analysis could not check the work surrounding this deletion on every caller path.";
        }
        return false;
    }
    return true;
}
