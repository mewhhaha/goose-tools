import std;

fn steps(
    src: const u8[:],
    n: i64,
    q: u8
) {
    var a: u8[>..] = [];
    a.append(src);
    sort(a);
    sort(a);
    reverse(a);
    reverse(a);
    to_upper(a);
    to_upper(a);
    to_lower(a);
    to_lower(a);
    fill(a, 0);
    fill(a, 1);
    dedup(a);
    dedup(a);
    push_n(a, q, n);
    make_heap(a);
    make_heap(a);
    var h = copy(a);
    make_heap(h);
    let lowest = h[0];
    print(lowest);
    var b = copy(a);
    sort(b);
    let lo = b[0];
    var c = copy(a);
    stable_sort(c);
    let hi = c[c.len - 1];
    let tmp = words(src);
    let len1 = tmp.len;
    let all = copy(a);
    let len2 = all.len;
    let join = concat(src, src);
    a.append(join);
    print(
        lo,
        hi,
        len1,
        len2,
        a
    );
}

fn main() {
    steps("xyx", 32, 1);
}
