import std;

fn trial(
    s: const u8[:],
    t: const u8[:],
    u: const u8[:],
    q: u8,
    r: u8
) {
    let a = find(s, t);
    let b = ends_with(s, t);
    print(a, b);
    let c = rfind(s, t);
    let d = starts_with(s, t);
    let e = position(s, q);
    let f = contains(s, r);
    let g = compare(s, t);
    let h = compare(t, u);
    print(g, h);
    let i = find(s, t);
    let j = starts_with(t, s);
    let k = rfind(s, t);
    let l = ends_with(s, u);
    let m = position(s, r);
    print(s);
    let o = contains(s, r);
    let x = compare(s, t);
    let y = compare(t, s[..]);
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
        o,
        x,
        y
    );
}

fn main() {
    trial(
        "a",
        "b",
        "a",
        1,
        2
    );
}
