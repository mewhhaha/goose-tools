struct State {
    size: i64 = 0
}

fn small(
    h: const u8[:],
    ok: bool,
    d: State&
) {
    if ok && h.len == 2 {
        d.size = h[0] + (h[1] as i64) * 256;
    }
}

fn word(packet: const u8[:]) -> i64 {
    if packet.len < 4 || packet.len % 2 != 0 || packet.len > 4194308 { return -1; }
    let limit = packet[0] + (packet[1] as i64) * 256
        + (packet[2] as i64) * 65536 + (packet[3] as i64) * 16777216;
    return limit;
}

fn joined(b: u8[8]) -> u64 {
    return b[0] ^ ((b[1] as u64) << 8) ^ ((b[2] as u64) << 16) ^
        ((b[3] as u64) << 24) ^ ((b[4] as u64) << 32) ^ ((b[5] as u64) << 40) ^
        ((b[6] as u64) << 48) ^ ((b[7] as u64) << 56);
}

fn pair(b: const u8[:]) -> u16 {
    if b.len < 2 { return 0; }
    return b[0] + ((b[1] as u16) << 8);
}

fn wide(b: const u8[:]) -> u32 {
    if b.len >= 4 {
        return b[0] + (b[1] as u32) * 256 + (b[2] as u32) * 65536 + (b[3] as u32) * 16777216;
    }
    return 0;
}

fn owner(b: const u8[:]) -> i64 {
    var a: u8[>..] = [];
    a.resize(64, 0);
    if b.len > 0 { a[63] = b[0]; }
    if a.len < 2 { return 0; }
    return a[0] + (a[1] as i64) * 256;
}

fn main() {
    var d = State {};
    let b: u8[8] = [
        255,
        254,
        253,
        252,
        4,
        0,
        8,
        255
    ];
    for n in 9 {
        let s = b[..n];
        small(s, true, d);
        print(
            d.size,
            word(s),
            joined(b),
            pair(s),
            wide(s),
            owner(s)
        );
    }
}
