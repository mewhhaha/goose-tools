fn window(s: const u8[:], lo: i64, hi: i64) -> const u8[:] {
    return s[lo..hi];
}

fn project(s: const u8[:], end: i64, start: i64) -> const u8[:] {
    let v = window(s, start, end);
    return v[2..];
}

fn write_view(s: u8[:], start: i64) -> u8[:] {
    let v = s[start..];
    return v[1..];
}

fn word(b: const u8[:]) -> u32 {
    if b.len < 4 { return 0; }
    return b[0] + ((b[1] as u32) << 8) + ((b[2] as u32) << 16) + ((b[3] as u32) << 24);
}

fn refill(dst: u8[..48]&) {
    dst.clear();
    for i in 32 {
        dst.push(77);
    }
}

fn main() {
    var a: u8[>..] = [];
    a.resize(128, 27);
    for i in 64 {
        let v = project(a[i..], 32, 6);
        let w = write_view(a[i..], 2);
        w[4] = i as! u8;
        print(word(v), w[4]);
    }
    var buf: u8[..48] = [];
    buf.resize(24, 21);
    let slice = buf[..];
    let last = window(slice, 4, 17);
    print(last[0], last.len);
    refill(buf);
    print(buf);
}
