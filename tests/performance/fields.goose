root struct Bag {
    words: u16[..128] = [],
    plain: u16[>..] = [],
    other: u16[>..] = [],
}

fn do_fixed(out: u16[..128]&, data: u16[32]) {
    out.clear();
    for x in data { out.push(x); }
    out.resize(3, 5);
    for i in 32 { out.push(77); }
    print(out);
}

fn do_grow(out: u16[>..]&, data: u16[32]) {
    out.resize(128, 9);
    out.clear();
    for i in 48 { out.push(11); }
    out.pop_n(33);
    out.push(1);
    for x in data { out.push(x); }
    print(out);
}

fn do_member(b: Bag&, data: u16[32]) {
    b.words.clear();
    for x in data { b.words.push(x); }
    b.words.resize(3, 1);
    for i in 63 { b.words.push(13); }
    b.plain.resize(48, 4);
    b.plain.clear();
    for x in data { b.plain.push(x); }
    b.plain.pop_n(16);
    for i in 16 { b.plain.push(3); }
    print(b.words, b.plain);
}

fn main() {
    var b = Bag {};
    let numbers: u16[32] = [32; 32];
    do_fixed(b.words, numbers);
    do_grow(b.other, numbers);
    do_member(b, numbers);
    var input: u16[32] = [9; 32];
    input[5] = 38;
    b.words.clear();
    for x in input { b.words.push(x); }
    print(b.words, input);
}
