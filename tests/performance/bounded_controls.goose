fn observe(x: u8) -> u8 {
    print(x);
    return x;
}

fn trial(
    input: u8[16],
    s: const u8[:],
    n: i64
) {
    var tiny: u8[..7] = [];
    for i in 7 {
        tiny.push(1);
    }
    var a: u8[..16] = [];
    for i in n {
        a.push(2);
    }
    a.clear();
    for x in s {
        a.push(x);
    }
    a.clear();
    for x in input {
        a.push(observe(x));
    }
    a.clear();
    for x in input {
        a.push(7);
    }
    a.clear();
    for i in 16 {
        a.push(1);
        print(i);
    }
    a.clear();
    for i in 16 {
        a.push(/* keep */ 3);
    }
    a.clear();
    for i in 16 {
        a.push(i as! u8);
    }
    var b: u8[..18] = [1, 2];
    for x in input {
        b.push(x);
    }
    b.clear();
    b.push(observe(5));
    for x in input {
        b.push(x);
    }
    var c: u8[..16] = [];
    b.clear();
    for x in input {
        c.push(x);
    }
    print(
        tiny,
        a,
        b,
        c
    );
}

fn main() {
    trial(
        [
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
        ],
        "input",
        9
    );
}
