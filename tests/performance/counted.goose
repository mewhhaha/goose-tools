root struct Owner {
    data: i64[>..] = []
}

fn cut(b: Owner&) {
    if b.data.len >= 4 {
        for i in 4 {
            b.data.pop();
        }
    }
}

fn total(a: i64[>..]&) {
    if a.len < 4 { return; }
    for k in a.len {
        a.pop();
    }
}

fn suffix(a: i64[>..]&) {
    if a.len < 7 { return; }
    for k in 3..a.len {
        a.pop();
    }
}

fn sample(a: i64[>..]&, v: i64) {
    if a.len <= 1 { return; }
    let x = a[a.len - 1];
    if x >= v && x != 2 {
        a.resize(a.len - 1);
    }
    if a[0] != 10 { return; }
    a.resize(a.len - 1);
}

fn main() {
    var b = Owner {};
    for n in 33 {
        b.data.clear();
        for k in n {
            b.data.push(k + 10);
        }
        cut(b);
        print(b.data);
        sample(b.data, n);
        print(b.data);
        suffix(b.data);
        print(b.data);
        total(b.data);
        b.data.push(7);
        print(b.data);
    }
}
