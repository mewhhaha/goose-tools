var table: i64[>..] = [];

fn helper_safe(a: const i64[:]) -> i64 {
    var total = 0;
    for i in a.len {
        total += a[i];
    }
    return total;
}

checkfree fn checkfree_clean(a: u32 in table, b: u32 in table) -> i64 {
    return table[a] + table[b] + helper_safe(table);
}

checkfree fn checkfree_guarded_exit(a: u32 in table, raw: i64) -> i64 {
    if raw < 0 || raw >= table.len { return 0; }
    return table[a] + table[raw];
}

checkfree fn checkfree_slice_step(a: const i64[:]) -> i64 {
    var total = 0;
    for i in a.len {
        let head = a[..i];
        let win = a[0..i];
        let tail = a[i..];
        total += head.len + win.len + tail.len;
    }
    return total;
}

fn slice_step_with_typed_idx(a: const i64[:], t: u32 in table) -> i64 {
    var total = table[t];
    for i in a.len {
        let step = a[i..i + 1];
        let win = a[0..i + 1];
        total += step.len + win.len;
    }
    return total;
}

checkfree fn checkfree_saved_len(a: const i64[:]) -> i64 {
    let n = a.len;
    var total = 0;
    for i in n {
        total += a[i];
    }
    return total;
}

checkfree fn checkfree_min_len(a: const i64[:]) -> i64 {
    if a.len < 4 { return 0; }
    var total = a[0] + a[1] + a[2] + a[3];
    if a.len >= 2 {
        total += a[1];
    }
    return total;
}

fn proven_loop_patterns(
    data: const i64[:],
    order: const i64[:],
    typed_order: const (u32 in table)[:],
    n: i64
) -> i64 {
    var total = 0;
    for v, i in data {
        total += v + data[i];
    }
    for i in data.len {
        total += data[i];
    }
    for idx in typed_order {
        total += table[idx];
    }
    for idx in order {
        if idx >= 0 && idx < data.len {
            total += data[idx];
        }
    }
    for i in order.len {
        if order[i] >= 0 && order[i] < data.len {
            total += data[order[i]];
        }
    }
    for i in n {
        guard i >= 0 && i + 2 <= data.len else {
            break;
        }
        let win = data[i..i + 2];
        total += win.len;
    }
    let fixed: i64[8] = [
        1, 2, 3, 4, 5, 6, 7, 8
    ];
    for idx in order {
        total += fixed[0] + fixed[idx & 7];
    }
    if false {
        for idx in order {
            total += data[idx];
        }
    }
    for i in 1 {
        total += data[order[i]];
    }
    return total;
}

fn main() {
    table.push(10);
    table.push(20);
    table.push(30);
    let data: i64[4] = [3, 5, 7, 11];
    let order: i64[2] = [0, 1];
    let a = 0 as u32 in table;
    let b = 2 as u32 in table;
    let typed: (u32 in table)[2] = [a, b];
    print(
        checkfree_clean(a, b),
        checkfree_guarded_exit(a, 1),
        checkfree_slice_step(data),
        slice_step_with_typed_idx(data, a),
        checkfree_saved_len(data),
        checkfree_min_len(data),
        proven_loop_patterns(data, order, typed, 2)
    );
}
