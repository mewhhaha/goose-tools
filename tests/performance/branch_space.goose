fn fill(out: u8[..]&, take: bool) {
    if take && out.cap - out.len >= 16 {
        for i in 16 { out.push(5); }
    }
}

fn copy(out: u8[..]&, data: u8[16]) {
    if out.len + 17 > out.cap { return; }
    out.push(97);
    for v in data { out.push(v); }
}

fn other(out: u8[..]&, data: u8[16]) {
    if out.cap - 16 < out.len { print(out.len); } else {
        for i in data.len { out.push(data[i]); }
    }
}

fn many(out: u8[..]&) {
    for k in 6 {
        if out.cap - out.len <= 15 { break; }
        for i in 16 { out.push(7); }
    }
    print(out);
}

fn main() {
    let a: u8[16] = [41; 16];
    for n in 14..38 {
        var out: u8[..] = [..n];
        out.push(3);
        fill(out, n % 2 == 0);
        print(out);
        copy(out, a);
        print(out);
        other(out, a);
        print(out);
        out.clear();
        many(out);
    }
}
