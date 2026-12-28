fn copy_window(source: const u8[:]) {
    var out: u8[..17] = [];
    out.push(92);
    let view: const u8[:] = source[3..19];
    for i in 0..view.len {
        out.push(view[i]);
    }
    print(out, out.cap, view, src_line());

    let short: const u8[:] = source[..8];
    var other: u8[>..] = [..8];
    for v in short { other.push(v); }
    print(other);
}

fn main() {
    var bytes: u8[24] = [0; 24];
    for i in bytes.len {
        bytes[i] = (127 + i) as! u8;
        copy_window(bytes);
    }
    var words: i64[32] = [-10; 32];
    let view: const i64[:] = words[2..10];
    words[6] = 123456;
    var dst: i64[..8] = [];
    for i in 8 { dst.push(view[i]); }
    print(dst, view[4]);
}
