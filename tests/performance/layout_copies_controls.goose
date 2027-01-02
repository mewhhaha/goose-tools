struct BigRecord {
    id: i64,
    payload: u8[64],
}

struct SmallRecord {
    id: i64,
    tag: u8,
}

// Goose packs fields without explicit `pad`: reordering does not shrink size.
struct PackedNoPad {
    a: u8,
    b: i64,
    c: u8,
    d: i64,
}

// Already grouped by descending alignment with optimal trailing pad (16 bytes).
struct OptimalTailPad {
    b: i64,
    a: u8,
    c: u8,
    pad 6,
}

// Non-alignment fixed wire-format spacer is not an alignment padding hole.
struct WireSpacer {
    a: u8,
    pad 3,
    b: u8,
}

struct ExportedLayout {
    a: u8,
    pad 7,
    b: i64,
    c: u8,
    pad 7,
}

struct StandaloneVar {
    id: i64,
    name: u8[],
}

fn read_big_ref(rec: const BigRecord&) -> i64 {
    return rec.id + rec.payload[0];
}

fn mutate_big(var rec: BigRecord) -> i64 {
    rec.id += 1;
    return rec.id;
}

fn forward_big(rec: BigRecord) -> BigRecord {
    return rec;
}

fn read_small(rec: SmallRecord) -> i64 {
    return rec.id + rec.tag;
}

export fn abi_read(v: ExportedLayout) -> i64 {
    return v.a + v.b + v.c;
}

fn main() {
    let rec = BigRecord { id: 7, payload: [3; 64] };
    let sm = SmallRecord { id: 1, tag: 2 };
    let pn = PackedNoPad { a: 1, b: 2, c: 3, d: 4 };
    let ot = OptimalTailPad { b: 2, a: 1, c: 3 };
    let ws = WireSpacer { a: 1, b: 2 };
    let ex = ExportedLayout { a: 1, b: 2, c: 3 };
    let sv = StandaloneVar { id: 5, name: [65, 66] };
    let moved = forward_big(rec);
    print(
        read_big_ref(rec),
        mutate_big(rec),
        moved.id,
        read_small(sm),
        pn.b + ot.b + ws.a + abi_read(ex) + sv.id
    );
}
