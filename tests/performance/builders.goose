import std;

root struct Buffers {
    input: u8[>..] = [],
    output: u8[>..] = [],
    values: f64[>..] = [],
}

fn build(
    b: Buffers&,
    dst: u8[>..]&,
    s: const u8[:],
    n: i64,
    v: u8
) {
    b.input.append(s);
    for i in n * 2 {
        b.values.push(0.0);
    }
    for i in b.input.len {
        dst.push(b.input[i]);
    }
    for i in n..s.len {
        b.output.push(s[i]);
    }
    dst.push(0x20);
    dst.push(0x21);
    dst.push(v);
    b.output.append("one");
    b.output.append("two");
    b.output.append("three");
    dst.append(s[..n]);
    dst.append(s[n..]);
    for i in n {
        dst.pop();
    }
    if b.output.len < 4 { return; }
    while b.output.len > 0 {
        b.output.pop();
    }
    for i in n {
        if i > 0 {
            insert_at(dst, 0, v);
        }
        print(remove_at(dst, 0));
    }
    print(dst, b.output, b.values);
}

fn main() {
    var b = Buffers {};
    var dst: u8[>..] = [];
    build(
        b,
        dst,
        "abcdefghijabcdefghij",
        8,
        3
    );
}
