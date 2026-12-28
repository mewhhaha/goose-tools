// A loop can be above the call that supplies the data, inside the
// receiving helper, or between the two. Walk the matched path first,
// then every active caller above it. This excludes repetition by a
// loop. Two different sites may still call the same helper.
import performance.stores;

fn perf_straight_owner(
    p: const Program&,
    x: const PerfContext&,
    site: i64,
    audit: PerfAudit&
) -> i64 {
    var at = site;
    while at >= 0 && audit.fuel > 0 {
        audit.fuel--;
        let up = x.links[at].parent;
        if up < 0 { return -1; }
        let n = p.nodes[up];
        if n.kind == N_FUNCTION { return up; }
        // A for-loop evaluates its input once. A while-loop retests
        // its condition, even if the body contains no calls.
        if n.kind == N_LOOP || n.kind == N_WHILE || n.kind == N_FOR && n.left != at {
            audit.blocker = n.token;
            return -1;
        }
        at = up;
    }
    return -1;
}

recursive fn perf_outside_loops(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    depth: i64,
    audit: PerfAudit&
) -> bool {
    var at = site;
    var level = path.count;
    while level > 0 {
        if perf_straight_owner(p, x, at, audit) < 0 { return false; }
        level--;
        at = path.calls[level];
    }
    let owner = perf_straight_owner(p, x, at, audit);
    if owner < 0 || audit.fuel <= 0 { return false; }
    if owner == p.entry {
        audit.paths++;
        return true;
    }
    if depth <= 0 { return false; }
    var edge = perf_incoming(p, x, owner);
    var followed = false;
    while edge >= 0 && audit.fuel > 0 {
        audit.fuel--;
        let call = x.callers[edge].id;
        if !perf_dead_caller(p, x, call, depth, audit.fuel) {
            if !perf_outside_loops(p, x, PerfPath {}, call, depth - 1, audit) { return false; }
            followed = true;
        }
        edge = x.callers[edge].next;
    }
    return followed && audit.fuel > 0;
}
