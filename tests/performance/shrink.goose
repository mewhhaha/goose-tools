// These builtin-only checks also work in entries with no std import.
root struct Owner {
    data: i64[>..] = [],
    seen: i64[>..] = [],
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

fn stack(b: Owner&) {
    b.data.resize(9, 0);
    let value = b.data[b.data.len - 1];
    b.data.resize(b.data.len - 1);
    print(value);
    let other = b.data[2];
    b.data.resize(b.data.len - 3);
    print(other);
    b.seen.push(b.data[b.data.len - 1]);
    b.data.resize(b.data.len - 1);
    while b.data.len > 0 && b.data[b.data.len - 1] == 0 {
        b.data.resize(b.data.len - 1);
    }
    print(b.data.len, b.seen[0]);
}

fn write(b: Owner&) {
    b.data.resize(10, 4);
    b.seen.resize(10, 42);
    let x = b.data[b.data.len - 1];
    b.seen[x] = 0;
    b.data.resize(b.data.len - 1);
    b.data[2] = 9;
    b.data.resize(b.data.len - 3);
    b.data[b.data.len - 1] = 18;
    b.data.resize(b.data.len - 1);
    print(b.data, b.seen);
}

fn main() {
    var b = Owner {};
    reduce(b, 0);
    reduce(b, 2);
    reduce(b, 4);
    reduce(b, 8);
    stack(b);
    write(b);
}
