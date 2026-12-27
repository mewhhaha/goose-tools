import std;

// The intervening stores and all checks stay where they were.
fn changes(buf: u8[:], other: u8[:], byte: u8) {
    var separate: u8[8] = [3; 8];
    let x: const u8[:] = buf[2..27];
    let y: const u8[:] = buf[3..29];
    let tail = buf[1..];
    let a = hash(x);
    buf[1] = byte;
    tail[26] = byte;
    let b = hash(x);
    print(a, b, buf);
    let u = compare(x, y);
    buf[29] = byte;
    let v = compare(y, x);
    print(u, v, buf);
    let i = position(x, byte);
    separate[3] = byte;
    let j = position(x, byte);
    print(i, j, separate);
    let c = hash(x);
    buf[5] = byte;
    let d = hash(x);
    print(c, d, buf);
    let e = compare(x, y);
    buf[27] = 33;
    let f = compare(y, x);
    print(e, f, buf);
    let h = hash(x);
    other[2] = 17;
    let k = hash(x);
    print(h, k, buf, other);
}

fn put(b: u8[:], c: u8) {
    b[0] = c;
}

fn long_miss(z: u8[:], q: u8) {
    let x: const u8[:] = z[2..27];
    let a = position(x, q);
    z[1] = q;
    let b = position(x, q);
    print(a, b);
    let u = contains(x, q);
    put(z, q);
    let v = contains(x, q);
    print(u, v, z);
}

fn main() {
    var sample: u8[32] = [14; 32];
    long_miss(sample, 47);
    var data: u8[>..] = [];
    data.resize(32, 11);
    var spare: u8[>..] = [];
    spare.resize(32, 0);
    changes(data, data, 0);
    changes(data, spare, 255);
    changes(data[1..], data[2..], 4);
}
