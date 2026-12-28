fn noisy(i: i64) -> i64 {
    print(i);
    return i;
}

fn skip(
    out: u8[>..]&,
    body: const u8[:],
    c: i64,
    wide: u16[>..]&,
    start: i64
) {
    for i in 4 {
        out.push(((out.len >> (24 - i * 8)) & 255) as! u8);
    }
    for i in 4 {
        out.push(((c >> (16 - 8 * i)) & 255) as! u8);
    }
    for i in 4 {
        out.push((c >> ((4 - i) * 8)) as! u8);
    }
    for i in 4 {
        out.push((c >> (24 - 8 * noisy(i))) as! u8);
    }
    for i in 4 {
        out.push((c >> (24 - 8 * i)) as u8);
    }
    for i in 1 {
        wide.push(body[i]);
    }
    for i in body.len {
        wide.push(body[noisy(i)]);
    }
    for i in body.len {
        wide.push(body[start]);
    }
    for i in body.len {
        wide.push(body[i]);
        print(i);
    }
    for i in wide.len {
        out.push(wide[i] as u8);
    }
    for i in body.len {
        wide.push((body[i] as u16) + 1);
    }
    for i in body.len {
        out.push(wide[i] as! u8);
    }
}

// Limited arrays already use bulk copies for these fixed zero blocks.
// A resize with fill can lower to one scalar store per element.
let ZERO: u32[4096] = [0; 4096];

fn main() {
    var table: u32[..32768] = [];
    for i in 8 {
        table.append(ZERO);
    }
    print(table.len);
    var a: u8[>..] = [];
    var b: u16[>..] = [];
    skip(
        a,
        "abc",
        1,
        b,
        0
    );
}
