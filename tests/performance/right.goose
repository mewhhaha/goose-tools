struct Item {
    id: i32,
    flags: u32,
    order: u8,
    mark: bool,
}

root struct Table {
    entries: Item[>..] = [],
    levels: i64[>..] = [],
}

fn fixed(high: i64) {
    var codes: u8[96] = [0; 96];
    for k in 96 { codes[k] = (k + 1) as u8; }
    var i = high;
    while i > 0 {
        codes[i] = codes[i - 1];
        i -= 1;
    }
    print(codes, i);
}

fn saved(items: const u8[:]) {
    var a: u8[>..] = [];
    a.append("base");
    let start = a.len;
    a.append(items);
    var k = a.len - 1;
    while k > start {
        a[k] = a[k - 1];
        k -= 1;
    }
    print(a, k);
}

fn signed(data: Table&, low: i64, high: i64) {
    if data.entries.len < 48 { return; }
    var m = high;
    while m > low {
        data.entries[m] = data.entries[m - 1];
        m -= 1;
    }
    if data.levels.len < 48 { return; }
    var start = low;
    var j = high;
    while j > start {
        data.levels[j] = data.levels[j - 1];
        j -= 1;
    }
    for item in data.entries {
        print(item.id, item.flags, item.order, item.mark);
    }
    print(data.levels, j, m, start, src_line());
}

fn main() {
    fixed(32);
    fixed(95);
    saved("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789");
    var data = Table {};
    for i in 48 {
        data.entries.push(Item { i as i32, (i * 3) as u32, i as u8, i % 2 == 0 });
        data.levels.push(i + 11);
    }
    signed(data, 0, 35);
    signed(data, 3, 42);
}
