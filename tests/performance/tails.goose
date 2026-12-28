import std;

root struct Buffer {
    data: u8[>..] = [],
}

fn run(
    b: Buffer&,
    src: const u8[:],
    n: i64,
    k: i64
) {
    b.data.append(src);
    let at = b.data.len;
    b.data.resize(at + n, 0);
    b.data[at..at + n].copy_from(b.data[k..k + n]);
    let start = b.data.len;
    b.data.resize(start + n, 0);
    b.data[start..start + n].copy_from(src[..n]);
    while b.data.len > n + 1 {
        b.data.pop();
    }
    var cursor = 0;
    cursor += n;
    while b.data.len > cursor {
        b.data.pop();
    }
    b.data.resize(32, 1);
    while b.data.len > 1 {
        b.data.pop();
    }
    print(b.data);
}

fn main() {
    var b = Buffer {};
    run(
        b,
        "abcd",
        2,
        1
    );
}
