struct BigRecord {
    id: i64,
    payload: u8[64],
}

struct SmallRecord {
    id: i64,
    tag: u8,
}

struct Compact {
    b: i64,
    d: i64,
    a: u8,
    c: u8,
}

struct ExplicitPad {
    a: u8,
    pad 7,
    b: i64,
    c: u8,
    pad 7,
    d: i64,
}

struct AutoPad {
    a: u8,
    pad,
    b: i64,
    c: u8,
    pad,
    d: i64,
}

struct ExportedLayout {
    a: u8,
    b: i64,
    c: u8,
    d: i64,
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
    return v.a + v.b + v.c + v.d;
}

fn main() {
    let rec = BigRecord { id: 7, payload: [3; 64] };
    let sm = SmallRecord { id: 1, tag: 2 };
    let c = Compact { b: 2, d: 4, a: 1, c: 3 };
    let ep = ExplicitPad { a: 1, b: 2, c: 3, d: 4 };
    let ap = AutoPad { a: 1, b: 2, c: 3, d: 4 };
    let ex = ExportedLayout { a: 1, b: 2, c: 3, d: 4 };
    let sv = StandaloneVar { id: 5, name: [65, 66] };
    let moved = forward_big(rec);
    print(
        read_big_ref(rec),
        mutate_big(rec),
        moved.id,
        read_small(sm),
        c.b + ep.b + ap.b + abi_read(ex) + sv.id
    );
}
