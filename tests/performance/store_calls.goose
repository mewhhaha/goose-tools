import std;

// The call and both stores stay in place, including their bounds checks.
fn stamp(left: u8[:], right: u8[:], v: u8) {
    left[0] = v;
    right[1] = v;
}

fn mark(s: u8[:], i: i64, v: u8) {
    s[i + 1] = v;
}

fn observe(data: u8[:], other: u8[:], v: u8) {
    let x: const u8[:] = data[6..38];
    let y: const u8[:] = data[40..72];
    let tail = data[1..];
    let a = hash(x);
    stamp(tail, data[37..], v);
    let b = hash(x);
    print(a, b, data);

    let f = compare(x, y);
    stamp(tail, data[38..], v);
    let g = compare(y, x);
    print(f, g, data);

    for i in 4 {
        let c = max(x);
        mark(tail, i, v);
        let d = max(x);
        print(c, d, data);
    }
    // A caller can pass data[5..] as other.
    let before = hash(x);
    stamp(tail, other, v);
    let after = hash(x);
    print(before, after, data, other);
}

fn main() {
    var a: u8[80] = [3; 80];
    var b: u8[80] = [1; 80];
    observe(a, b, 5);
    observe(a, a[5..], 7);
    observe(a[2..], a[6..], 9);
}
