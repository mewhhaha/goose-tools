import std;

fn window(data: const u8[:], lo: i64, hi: i64) -> const u8[:] {
    return data[lo..hi];
}

fn visit(data: u8[:], at: i64, byte: u8) {
    let saved = window(data, 3, 74);
    let key = saved[5..37];
    let mid = saved[2..39];
    let other = mid[3..35];
    let a = hash(key);
    data[7] = byte;
    let b = hash(other);
    print(a, b, data);

    let c = hash(other);
    data[40] = byte;
    let later = saved[5..37];
    let d = hash(later);
    print(c, d, data);

    let e = hash(key);
    data[8] = byte;
    let f = hash(other);
    print(e, f, data);

    let end = saved[39..];
    let g = hash(end);
    data[at & 7] = byte;
    let h = hash(end);
    print(g, h, data);
}

fn main() {
    var data: u8[80] = [3; 80];
    visit(data, -1, 23);
    visit(data, 0, 31);
}
