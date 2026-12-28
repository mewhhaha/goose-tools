// The standard find checks the first byte before comparing a complete
// candidate. Its empty-needle and too-long-needle paths do no scan.
// Model the byte and substring cases separately.
import performance.frequency;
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

// The standard find tries every start in order. Even a long input
// can return at zero. Witness one mismatching byte for each of the
// first four starts, then protect the bytes actually used on both
// sides against writes. A later unknown byte need not spoil the proof.
fn perf_late_head(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    left: PerfRegion,
    right: PerfRegion,
    width: i64,
    audit: PerfAudit&
) -> bool {
    var s = PerfSeed {};
    var t = PerfSeed {};
    audit.reason = "early-hit";
    if width < 1 ||
        width > 16 ||
        !perf_seed(p, x, left, width + 3, s, audit.fuel) ||
        !perf_seed(p, x, right, width, t, audit.fuel) { return false; }
    var a = PerfRead { region: left, width: 0, seed: s.init };
    var b = PerfRead { region: right, width: 0, seed: t.init };
    for start in 4 {
        var i = 0;
        while i < width && s.bytes[start + i] == t.bytes[i] { i++; }
        if i == width { return false; }
        a.width = max(a.width, start + i + 1);
        b.width = max(b.width, i + 1);
    }
    audit.reason = "unknown-effect";
    return perf_read_unchanged(p, x, path, a, site, audit) &&
        perf_read_unchanged(p, x, path, b, site, audit);
}

fn perf_search_owner(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    input: i64,
    bytes: bool,
    region: PerfRegion&,
    size: PerfSize,
    fuel: i64&
) -> i64 {
    // Even when a fixed-size slice gives its length locally, its bytes
    // can still belong to a parameter of the caller.
    if !bytes || size.owner >= 0 { return size.owner; }
    region = perf_region(p, x, path, input, fuel);
    if perf_base_parameter(p, region) {
        return p.symbols[region.root].owner;
    }
    return -1;
}

// A search and a second, cheaper test can execute independently.
// Limit how much work can precede a dependency on the search result.
// Count possible starts, not byte comparisons or machine cycles.
let PERF_SEARCH_LIMIT: i64 = 2;

// Only forward checked, unchanged const slice parameters. A by-value
// array in an intermediate frame can have its own, modified contents.
fn perf_search_actual(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    input: i64
) -> i64 {
    var id = input;
    var level = path.count;
    while level > 0 {
        if id < 0 { return -1; }
        let n = p.nodes[id];
        if n.kind != N_NAME ||
            n.symbol < 0 ||
            n.type_id < 0 ||
            x.changed[n.symbol] ||
            p.symbols[n.symbol].flags != S_PARAMETER { return -1; }
        let ty = p.types[n.type_id];
        if ty.kind != TY_SLICE ||
            ty.flags != TF_CONST ||
            ty.element != TYPE_U8 ||
            ty.storage != 0 ||
            ty.length_storage >= 0 { return -1; }
        level--;
        id = perf_actual(p, path.calls[level], n.symbol);
    }
    return id;
}

fn perf_immediate_base(p: const Program&, input: i64) -> i64 {
    let n = p.nodes[input];
    let base = if n.kind == N_SLICE { n.left } else { input };
    if base < 0 || p.nodes[base].kind != N_NAME { return -1; }
    return p.nodes[base].symbol;
}

// Equal bytes guarantee a match by that start, possibly earlier.
// A may-alias result would be insufficient. Require two direct views
// of one stable binding in one frame, or compare decoded literals.
fn perf_search_work(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    input: i64,
    s: PerfBounds,
    t: PerfBounds,
    direction: i64,
    fuel: i64&
) -> i64 {
    let all = if s.high == PERF_MAX { PERF_MAX } else { s.high - t.low + 1 };
    if all <= 1 { return all; }
    let a = perf_search_actual(p, x, path, input);
    let b = perf_search_actual(p, x, path, p.nodes[input].next);
    if a < 0 || b < 0 { return all; }
    let left = perf_region(p, x, PerfPath {}, a, fuel);
    let right = perf_region(p, x, PerfPath {}, b, fuel);
    let base = perf_immediate_base(p, a);
    if base >= 0 &&
        base == perf_immediate_base(p, b) &&
        !x.changed[base] &&
        left.root >= 0 &&
        left.root == right.root &&
        left.field == right.field &&
        left.axis != -2 &&
        left.axis == right.axis {
        let start = right.offset - left.offset;
        if start >= 0 && start <= s.low - t.high {
            if direction > 0 { return start + 1; }
            if all < PERF_MAX { return all - start; }
        }
    }
    if left.literal < 0 ||
        right.literal < 0 ||
        s.low != s.high ||
        t.low != t.high ||
        t.low > 16 { return all; }
    var needle = PerfSeed {};
    if !perf_seed(p, x, right, t.low, needle, fuel) { return all; }
    for k in min(all, PERF_SEARCH_LIMIT) {
        var candidate = left;
        candidate.offset += if direction > 0 { k } else { all - 1 - k };
        var bytes = PerfSeed {};
        if !perf_seed(p, x, candidate, t.low, bytes, fuel) { break; }
        var i = 0;
        while i < t.low && bytes.bytes[i] == needle.bytes[i] { i++; }
        if i == t.low { return k + 1; }
    }
    return all;
}

struct PerfSearch {
    direction: i64 = 0,
    starts: i64 = 0,
    limiting_call: i64 = -1,
    boundary: bool = false,
    duplicate: bool = false,
    position: bool = false,
    repeated: bool = false,
    repeated_at: i64 = -1,
    repeated_window: bool = false,
    minimum: i64 = 9223372036854775807,
    maximum: i64 = 0,
    gap: i64 = 9223372036854775807,
    paths: i64 = 0,
    audit: PerfAudit = PerfAudit { reason: "needle-size" },
}

// A caller that supplies constants may execute only once, while a
// separate call on changing storage is in a loop. Check the precise
// sequence of calls for this argument pair, including wrappers and
// loops above the frame that supplied the inputs.
fn perf_repeated_pair(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    result: PerfSearch&
) -> bool {
    var check = PerfAudit { fuel: result.audit.fuel };
    let depth = path.calls.len - path.count;
    let repeated = !perf_outside_loops(p, x, path, site, depth, check);
    if repeated {
        result.repeated_at = if check.blocker >= 0 { check.blocker } else {
            result.audit.blocker
        };
    }
    result.audit.fuel = check.fuel;
    return repeated;
}

// The index can alternate between an immediate hit and a full miss.
// Even two adjacent calls have lost time after reuse. Protect every
// byte that can affect this search, not just a nonmatching prefix.
fn perf_stable_position(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    source: PerfRegion,
    size: PerfBounds,
    target: PerfByteSource,
    audit: PerfAudit&
) -> bool {
    audit.reason = "variable-scan";
    if target.value < 0 {
        if target.token >= 0 { audit.blocker = target.token; }
        return false;
    }
    if size.low < 1 || size.low != size.high || size.low > 2147483647 { return false; }
    var seed = -1;
    // Even *fixed* targets can alternate between an immediate hit
    // and a long miss at different sites in the same hot loop.
    let width = perf_probe_width(p, x, source, target.value, 4, size.low, audit.fuel, seed);
    if width < 4 {
        audit.reason = "early-hit";
        return false;
    }
    let read = PerfRead { region: source, width: width, seed: seed };
    if !perf_read_unchanged(p, x, path, read, site, audit) {
        audit.reason = "variable-scan";
        return false;
    }
    return true;
}

recursive fn perf_fits_on(
    p: const Program&,
    x: const PerfContext&,
    path: PerfPath,
    site: i64,
    prefix: bool,
    result: PerfSearch&
) -> bool {
    if result.audit.fuel <= 0 { return false; }
    let input = p.nodes[site].first;
    if input < 0 { return false; }
    let s = perf_size_on(p, x, path, input, site, result.audit.fuel);
    let next = p.nodes[input].next;
    if next < 0 { return false; }
    var left = PerfRegion {};
    var right = PerfRegion {};
    var t = PerfSize {};
    var target = PerfByteSource {};
    let bytes = prefix || result.boundary || result.duplicate;
    let a = perf_search_owner(p, x, path, input, bytes, left, s, result.audit.fuel);
    var b = -1;
    if result.position {
        target = perf_byte_source(p, x, path, next, result.audit.fuel);
        b = target.owner;
        result.audit.reason = "variable-scan";
    } else {
        t = perf_size_on(p, x, path, next, site, result.audit.fuel);
        b = perf_search_owner(p, x, path, next, bytes, right, t, result.audit.fuel);
        result.audit.reason = "needle-size";
    }
    if a >= 0 || b >= 0 {
        if path.count >= path.calls.len || a >= 0 && b >= 0 && a != b { return false; }
        var edge = perf_incoming(p, x, max(a, b));
        var followed = false;
        while edge >= 0 && result.audit.fuel > 0 {
            result.audit.fuel--;
            let call = x.callers[edge].id;
            if !perf_dead_caller(p, x, call, path.calls.len - path.count, result.audit.fuel) {
                // A sibling argument may empty either buffer before its
                // slice is taken, even when both actuals look like names.
                if !perf_stable_arguments(p, x, call, result.audit.fuel) ||
                    !perf_fits_on(p, x, perf_prepend(path, call), site, prefix, result) {
                    return false;
                }
                followed = true;
            }
            edge = x.callers[edge].next;
        }
        return followed && result.audit.fuel > 0;
    }
    if path.count > 0 {
        result.audit.blocker = p.nodes[path.calls[0]].token;
    }
    if result.position {
        if perf_repeated_pair(p, x, path, site, result) {
            result.repeated = true;
            if !perf_stable_position(p, x, path, site, left, s.span, target, result.audit) {
                return false;
            }
        }
        result.audit.blocker = -1;
        result.paths++;
        return result.audit.fuel > 0;
    }
    // An empty or oversized needle can finish without a comparison.
    // On repeated boundary tests even fitting literal pairs have
    // regressed. Do not mix straight and repeated paths.
    if result.duplicate {
        let constants = result.boundary && left.root < 0 && right.root < 0;
        let fits = s.span.high >= s.span.low &&
            t.span.high >= t.span.low &&
            t.span.low > 0 &&
            t.span.high <= s.span.low;
        if (constants || !fits) && perf_repeated_pair(p, x, path, site, result) {
            result.audit.reason = if constants { "repeated-input" } else { "needle-size" };
            result.audit.blocker = result.repeated_at;
            return false;
        }
        // Only publish bounds if every path contributes. A separate
        // one-off use can have a needle of unknown size.
        result.minimum = if fits { min(result.minimum, t.span.low) } else { 0 };
        if fits {
            result.maximum = max(result.maximum, t.span.high);
        }
        result.audit.blocker = -1;
        result.paths++;
        return result.audit.fuel > 0;
    }
    if s.span.high < s.span.low ||
        t.span.high < t.span.low ||
        t.span.low <= 0 ||
        t.span.high > s.span.low ||
        prefix &&
        t.span.high > 16 {
        return false;
    }
    if prefix {
        result.audit.reason = "early-hit";
        if s.span.low - t.span.high < 4 ||
            !perf_late_head(p, x, path, site, left, right, t.span.low, result.audit) {
            return false;
        }
    }
    if result.direction != 0 {
        let work = perf_search_work(
            p,
            x,
            path,
            input,
            s.span,
            t.span,
            result.direction,
            result.audit.fuel
        );
        // A boundary test can finish at its first byte. At the second
        // start, the search can still compare the whole needle. Making
        // the cheap test wait has lost time for both directions in loops.
        // Match repetition to THIS pair. A repeated exact fit elsewhere
        // must not disqualify an independent single call with two starts.
        // With two literals even a first-position hit has lost time.
        let constants = left.root < 0 && right.root < 0;
        if result.boundary && !result.repeated && (constants || work == 2) {
            result.repeated = perf_repeated_pair(p, x, path, site, result);
            result.repeated_window = result.repeated && !constants;
        }
        if work > result.starts {
            result.starts = work;
            result.limiting_call = result.audit.blocker;
        }
    }
    result.audit.blocker = -1;
    result.audit.reason = "needle-size";
    result.minimum = min(result.minimum, t.span.low);
    result.maximum = max(result.maximum, t.span.high);
    result.gap = min(result.gap, s.span.low - t.span.high);
    result.paths++;
    return result.audit.fuel > 0;
}

// Input length says nothing about an immediate hit. Keeping position
// live across a write has also lost time on alternating hits and misses
// beyond the first four bytes. Protect the result on each path. The
// semantic proof between the two reads is separate from this cost veto.
fn perf_byte_cost(
    p: const Program&,
    x: const PerfContext&,
    row: LintRow&,
    input: PerfBounds,
    audit: PerfAudit&
) -> bool {
    row.evidence.minimum = -1;
    row.evidence.threshold = 4;
    row.evidence.metric = "initial nonmatching bytes";
    let position = row.rule == "duplicate-scan";
    if position && (input.low != input.high || input.low > 2147483647) {
        row.evidence.skipped = "variable-scan";
        row.detail = "No edit. Reusing an index across a write can lose time on mixed hits and misses. A single input length was not established.";
        return false;
    }
    let span = if position { input.low } else { -1 };
    if input.low >= 4 &&
        input.high >= input.low &&
        perf_read_paths(p, x, PerfPath {}, row, audit, span) &&
        audit.paths > 0 {
        row.evidence.paths = audit.paths;
        row.evidence.minimum = 4;
        if position {
            row.evidence.ownership = "disjoint intervening stores and stable search bytes through the hit or end on each path";
        }
        return true;
    }
    perf_store_evidence(audit, row.evidence);
    if position && audit.fuel > 0 && audit.reason == "possible-overlap" {
        row.evidence.skipped = "variable-scan";
        row.detail = "No edit. An earlier write can change the first hit or turn a hit into a miss. Keeping the index live across another store can cost more on mixed searches.";
        return false;
    }
    row.evidence.skipped = if audit.fuel <= 0 { "analysis-limit" } else { audit.reason };
    row.detail = "No recommendation. A search that stops on an early hit can be cheaper. Four nonmatching initial bytes could not be established on every path.";
    return false;
}

fn perf_repeated_query_cost(p: const Program&, x: const PerfContext&, row: LintRow&) -> bool {
    let site = row.evidence.query;
    var check = PerfAudit {};
    if perf_outside_loops(p, x, PerfPath {}, site, 12, check) { return true; }
    let input = row.evidence.input;
    let next = if input >= 0 { p.nodes[input].next } else { -1 };
    let position = next >= 0 && p.nodes[next].type_id == TYPE_U8;
    if position {
        row.evidence.threshold = 4;
        row.evidence.metric = "initial nonmatching bytes on repeated paths";
    }
    var result = PerfSearch {
        boundary: row.rule == "duplicate-boundary",
        duplicate: true,
        position: position
    };
    if check.fuel > 0 &&
        perf_fits_on(p, x, PerfPath {}, site, false, result) &&
        result.paths > 0 {
        row.evidence.paths = result.paths;
        if position && result.repeated {
            row.evidence.minimum = 4;
            row.evidence.ownership = "fixed target and stable bytes through the hit or end on each repeated path";
        } else if !position && result.minimum > 0 && result.maximum < PERF_MAX {
            row.evidence.needle_min = result.minimum;
            row.evidence.needle_max = result.maximum;
        }
        return true;
    }
    let reason = if check.fuel <= 0 || result.audit.fuel <= 0 { "analysis-limit" } else {
        result.audit.reason
    };
    row.evidence.skipped = reason;
    perf_store_evidence(result.audit, row.evidence);
    row.detail = if reason == "analysis-limit" {
        "No edit. The analysis reached its limit before checking every caller path."
    } else if reason == "early-hit" {
        "No edit. Sharing an index can cost more when one caller exits early. Four initial nonmatching bytes were not established on every repeated path."
    } else if position {
        "No edit. Sharing an index can cost more on mixed hits and misses in a loop. A fixed target and stable bytes through the first hit or end were not established on every repeated path."
    } else if reason == "repeated-input" {
        "No edit. Reusing the first result has cost time inside loops on two literal inputs. The analysis could not exclude that case on every path."
    } else {
        "No edit. This query can exit without comparing any bytes. A nonempty fit was not established on every repeated path."
    };
    return false;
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
        return perf_byte_cost(p, x, row, input, audit);
    }
    let prefix = row.rule == "prefix-test" || row.rule == "prefix-search";
    if prefix {
        row.evidence.metric = "excluded initial candidate positions";
        row.evidence.threshold = 4;
    }
    var result = PerfSearch {
        direction: row.evidence.search_direction,
        boundary: row.evidence.search_direction != 0 && row.rule != "reuse-search-hit"
    };
    if perf_fits_on(p, x, PerfPath {}, site, prefix, result) && result.paths > 0 {
        if prefix {
            row.evidence.minimum = 4;
        } else {
            row.evidence.metric = "input bytes beyond the needle";
            row.evidence.minimum = result.gap;
        }
        row.evidence.needle_min = result.minimum;
        row.evidence.needle_max = result.maximum;
        row.evidence.paths = result.paths;
        if result.direction != 0 {
            row.evidence.metric = "candidate starts in the first search";
            row.evidence.minimum = 1;
            row.evidence.maximum = if result.starts < PERF_MAX { result.starts } else { -1 };
            // An adjacent predicate pair can eliminate find altogether.
            // If that is impossible, retaining find for two booleans
            // has lost even when the second start was a guaranteed hit.
            let loop_window = result.repeated_window && result.starts == 2;
            let ceiling = if row.rule == "reuse-prefix-test" || loop_window { 1 } else {
                PERF_SEARCH_LIMIT
            };
            row.evidence.ceiling = ceiling;
            if result.starts > ceiling {
                row.evidence.blocker = if loop_window { result.repeated_at } else {
                    result.limiting_call
                };
                row.evidence.skipped = "search-window";
                row.detail = if loop_window {
                    "No edit. A second candidate can compare the entire needle while the boundary test can stop at one byte. Reusing the index has slowed this case in a loop. A single candidate on each repeated path was not established."
                } else if ceiling == 1 {
                    "No edit. Keeping find for two prefix tests took longer even with a guaranteed hit at the second start. The scan could not be removed as part of this pair."
                } else {
                    "No edit. A long first search can dominate a cheap second test. Reuse was slower in measured examples. A short enough search was not established for every call."
                };
                return false;
            }
            if result.repeated {
                row.evidence.blocker = result.repeated_at;
                row.evidence.skipped = "repeated-input";
                row.detail = "No edit. Reusing an index for a boundary test was slower in loops over two literals. The analysis could not exclude repeated calls on constant inputs.";
                return false;
            }
        }
        return true;
    }
    perf_store_evidence(result.audit, row.evidence);
    row.evidence.skipped = if result.audit.fuel <= 0 { "analysis-limit" } else {
        result.audit.reason
    };
    row.detail = if prefix {
        "No recommendation. A prefix comparison can lose on an early hit. Require a needle of 1–16 bytes and evidence that find must visit at least five positions on every call."
    } else {
        "No recommendation. An empty or oversized needle can exit without a byte scan. A nonempty fit was not established for every call."
    };
    return false;
}
