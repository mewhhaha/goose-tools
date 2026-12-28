import std;

fn put(dst: u8[:], at: i64, v: u8) {
    dst[at] = v;
}

fn write(v: u8, dst: u8[:], i: i64) {
    put(dst[3..], i, v);
}

fn forward(src: u8[:], i: i64, v: u8) {
    write(v, src[2..], i);
}

fn both(left: u8[:], right: u8[:], v: u8) {
    left[1] = v;
    right[2] = v;
}

fn reverse(a: u8[:], b: u8[:], v: u8) {
    both(b, a[1..], v);
}

fn visit(data: u8[:], index: i64, v: u8) {
    let key: const u8[:] = data[16..48];
    let a = hash(key);
    forward(data[3..], index & 7, v);
    let b = hash(key);
    print(a, b, data);

    let c = hash(key);
    reverse(data[45..], data[14..], v);
    let d = hash(key);
    print(c, d, data);

    let e = hash(key);
    forward(data[4..], index & 7, v);
    let f = hash(key);
    print(e, f, data);

    let g = hash(key);
    forward(data[10..], (index % 2) * 33, v);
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
