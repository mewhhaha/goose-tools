// These builtin-only checks also work in entries with no std import.
root struct Owner {
    data: i64[>..] = [],
}

fn reduce(b: Owner&, n: i64) {
    b.data.resize(n, 4);
    if b.data.len > 0 {
        b.data.resize(b.data.len - 1);
    }
    if b.data.len >= 2 {
        b.data.resize(b.data.len - 2);
    }
    b.data.push(7);
    b.data.resize(b.data.len - 1);
    if b.data.len < 3 { return; }
    b.data.resize(b.data.len - 3);
    print(b.data.len);
    b.data.resize(0);
    print(b.data.len);
}

fn main() {
    var b = Owner {};
    reduce(b, 0);
    reduce(b, 2);
    reduce(b, 4);
    reduce(b, 8);
}
