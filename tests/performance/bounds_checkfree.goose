struct Edge {
    to: i64,
    weight: i64,
}

var table: i64[>..] = [];
var scratch_arr: i64[>..] = [];

fn helper_load(a: const i64[:], raw: i64) -> i64 {
    return a[raw];
}

fn shrink_scratch() {
    if scratch_arr.len > 8 {
        scratch_arr.pop();
    }
}

fn indirect_reads(
    data: const i64[:],
    order: const i64[:],
    edges: const Edge[:]
) -> i64 {
    var total = 0;
    for idx in order {
        total += data[idx];
    }
    for i in order.len {
        total += data[order[i]];
    }
    for e in edges {
        total += data[e.to] * e.weight;
    }
    return total;
}

fn dynamic_slice_loop(data: const u8[:], n: i64, width: i64) -> i64 {
    var acc = 0;
    for i in n {
        let win = data[i..i + width];
        acc += win.len;
    }
    return acc;
}

fn checkfree_candidate(a: u32 in table, raw: i64) -> i64 {
    return table[a] + table[raw];
}

fn checkfree_unrelated_guard(a: u32 in table, raw: i64) -> i64 {
    if table.len == 0 { return 0; }
    return table[a] + table[raw];
}

fn checkfree_mutated_guard(a: u32 in table, raw: i64) -> i64 {
    var idx = raw;
    if idx < 0 || idx >= table.len { return 0; }
    idx += 1;
    return table[a] + table[idx];
}

fn checkfree_stale_saved_len(a: u32 in table) -> i64 {
    let n = scratch_arr.len;
    var total = table[a];
    for i in n {
        shrink_scratch();
        total += scratch_arr[i];
    }
    return total;
}

fn checkfree_call_blocker(a: u32 in table, raw: i64) -> i64 {
    return table[a] + helper_load(table, raw);
}

fn checkfree_slice_blocker(a: u32 in table, lo: i64, hi: i64) -> i64 {
    let sub = table[lo..hi];
    return table[a] + sub.len;
}

fn main() {
    table.push(10);
    table.push(20);
    table.push(30);
    table.push(40);
    scratch_arr.push(1);
    scratch_arr.push(2);
    let data: i64[4] = [3, 5, 7, 11];
    let order: i64[3] = [0, 2, 1];
    let edges: Edge[2] = [Edge { to: 1, weight: 2 }, Edge { to: 3, weight: 4 }];
    let idx = 1 as u32 in table;
    print(
        indirect_reads(data, order, edges),
        dynamic_slice_loop("abcdefgh", 3, 2),
        checkfree_candidate(idx, 2),
        checkfree_unrelated_guard(idx, 2),
        checkfree_mutated_guard(idx, 1),
        checkfree_stale_saved_len(idx),
        checkfree_call_blocker(idx, 0),
        checkfree_slice_blocker(idx, 0, 2)
    );
}
