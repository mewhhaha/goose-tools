import std;

struct Packet {
    tag: u8,
    bytes: u8[48],
}

struct Pair {
    tag: u8,
    left: Packet,
    right: Packet,
}

struct Frame {
    pair: Pair,
}

fn put(b: u8[:], c: u8) {
    b[0] = c;
}

fn compare_fields(frame: Frame&, next: u8) {
    let v: const u8[:] = frame.pair.left.bytes[2..34];
    let a = hash(v);
    put(frame.pair.right.bytes[2..], next);
    let b = hash(v);
    print(a, b, frame.pair.right.bytes[2]);

    let c = hash(v);
    put(frame.pair.left.bytes[2..], next);
    let d = hash(v);
    print(c, d, frame.pair.left.bytes[2]);
}

fn word(b: const u8[:]) -> u32 {
    if b.len < 4 { return 0; }
    return b[0] + ((b[1] as u32) << 8) + ((b[2] as u32) << 16) + ((b[3] as u32) << 24);
}

fn first(b: const u8[:], q: u8) -> bool {
    return position(b, q) == 0;
}

fn main() {
    var frame = Frame {
        pair: Pair {
            tag: 3,
            left: Packet { tag: 1, bytes: [5; 48] },
            right: Packet { tag: 2, bytes: [9; 48] },
        },
    };
    frame.pair.right.bytes[2] = 4;
    print(word(frame.pair.left.bytes[2..]));
    print(first(frame.pair.left.bytes[2..], 9));
    for i in 12 {
        compare_fields(frame, i as! u8);
    }
}
