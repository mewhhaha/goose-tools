root struct Buffer {
    data: u8[>..] = [],
}

fn reset(b: Buffer&) {
    b.data.clear();
    b.data.resize(0);
    b.data.push(42);
    print(b.data);
}

fn main() {
    var a: i64[>..] = [];
    a.resize(8, 55);
    a.clear();
    a.resize(0);
    a.push(2);
    print(a);
    var b = Buffer {};
    b.data.resize(9, 3);
    reset(b);
    reset(b);
}
