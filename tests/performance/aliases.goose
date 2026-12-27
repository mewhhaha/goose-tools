import std;

fn trial(a: const u8[:], b: const u8[:]) {
    let v = a[..];
    let x = v[2..7];
    let y = a[2..7];
    let c = x;
    let d = a[0..a.len];
    let p = find(x, b);
    let z = find(y, b);
    let s = find(c, b);
    let e = find(d, b);
    let f = find(a, b);
    let h = hash(x);
    let k = a[1..];
    let m = k[1..6];
    let r = hash(m);
    print(p, z, s, e, f, h, r);
}

fn main() {
    trial("abcdefghij", "c");
}
