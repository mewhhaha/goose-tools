import std;

fn put(dst: u8[:], idx: i64, v: u8) {
    dst[idx] = v;
}

fn mark(dst: u8[:], idx: i64, v: u8) {
    dst[(idx & 7) + 1] = v;
}

fn update(data: u8[:], index: i64, v: u8) {
    let key: const u8[:] = data[16..48];
    let left = data[8..];
    let a = hash(key);
    left[index & 7] = v;
    let b = hash(key);
    print(a, b, data);

    let c = hash(key);
    put(data[48..], index & 15, v);
    let d = hash(key);
    print(c, d, data);

    let e = hash(key);
    data[(index & 7) + 9] = v;
    let f = hash(key);
    print(e, f, data);

    for j in 17 {
        let g = hash(key);
        mark(data[7..], j, v);
        let h = hash(key);
        print(g, h, data);
    }
}

fn main() {
    var data: u8[64] = [3; 64];
    update(data, -1, 7);
    update(data, 0, 8);
    update(data, 31, 9);
}
