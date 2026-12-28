fn copy_all(data: u16[17], bytes: u8[8]) {
    var a: u16[..18] = [];
    a.push(65535);
    for i in data.len {
        a.push(data[i]);
    }
    print(a, a.cap, data);

    var b: u16[>..] = [..17];
    for i in 0..data.len { b.push(data[i]); }
    print(b, b.len);

    var c: u8[..8] = [];
    for i in 8 { c.push(bytes[i]); }
    print(c, c.cap, bytes);

    var local: i64[17] = [-10; 17];
    local[1] = -33;
    local[16] = 90;
    var d: i64[..20] = [];
    d.resize(10, 123);
    d.pop_n(7);
    for i in 0..17 { d.push(local[i]); }
    print(d, d.cap, local, src_line());
}

fn main() {
    var data: u16[17] = [65000; 17];
    var bytes: u8[8] = [251; 8];
    for i in data.len {
        data[i] = (i * 43) as! u16;
        bytes[i % 8] = (i + 11) as! u8;
        copy_all(data, bytes);
    }
}
