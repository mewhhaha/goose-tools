// Removing the second boundary test can save only a little work.
// The surviving trim may still scan the whole view. Bound the total
// number of bytes it can remove, across both ends and every call.
import performance.search_cost;

let PERF_TRIM_LIMIT: i64 = 4;

struct PerfTrim {
    front: bool,
    back: bool,
    maximum: i64 = -1,
    paths: i64 = 0,
    fuel: i64 = 16384,
    limiting: PerfAudit = PerfAudit {},
}

// One protected non-space byte bounds the scan from this side.
// Ignore writes to other bytes, even ones nearer the end. A failed
// witness can be followed by a good one. Share a bounded work budget.
fn perf_trim_edge(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    region: PerfRegion,
    span: PerfBounds,
    back: bool,
    fuel: i64&,
    failed: PerfAudit&
) -> i64 {
    if region.axis != -1 ||
        span.low < 1 ||
        span.low > 2147483647 ||
        back &&
        span.low != span.high { return PERF_MAX; }
    var conflict = PerfAudit {};
    for distance in min(span.low, PERF_TRIM_LIMIT + 1) {
        let index = if back { span.low - 1 - distance } else { distance };
        if fuel <= 0 || region.high > 2147483647 - index { break; }
        var byte = region;
        byte.offset += index;
        byte.low += index;
        byte.high += index;
        var seed = PerfSeed {};
        if !perf_seed(p, x, byte, 1, seed, fuel) { continue; }
        // The pinned std.is_space accepts ASCII space and HT through CR.
        let c = seed.bytes[0];
        if c == 32 || c >= 9 && c <= 13 { continue; }
        let read = PerfRead { region: byte, width: 1, seed: seed.init };
        var check = PerfAudit { fuel: fuel };
        let stable = perf_read_unchanged(p, x, path, read, site, check);
        fuel = check.fuel;
        if stable { return distance; }
        if conflict.blocker < 0 { conflict = check; }
    }
    if conflict.blocker >= 0 { failed = conflict; }
    return PERF_MAX;
}

fn perf_trim_bound(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    region: PerfRegion,
    span: PerfBounds,
    work: PerfTrim&,
    failed: PerfAudit&
) -> i64 {
    if span.high < span.low { return PERF_MAX; }
    if span.high == 0 || span.high <= PERF_TRIM_LIMIT && region.literal < 0 {
        return span.high;
    }
    var left = 0;
    var right = 0;
    if work.front {
        left = perf_trim_edge(
            p,
            x,
            path,
            site,
            region,
            span,
            false,
            work.fuel,
            failed
        );
        if left == PERF_MAX { return span.high; }
    }
    if work.back {
        right = perf_trim_edge(
            p,
            x,
            path,
            site,
            region,
            span,
            true,
            work.fuel,
            failed
        );
        if right == PERF_MAX { return span.high; }
    }
    return min(span.high, left + right);
}

recursive fn perf_trim_paths(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    input: i64,
    work: PerfTrim&
) -> bool {
    if work.fuel <= 0 { return false; }
    let size = perf_size_on(p, x, path, input, site, work.fuel);
    var region = PerfRegion {};
    let owner = perf_search_owner(p, x, path, input, true, region, size, work.fuel);
    if owner >= 0 {
        if path.count >= path.calls.len { return false; }
        var edge = perf_incoming(p, x, owner);
        var followed = false;
        while edge >= 0 && work.fuel > 0 {
            work.fuel--;
            let call = x.callers[edge].id;
            if !perf_dead_arm(p, x, call) {
                let outer = perf_prepend(path, call);
                if !perf_stable_arguments(p, x, call, work.fuel) ||
                    !perf_trim_paths(p, x, outer, site, input, work) {
                    return false;
                }
                followed = true;
            }
            edge = x.callers[edge].next;
        }
        return followed && work.fuel > 0;
    }
    var failed = PerfAudit {};
    if path.count > 0 {
        failed.blocker = p.nodes[path.calls[0]].token;
    }
    let limit = perf_trim_bound(p, x, path, site, region, size.span, work, failed);
    if limit > work.maximum {
        work.maximum = limit;
        work.limiting = failed;
    }
    work.paths++;
    return work.fuel > 0;
}

fn perf_trim_cost(p: const Program&, x: const PerfContext&, row: LintRow&) -> bool {
    // perf_trim verified both symbols and the exact library source.
    let site = row.evidence.query;
    let inner = p.nodes[site].first;
    let name = token_text(p, p.nodes[p.symbols[p.nodes[inner].symbol].node].token);
    var work = PerfTrim { front: name != "trim_end", back: name != "trim_start" };
    row.evidence.metric = "whitespace bytes removed by the inner trim";
    row.evidence.minimum = 0;
    row.evidence.ceiling = PERF_TRIM_LIMIT;
    if perf_trim_paths(p, x, PerfPath {}, site, row.evidence.input, work) && work.paths > 0 {
        row.evidence.paths = work.paths;
        if work.maximum < PERF_MAX {
            row.evidence.maximum = work.maximum;
        }
        if work.maximum <= PERF_TRIM_LIMIT { return true; }
        perf_store_evidence(work.limiting, row.evidence);
    }
    row.evidence.skipped = if work.fuel <= 0 { "analysis-limit" } else { "trim-window" };
    row.detail = "No edit. Dropping an outer trim took longer on whitespace-heavy inputs. A short enough scan by the inner trim was not established on every call.";
    return false;
}
