fn run(input: u8[16], n: i64) {
    var a: u8[..16] = [];
    for i in 16 {
        a.push(255);
    }
    print(a.len, a.cap, a);
    a.clear();
    for x in input {
        a.push(x);
    }
    print(a.len, a.cap, a);
    var b: i64[..100] = [];
    for i in 64 {
        b.push(2);
    }
    print(b.len, b.cap, b);
    var c: u8[>..] = [];
    c.resize(n, 7);
    c.pop_n(20);
    for x in input {
        c.push(x);
    }
    print(c.len, c);
    c.pop_n(16);
    for i in 16 {
        c.push(0);
    }
    print(c.len, c);
}

fn main() {
    let input: u8[16] = [
        0,
        1,
        2,
        3,
        4,
        5,
        6,
        7,
        8,
        9,
        10,
        11,
        12,
        13,
        14,
        15
    ];
    run(input, 20);
    run(input, 37);
}
