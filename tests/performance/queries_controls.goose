import std;

fn effect(s: const u8[:]) -> const u8[:] {
    print(1);
    return s;
}

fn query(
    s: const u8[:],
    t: const u8[:],
    q: u8,
    n: i64
) {
    let a = starts_with(s, t);
    let b = ends_with(s, t);
    let c = ends_with(t, s);
    let d = sum(t);
    let e = sum(s);
    let f = min(s);
    let g = min(t);
    let h = max(s);
    let i = max(effect(s));
    let j = hash(s);
    print(n);
    let k = hash(s);
    let l = compare(s, t);
    let m = compare(t, s);
    let x = contains(s, q);
    let y = contains(t, q);
    var total: u64 = 0;
    for r in n {
        total ^= hash(effect(s));
    }
    var tally: u8 = 0;
    for r in n {
        tally += sum(s);
        print(r);
    }
    print(
        a,
        b,
        c,
        d,
        e,
        f,
        g,
        h,
        i,
        j,
        k,
        l,
        m,
        x,
        y,
        total,
        tally,
        position(s, q) == 1
    );
}

fn main() {
    query(
        "abc",
        "def",
        1,
        2
    );
}
