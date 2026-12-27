import std;

struct Packet {
    header: u8[48],
    data: u8[48],
}

fn consume(p: Packet&, buf: u8[>..]&, value: u8) {
    let v: const u8[:] = p.data[2..34];
    let a = hash(v);
    p.header[5] = value;
    let b = hash(v);
    print(a, b, p.header[5]);

    let c = hash(v);
    p.data[5] = value;
    let d = hash(v);
    print(c, d, p.data[5]);

    let w: const u8[:] = buf[1..26];
    let x = hash(w);
    buf[0] = value;
    buf[26] = value;
    let y = hash(w);
    print(x, y, buf[0], buf[26]);
}

fn local(value: u8) {
    var a: u8[64] = [7; 64];
    let view: const u8[:] = a[3..51];
    let other = view[2..];
    let x = hash(other);
    a[4] = value;
    let y = hash(other);
    print(x, y, a[4]);

    let m = hash(other);
    a[50] = value;
    let n = hash(other);
    print(m, n, a[50]);
}

fn check(s: const u8[:], q: u8) -> bool {
    return position(s, q) == 0;
}

fn main() {
    var p = Packet { header: [3; 48], data: [5; 48] };
    var buf: u8[>..] = [];
    buf.resize(64, 7);
    for i in 12 {
        consume(p, buf, i as! u8);
        local(i as! u8);
    }
    let bytes: u8[8] = [
        1, 2, 3, 4, 9, 10, 11, 12
    ];
    let repeated: u8[16] = [7; 16];
    print(check(bytes, 9), check(repeated[3..], 8));
}
