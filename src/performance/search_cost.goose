// The standard find checks the first byte before comparing a complete
// candidate. Its empty-needle and too-long-needle paths do no scan.
// Model the byte and substring cases separately.
import performance.stores;
import performance.views;

fn perf_byte_probe(rule: const u8[:]) -> bool {
    return rule == "reuse-membership" ||
        rule == "reuse-byte-test" ||
        rule == "first-byte-test" ||
        rule == "first-byte-search";
}

fn perf_sub_probe(rule: const u8[:]) -> bool {
    return rule == "prefix-test" ||
        rule == "prefix-search" ||
        rule == "reuse-prefix" ||
        rule == "reuse-suffix" ||
        rule == "reuse-prefix-test" ||
        rule == "reuse-search-hit";
}

fn perf_argument_width(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    site: i64,
    fuel: i64&
) -> PerfBounds {
    if id < 0 || p.nodes[id].symbol < 0 { return PerfBounds {}; }
    let owner = p.symbols[p.nodes[id].symbol].owner;
    let v = perf_view(p, id, owner);
    if v.root >= 0 && p.symbols[v.root].flags == S_PARAMETER && !x.changed[v.root] {
        if v.high >= 0 {
            return perf_exact(v.high - v.low);
        }
        let span = perf_argument_bounds(p, x, v.root, true, 28, fuel);
        if span.low >= v.low && span.high >= span.low {
            return perf_interval(span, T_MINUS, perf_exact(v.low));
        }
    }
    return perf_width(p, x, id, site, 28, fuel);
}

struct PerfSize {
    owner: i64 = -1,
    span: PerfBounds = PerfBounds {},
}

// Delay joining across calls. A 3-byte needle and a 60-byte needle can
// each fit their respective 4- and 80-byte inputs. Crossing those pairs
// invents an early exit. Keep each formal tied to its actual call.
fn perf_size_on(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    input: i64,
    site: i64,
    fuel: i64&
) -> PerfSize {
    var id = input;
    var at = site;
    var level = path.count;
    var removed = 0;
    while id >= 0 && fuel > 0 {
        fuel--;
        let n = p.nodes[id];
        if n.kind == N_NAME && n.symbol >= 0 {
            let owner = p.symbols[n.symbol].owner;
            let v = perf_view(p, id, owner);
            if v.root >= 0 && p.symbols[v.root].flags == S_PARAMETER && !x.changed[v.root] {
                if v.high >= 0 {
                    return PerfSize { span: perf_exact(v.high - v.low - removed) };
                }
                if level == 0 {
                    return PerfSize { owner: owner };
                }
                level--;
                at = path.calls[level];
                id = perf_actual(p, at, v.root);
                removed += v.low;
                continue;
            }
        }
        let span = perf_width(p, x, id, at, 28, fuel);
        return PerfSize { span: perf_interval(span, T_MINUS, perf_exact(removed)) };
    }
    return PerfSize {};
}

struct PerfSearch {
    minimum: i64 = 9223372036854775807,
    maximum: i64 = 0,
    gap: i64 = 9223372036854775807,
    paths: i64 = 0,
    blocker: i64 = -1,
    fuel: i64 = 16384,
}

recursive fn perf_fits_on(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    prefix: bool,
    result: PerfSearch&
) -> bool {
    if result.fuel <= 0 { return false; }
    let input = p.nodes[site].first;
    if input < 0 { return false; }
    let s = perf_size_on(p, x, path, input, site, result.fuel);
    let t = perf_size_on(p, x, path, p.nodes[input].next, site, result.fuel);
    if s.owner >= 0 || t.owner >= 0 {
        if path.count >= path.calls.len ||
            s.owner >= 0 && t.owner >= 0 && s.owner != t.owner { return false; }
        var edge = perf_incoming(p, x, max(s.owner, t.owner));
        var followed = false;
        while edge >= 0 && result.fuel > 0 {
            result.fuel--;
            let call = x.callers[edge].id;
            if !perf_dead_arm(p, x, call) {
                // A sibling argument may empty either buffer before its
                // slice is taken, even when both actuals look like names.
                if !perf_stable_arguments(p, x, call, result.fuel) ||
                    !perf_fits_on(p, x, perf_prepend(path, call), site, prefix, result) {
                    return false;
                }
                followed = true;
            }
            edge = x.callers[edge].next;
        }
        return followed && result.fuel > 0;
    }
    if s.span.high < s.span.low ||
        t.span.high < t.span.low ||
        t.span.low <= 0 ||
        t.span.high > s.span.low ||
        prefix &&
        t.span.high > 16 {
        if path.count > 0 {
            result.blocker = p.nodes[path.calls[0]].token;
        }
        return false;
    }
    result.minimum = min(result.minimum, t.span.low);
    result.maximum = max(result.maximum, t.span.high);
    result.gap = min(result.gap, s.span.low - t.span.high);
    result.paths++;
    return result.fuel > 0;
}

fn perf_search_cost(p: const Program&, x: const PerfContext&, row: LintRow&) -> bool {
    let source = row.evidence.input;
    let site = row.evidence.query;
    var audit = PerfAudit { reason: "early-hit" };
    if source < 0 || site < 0 || p.nodes[source].next < 0 {
        row.evidence.skipped = "unknown-input";
        row.detail = "No recommendation. The input sizes and early exits could not be established.";
        return false;
    }
    if perf_byte_probe(row.rule) {
        let input = perf_argument_width(p, x, source, site, audit.fuel);
        row.evidence.threshold = 4;
        row.evidence.metric = "initial nonmatching bytes";
        if input.low >= 4 &&
            input.high >= input.low &&
            perf_read_paths(p, x, PerfPath {}, row, audit) &&
            audit.paths > 0 {
            row.evidence.paths = audit.paths;
            row.evidence.minimum = 4;
            return true;
        }
        perf_store_evidence(audit, row.evidence);
        row.evidence.skipped = if audit.fuel <= 0 { "analysis-limit" } else { audit.reason };
        row.detail = "No recommendation. A search that stops on an early hit can be cheaper. Four nonmatching initial bytes could not be established on every path.";
        return false;
    }
    let prefix = row.rule == "prefix-test" || row.rule == "prefix-search";
    var result = PerfSearch {};
    if perf_fits_on(p, x, PerfPath {}, site, prefix, result) && result.paths > 0 {
        row.evidence.metric = "input bytes beyond the needle";
        row.evidence.minimum = result.gap;
        row.evidence.needle_min = result.minimum;
        row.evidence.needle_max = result.maximum;
        row.evidence.paths = result.paths;
        return true;
    }
    row.evidence.blocker = result.blocker;
    row.evidence.skipped = if result.fuel <= 0 { "analysis-limit" } else { "needle-size" };
    row.detail = if prefix {
        "No recommendation. A prefix comparison can lose on an early exit or a long matching prefix. Require a fitting, nonempty needle of at most 16 bytes."
    } else {
        "No recommendation. An empty or oversized needle can exit without a byte scan. A nonempty fit was not established for every call."
    };
    return false;
}
