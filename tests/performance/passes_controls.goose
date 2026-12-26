import std;

fn effect() -> u8 {
    print("effect");
    return 0;
}

fn verify(
    s: const u8[:],
    n: i64,
    q: u8
) {
    var x: u8[>..] = [];
    x.append(s);
    var y = copy(x);
    sort(x);
    sort(y);
    sort(x) { a, b =>
        a > b
    };
    sort(x) { a, b =>
        a > b
    };
    reverse(x);
    print(x);
    reverse(x);
    reverse(y);
    to_upper(y);
    to_lower(y);
    to_lower(x);
    fill(x, effect());
    fill(x, q);
    fill(y, q);
    dedup(y);
    y.push(q);
    dedup(y);
    push_n(x, q, 1);
    push_n(x, q, 0);
    push_n(x, q, -1);
    push_n(x, effect(), n);
    make_heap(x);
    make_heap(y);
    make_heap(x) { a, b =>
        a > b
    };
    make_heap(x) { a, b =>
        a > b
    };
    var b = copy(x);
    sort(b);
    let lo = b[0];
    print(b, lo);
    var c = copy(x);
    stable_sort(c);
    let mid = c[n];
    var d = copy(x);
    sort(d) { a, b =>
        a > b
    };
    let hi = d[0];
    var e = copy(x);
    make_heap(e);
    let last = e[e.len - 1];
    var f: f64[>..] = [1.0, 2.0];
    sort(f);
    sort(f);
    make_heap(f);
    make_heap(f);
    dedup(f);
    dedup(f);
    var r = copy(f);
    sort(r);
    let head = r[0];
    let saved = words(s);
    let count = saved.len;
    let more = copy(x);
    x.push(q);
    let amount = more.len;
    var mutable = copy(y);
    let size = mutable.len;
    let pair = concat(s, s);
    x.append(pair);
    print(
        mid,
        hi,
        last,
        head,
        saved,
        count,
        amount,
        size,
        pair.len
    );
}

fn main() {
    verify("aba", 0, 1);
}
