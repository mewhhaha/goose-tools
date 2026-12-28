fn effect(n: i64) -> i64 {
    print(n);
    return n;
}

fn encode(
    out: u8[>..]&,
    other: u8[>..]&,
    v: i64,
    k: i64,
    src: const u8[:]
) {
    out.push(v as! u8);
    out.push(effect(v) as! u8);
    out.push((v >> k) as! u8);
    out.push(v as u8);
    out.push((v >> 8) as u8);
    out.push(src[0]);
    out.push((v / k) as! u8);
    out.push((v + 1) as! u8);
    out.push((v >> 8) as! u8);
    other.push((v >> 16) as! u8);
    out.push((v >> 24) as! u8);
    var mutable = v;
    out.push(mutable as! u8);
    out.push((mutable >> 8) as! u8);
    out.push(out.len as! u8);
    out.push((out.len >> 8) as! u8);
    var words: u16[>..] = [];
    words.push(v as! u16);
    words.push((v >> 8) as! u16);
    print(words);
}

fn main() {
    var out: u8[>..] = [];
    var other: u8[>..] = [];
    encode(
        out,
        other,
        64,
        4,
        "x"
    );
    print(out, other);
}
