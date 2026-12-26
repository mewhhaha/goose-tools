import std;

fn effect(i: i64) -> i64 {
    print(i);
    return i;
}

fn inspect_buffers(
    out: u8[>..]&,
    y: u8[>..]&,
    src: const u8[:],
    v: i64,
    n: i64,
    off: i64
) {
    for i in 1 {
        out.push((v >> (8 * i)) as! u8);
    }
    for i in 9 {
        out.push((v >> (8 * i)) as! u8);
    }
    for i in 4 {
        out.push((v >> (7 * i)) as! u8);
    }
    for i in 4 {
        out.push((effect(v) >> (8 * i)) as! u8);
    }
    for c in [
        1,
        2,
        3,
        4,
        5,
        6,
        7,
        8,
        9
    ] {
        out.push(c as u8);
    }
    for c in [300, 200] {
        out.push(c as! u8);
    }
    for c in [3, 5] {
        out.push((v >> c) as! u8);
    }
    for c in [
        24,
        16,
        8,
        0
    ] {
        out.push((v >> c) as u8);
    }
    for i in n {
        let x = src[off + 2 * i];
        out.push(x);
    }
    for i in n {
        out.push(src[off - i]);
    }
    for i in n {
        out.push(src[i + i]);
    }
    for i in n {
        out.push(src[effect(off) + i]);
    }
    for i in n {
        out.push(out[off + i]);
    }
    for i in n {
        var x = src[i];
        out.push(x);
    }
    for i in n {
        let x = src[i];
        out.push(x + 1);
    }
    for i in n {
        out.push(0);
        y.push(1);
    }
    for i in n {
        out.push(0);
        out.push(1 + i as! u8);
    }
    var wide: u16[>..] = [];
    for c in src {
        wide.push(c + 1);
    }
    for c in wide {
        out.push(c as u8);
    }
    out.resize(y.len - 1);
    out.resize(out.len - off);
    out.resize(out.len - 1, 0);
    out.resize(out.len + 2, 0);
    out.resize(0, 0);
    out.resize(out.len);
    print(out);
}

fn main() {
    var out: u8[>..] = [];
    var y: u8[>..] = [];
    inspect_buffers(
        out,
        y,
        "abcdef",
        0,
        3,
        1
    );
}
