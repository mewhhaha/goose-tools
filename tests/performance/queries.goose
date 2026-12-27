import std;

fn query(
    s: const u8[:],
    t: const u8[:],
    q: u8,
    n: i64
) {
    let a = starts_with(s, t);
    let b = starts_with(s, t);
    let c = ends_with(s, t);
    let d = ends_with(s, t);
    let e = sum(s);
    let f = sum(s);
    let g = min(s);
    let h = min(s);
    let i = max(s);
    let j = max(s);
    let k = hash(s);
    let l = hash(s);
    let m = compare(s, t);
    let o = compare(s, t);
    let x = contains(s, q);
    let y = contains(s, q);
    var total: u64 = 0;
    for r in n {
        total ^= hash(s);
    }
    var tally: u8 = 0;
    for r in n {
        tally += sum(s);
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
        o,
        x,
        y,
        total,
        tally,
        position(s, q) == 0
    );
}

fn main() {
    query("xyzabc0123456789", "x", 'q', 0);
    query("xyzzzy0123456789", "y", 'q', 1);
    query(" x x\0y 0123456789", "", 0, 3);
    query("abcdefghijklmnopqrstuvwxyz0123456789", "89", 'g', 4);
}
