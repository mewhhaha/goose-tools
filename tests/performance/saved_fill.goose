fn fill(out: u8[..]&, color: u8) {
    if out.cap - out.len < 17 { return; }
    out.push(color);
    for i in 9..25 { out.push(color); }
}

fn saved(word: i64) {
    let c = word + 1;
    var out: i64[..32] = [];
    for i in 32 { out.push(c); }
    print(out);
}

fn copied(word: i64) {
    var out: i64[>..] = [];
    out.resize(65, word);
    let c = out[3];
    out.pop_n(64);
    for i in 0..64 { out.push(c); }
    print(out);
}

fn main() {
    var out: u8[..] = [..18];
    out.push(5);
    fill(out, 255);
    print(out);
    fill(out, 1);
    print(out);
    saved(3);
    copied(-7);
    saved(-123);
    copied(0);
}
