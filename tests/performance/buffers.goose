import std;

root struct P {
    src: u8[>..] = [],
    dst: u8[>..] = [],
}

fn run(
    out: u8[>..]&,
    src: const u8[:],
    v: i64,
    n: i64,
    off: i64,
    p: P&
) {
    for i in 4 {
        out.push((v >> (8 * i)) as! u8);
    }
    for i in 4 {
        out.push(((v >> (8 * i)) & 255) as u8);
    }
    for c in [
        137,
        80,
        78,
        71,
        13,
        10,
        26,
        10
    ] {
        out.push(c as u8);
    }
    for b in [
        24,
        16,
        8,
        0
    ] {
        out.push(((v >> b) & 255) as u8);
    }
    for i in n {
        let x = src[off + i];
        out.push(x);
    }
    for j in off..src.len {
        let x = src[j];
        out.push(x);
    }
    for j in n {
        out.push(src[off - n + j]);
    }
    var wide: u16[>..] = [];
    for c in src {
        wide.push(c);
    }
    for c in wide {
        out.push(c as! u8);
    }
    out.resize(out.len + 1, 0);
    for i in n {
        p.src.push(0);
        p.dst.push(1);
    }
    out.resize(out.len - 1);
    p.dst.resize(p.dst.len - 2);
    p.src.resize(0);
    print(out, wide);
}

fn main() {
    var p = P {};
    var out: u8[>..] = [];
    out.resize(0);
    run(
        out,
        "abcdefghijklmnopqrstuvwxyz0123456789",
        0,
        16,
        16,
        p
    );
}
