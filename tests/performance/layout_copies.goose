struct BigRecord {
    id: i64,
    payload: u8[64],
}

struct AutoPadded {
    a: u8,
    pad,
    b: i64,
    c: u8,
    pad,
    d: i64,
}

struct ExplicitPadded {
    a: u8,
    pad 7,
    b: i64,
    c: u8,
    pad 7,
}

struct VarItem {
    id: i64,
    name: u8[],
}

struct VarCode {
    tag: u8,
    code: varint,
}

fn read_big(rec: BigRecord) -> i64 {
    return rec.id + rec.payload[0];
}

fn main() {
    let rec = BigRecord { id: 7, payload: [3; 64] };
    let ap = AutoPadded { a: 1, b: 2, c: 3, d: 4 };
    let ep = ExplicitPadded { a: 1, b: 2, c: 3 };
    var items: VarItem[>..] = [];
    items.push(VarItem { id: 1, name: [65, 66] });
    var codes: VarCode[>..] = [];
    codes.push(VarCode { tag: 2, code: 300 });
    var sum = read_big(rec) + ap.a + ap.b + ap.c + ap.d + ep.a + ep.b + ep.c;
    for item in items { sum += item.id; }
    for entry in codes { sum += entry.code; }
    print(sum);
}
