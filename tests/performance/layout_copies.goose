struct BigRecord {
    id: i64,
    payload: u8[64],
}

struct Padded {
    a: u8,
    b: i64,
    c: u8,
    d: i64,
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
    let p = Padded { a: 1, b: 2, c: 3, d: 4 };
    var items: VarItem[>..] = [];
    items.push(VarItem { id: 1, name: [65, 66] });
    var codes: VarCode[>..] = [];
    codes.push(VarCode { tag: 2, code: 300 });
    var sum = read_big(rec) + p.a + p.b + p.c + p.d;
    for item in items { sum += item.id; }
    for entry in codes { sum += entry.code; }
    print(sum);
}
