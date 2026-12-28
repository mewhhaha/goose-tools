import std;

fn put(dst: u8[:], at: i64, v: u8) {
    dst[at] = v;
}

fn visit(data: u8[:], index: i64, v: u8) {
    let key: const u8[:] = data[16..48];
    let prefix = data[0..16];
    let a = hash(key);
    prefix[3 + 3 * (index % 5)] = v;
    let b = hash(key);
    print(a, b, data);

    let c = hash(key);
    put(data[48..], (index & 3) * 4, v);
    let d = hash(key);
    print(c, d, data);

    let e = hash(key);
    data[4 + 3 * (index % 5)] = v;
    let f = hash(key);
    print(e, f, data);

    let g = hash(key);
    data[48 + index % 16] = v;
    let h = hash(key);
    print(g, h, data);
}

fn main() {
    var data: u8[64] = [3; 64];
    visit(data, -1, 7);
    visit(data, -9223372036854775807 - 1, 8);
    visit(data, 0, 9);
    visit(data, 9223372036854775807, 10);
}
