// Count requested elements in a repeated buffer workload. These are
// upper bounds on arguments and explicit stores. They never price a
// capacity change, allocation or the number of machine instructions.
import performance.probes;

// Even the one-element append control has lost time. Shrinking
// operations have no payload. Price both sides of any alias test.
let PERF_REFILL_LIMIT: i64 = 0;

fn perf_product(count: i64, units: i64) -> i64 {
    if units == 0 || count == 0 { return 0; }
    if units < 0 || count < 0 || units > PERF_MAX / count { return PERF_MAX; }
    return count * units;
}

fn perf_requested(
    visits: i64,
    elements: i64,
    token: i64,
    total: i64&,
    blocker: i64&
) -> bool {
    let n = perf_product(visits, elements);
    if n >= PERF_MAX - total {
        blocker = token;
        return false;
    }
    total += n;
    if total > PERF_REFILL_LIMIT && blocker < 0 { blocker = token; }
    return true;
}

fn perf_transfer_size(
    p: const Program&,
    x: const PerfContext&,
    id: i64,
    op: i64,
    fuel: i64&
) -> i64 {
    if op == 24 { return 1; }
    // A pop, pop_n or clear does not write new elements.
    if op == 26 || op == 27 || op == 29 { return 0; }
    let input = perf_second(p, id);
    if input < 0 { return PERF_MAX; }
    let count = if op == 28 {
        // Count the whole requested length, even when some of it
        // might have been present at the start of this operation.
        perf_amount(p, x, input, id, 24, fuel)
    } else {
        perf_width(p, x, input, id, 24, fuel)
    };
    return if count.high < count.low { PERF_MAX } else { count.high };
}
