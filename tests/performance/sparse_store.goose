import std;

fn put(dst: u8[:], at: i64, v: u8) {
    dst[at] = v;
}

fn visit(data: u8[:], index: i64, v: u8) {
    let key: const u8[:] = data[16..48];
    let out = data[7..];
    let a = hash(key);
    data[index & 71] = v;
    let b = hash(key);
    print(a, b, data);

    let c = hash(key);
    put(out, 8 * (index & 9), v);
    let d = hash(key);
    print(c, d, data);

    let e = hash(key);
    data[15 + 32 * (index % 2)] = v;
    let f = hash(key);
    print(e, f, data);

    let g = hash(key);
    data[15 + 33 * (index % 2)] = v;
    let h = hash(key);
    print(g, h, data);
}

fn main() {
    var data: u8[80] = [3; 80];
    visit(data, -1, 7);
    visit(data, -9223372036854775807 - 1, 8);
    visit(data, 0, 9);
    visit(data, 9223372036854775807, 10);
}
