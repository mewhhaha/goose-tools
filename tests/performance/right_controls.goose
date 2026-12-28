struct Holder {
    view: const u8[:],
}

fn effect(n: i64) -> i64 {
    print(n);
    return n;
}

fn controls(a: i64[>..]&, b: i64[>..]&, limit: i64, cursor: i64&) {
    var i = limit;
    while i >= 1 {
        a[i] = a[i - 1];
        i -= 1;
    }
    while i > 0 {
        b[i] = a[i - 1];
        i -= 1;
    }
    while i > 1 {
        a[i] = a[i - 2];
        i -= 1;
    }
    while i > 0 {
        a[i - 1] = a[i];
        i -= 1;
    }
    while i > 0 {
        a[i] = a[i - 1];
        i -= 2;
    }
    while i > 0 {
        a[i] = a[i - 1];
        print(i);
        i -= 1;
    }
    while i > 0 {
        a[i] = a[i - 1];
        i -= /* keep */ 1;
    }
    while i > effect(limit) {
        a[i] = a[i - 1];
        i -= 1;
    }
    while i > 0 && a[i - 1] > 4 {
        a[i] = a[i - 1];
        i -= 1;
    }
    while cursor > 0 {
        a[cursor] = a[cursor - 1];
        cursor -= 1;
    }
    while i > cursor {
        a[i] = a[i - 1];
        i -= 1;
    }
    while i > 0 {
        a[i] = a[i - 1];
        cursor -= 1;
    }
    var short: i64[3] = [0, 1, 2];
    while i > 0 {
        short[i] = short[i - 1];
        i -= 1;
    }
    var refs: Holder[>..] = [];
    refs.push(Holder { "a" });
    while i > 0 {
        refs[i] = refs[i - 1];
        i -= 1;
    }
    print(refs.len, short[0], i);
}

fn main() {
    var a: i64[>..] = [];
    var b: i64[>..] = [];
    var cursor = 0;
    controls(a, b, 0, cursor);
}
