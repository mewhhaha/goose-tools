import std;

fn put(dst: u8[:], at: i64, v: u8) {
    dst[at] = v;
}

fn visit(data: u8[:], row: i64, lane: i64, v: u8) {
    let key: const u8[:] = data[16..48];

    let a = hash(key);
    data[5 + 43 * (row % 3) + (lane & 7)] = v;
    let b = hash(key);
    print(a, b, data);

    let tile = data[2 + 64 * (row & 3)..];
    let c = hash(key);
    put(tile, 6 + (lane & 7), v);
    let d = hash(key);
    print(c, d, tile);

    let e = hash(key);
    data[(row & 72) + (lane & 72)] = v;
    let f = hash(key);
    print(e, f, data);

    let g = hash(key);
    data[2 * (row & 32) + 3 * (lane % 6)] = v;
    let h = hash(key);
    print(g, h, data);
}

fn main() {
    var data: u8[208] = [3; 208];
    visit(data, 8, 8, 7);
    visit(data, -1, -1, 8);
    visit(data, -9223372036854775807 - 1, 9223372036854775807, 9);
}
