fn encode(
    out: u8[>..]&,
    v: u32,
    c: i64
) {
    out.push(v as! u8);
    out.push((v >> 8) as! u8);
    out.push((v >> 16) as! u8);
    out.push((v >> 24) as! u8);
    print(out);
    out.push((v & 255) as! u8);
    out.push(((v >> 8) & 255) as! u8);
    print(out);
    let scalar = c;
    out.push((0xF0 | scalar >> 18) as! u8);
    out.push((0x80 | scalar >> 12 & 63) as! u8);
    out.push((0x80 | scalar >> 6 & 63) as! u8);
    out.push((0x80 | scalar & 63) as! u8);
}

fn main() {
    var out: u8[>..] = [];
    encode(out, 0xFFAABBCC, 0x10437);
    print(out);
}
