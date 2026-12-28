struct Window {
    v: const u8[:]
}

struct Sheet {
    slots: Window[2]
}

fn fill(out: u8[..64]&, color: u8) {
    if out.cap - out.len < 32 { return; }
    for i in 32 { out.push(color); }
}

fn update(k: i64) {
    var a: u8[..64] = [];
    var b: u8[16] = [3; 16];
    var c: u8[16] = [5; 16];
    let h = Sheet { [Window { b[..] }, Window { b[1..] }] };
    print(k);
    h.slots[k].v = c[2..];
    let color = h.slots[k].v[0];
    fill(a, color);
    print(h.slots[0].v, h.slots[1].v, a);
}

fn main() {
    update(0);
    update(1);
}
