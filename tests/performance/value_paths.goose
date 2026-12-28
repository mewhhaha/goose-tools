fn add(out: u16[..19]&, input: u16[16]) {
    let observed = &input;
    assert(out.cap - out.len >= 16);
    for i in 0..input.len { out.push(input[i]); }
    print(out, input, observed[3]);
}

fn via(data: u16[16], dst: u16[..19]&) {
    add(dst, data);
    print(data[15], dst.len);
}

fn write(data: u8[8], out: u8[..8]&) {
    out.clear();
    for x in data { out.push(x); }
    print(out, data);
}

fn main() {
    var a: u16[..19] = [3, 4, 5];
    var b: u16[..19] = [7, 8, 9];
    var c: u8[..8] = [1, 2];
    var input: u16[16] = [3; 16];
    input[3] = 229;
    via(input, a);
    via([42; 16], b);
    print(a, b, input);
    write(
        [
            1, 2, 3, 4, 5, 6, 7, 8
        ],
        c
    );
    print(c);
}
