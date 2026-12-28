import std;

fn window(s: const u8[:], lo: i64, hi: i64) -> const u8[:] {
    return s[lo..hi];
}

fn drop(s: const u8[:], n: i64) -> const u8[:] {
    return s[n..];
}

fn select_part(s: const u8[:], end: i64, n: i64) -> const u8[:] {
    let v = window(s, n, end);
    return drop(v, 2);
}

fn write_view(s: u8[:]) -> u8[:] {
    return s[1..];
}

fn poke(s: u8[:], n: i64, q: u8) {
    s[n] = q;
}

fn probe(data: u8[:], q: u8) {
    let key = select_part(data[1..], 43, 3);
    let dst = write_view(data);
    let a = hash(key);
    dst[4] = q;
    poke(data, 44, q);
    let b = hash(key);
    print(a, b, data[5], data[44]);

    let c = hash(key);
    dst[5] = 123;
    let d = hash(key);
    print(c, d);

    let tail = drop(window(data, 2, 31), 4);
    let e = hash(tail);
    data[31] = q;
    let f = hash(tail);
    print(e % 257, f % 239, data[31]);
}

fn main() {
    var data: u8[64] = [3; 64];
    for i in 12 {
        data[6] = i as! u8;
        probe(data, (i + 1) as! u8);
    }
}
