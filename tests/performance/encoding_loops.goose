root struct Data {
    units: u16[>..] = [],
    tmp: i64[>..] = [],
}

fn encode(
    out: u8[>..]&,
    body: const u8[:],
    c: i64,
    d: Data&,
    start: i64
) {
    for i in 4 {
        out.push(((body.len >> (24 - i * 8)) & 255) as! u8);
    }
    for i in 4 {
        out.push(((c >> (24 - 8 * i)) & 255) as! u8);
    }
    for i in 8 {
        out.push((c >> ((7 - i) * 8)) as! u8);
    }
    for i in start..d.tmp.len {
        d.units.push(d.tmp[i] as! u16);
    }
    for i in body.len {
        d.units.push(body[i]);
    }
    for i in start..body.len {
        d.units.push(body[i]);
    }
    for i in body.len {
        let b = body[i];
        d.units.push(b);
    }
}

fn main() {
    var d = Data {};
    d.tmp.resize(16, 13);
    d.tmp.append([
        -1,
        0,
        70000
    ]);
    var out: u8[>..] = [];
    encode(
        out,
        "a sample message",
        1234567,
        d,
        0
    );
    print(out, d.units);
}
