fn fill(input: u8[32]) {
    var a: u8[..] = [..40];
    for x in input { a.push(x); }
    print(a, a.cap, a.len);

    var b: u16[>..] = [..32];
    for i in 32 { b.push(314); }
    print(b, b.len);

    var c: u8[..36] = [];
    c.resize(4, 88);
    for x in input { c.push(x); }
    print(c, c.cap, c.len);

    var d: i64[..] = [..51];
    d.resize(2, 77);
    for i in 48 { d.push(5); }
    print(d, d.cap, d.len);

    var e: u8[>..] = [..40];
    e.resize(8, 151);
    for x in input { e.push(x); }
    print(e, e.len);

    var f: u8[>..] = [];
    f.resize(32, 71);
    f.clear();
    for x in input { f.push(x); }
    print(f, f.len);

    var g: i64[>..] = [];
    g.resize(40, 77);
    g.pop_n(33);
    g.push(99);
    for k in 32 { g.push(11); }
    print(g, g.len);

    var h: u8[>..] = [];
    h.resize(64, 71);
    h.pop_n(36);
    h.push(151);
    for x in input { h.push(x); }
    print(h, h.len);
}

fn main() {
    var data: u8[32] = [0; 32];
    for i in 32 {
        data[i] = (251 - i) as! u8;
    }
    fill(data);
}
