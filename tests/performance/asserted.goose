fn fill(out: u8[..]&, input: u8[16]) {
    assert(out.cap - out.len >= 16);
    for i in 16 { out.push(5); }
    assert(out.len + 17 <= out.cap);
    out.push(31);
    for b in input { out.push(b); }
    print(out, input, out.cap);
}

fn put(out: u16[..19]&, x: u16[16]) {
    assert(out.len <= out.cap - 16);
    for i in 16 { out.push(x[i]); }
    print(out, x[0]);
}

fn main() {
    var p: u8[..] = [..38];
    p.push(42);
    let first: u8[16] = [1; 16];
    fill(p, first);
    print(p);
    var a: u16[..19] = [3, 4, 5];
    let second: u16[16] = [12; 16];
    put(a, second);
    print(a);
    var b: u8[..18] = [43, 44];
    assert(15 < b.cap - b.len);
    for i in 16 { b.push(27); }
    print(b, b.len, b.cap);
}
