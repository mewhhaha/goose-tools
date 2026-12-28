fn build(input: u8[16], target: u8[>..]&) {
    var a: u8[..19] = [];
    a.append("é\n");
    for i in 16 { a.push(42); }
    print(a, a.cap);

    var b: u8[..] = [..18];
    b.push(65);
    b.push(66);
    for x in input { b.push(x); }
    print(b, b.cap);

    var c: u8[>..] = [];
    c.resize(32, 99);
    c.clear();
    c.append(input);
    for i in 16 { c.push(7); }
    print(c);

    target.resize(32, 37);
    target.pop_n(8);
    target.push(9);
    target.pop_n(9);
    for x in input { target.push(x); }
    print(target);

    var d: u8[>..] = [];
    d.resize(64, 77);
    d.resize(14, 33);
    d.push(4);
    d.push(9);
    for i in 48 { d.push(15); }
    print(d);

    var prefix: u8[..18] = [1, 2];
    prefix.clear();
    prefix.push(5);
    for x in input { prefix.push(x); }
    print(prefix);

    var e: u8[>..] = [];
    e.resize(17, 43);
    e.pop_n(16);
    e.push(1);
    for i in 16 { e.push(44); }
    print(e);
}

fn words(input: u16[16]) {
    var a: u16[..18] = [];
    a.push(65535);
    a.push(0);
    for x in input { a.push(x); }
    print(a, input);
}

fn main() {
    words([64123; 16]);
    var b: u8[>..] = [];
    var input: u8[16] = [251; 16];
    for i in 16 {
        input[i] = i as! u8;
        build(input, b);
    }
}
