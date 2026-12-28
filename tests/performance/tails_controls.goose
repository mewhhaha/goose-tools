import std;

fn effect(n: i64) -> i64 {
    print(n);
    return n;
}

fn run(
    b: u8[>..]&,
    other: u8[>..]&,
    src: const u8[:],
    n: i64,
    k: i64
) {
    b.append(src);
    let a = other.len;
    b.resize(a + n, 0);
    b[a..a + n].copy_from(src[..n]);
    let c = b.len;
    b.resize(c + n, 0);
    b[c..c + k].copy_from(src[..k]);
    let d = b.len;
    b.resize(d + n, 0);
    b[d..d + n].copy_from(b[d..d + n]);
    let e = b.len;
    b.resize(e + n, 0);
    b[e..e + n].copy_from(src[k..k + effect(n)]);
    let f = b.len;
    b.resize(f + n, 0);
    print(f);
    b[f..f + n].copy_from(src[..n]);
    let g = b.len;
    b.resize(g + 0, 0);
    b[g..g + 0].copy_from(src[..0]);
    let h = b.len;
    b.resize(h + n, 0);
    b[h..h + n].copy_from(src[k..k + 1]);
    while b.len > other.len {
        b.pop();
    }
    while b.len > effect(n) {
        b.pop();
    }
    while b.len > n {
        print(b.pop());
    }
    while b.len > k {
        other.pop();
    }
    while b.len >= n {
        b.pop();
    }
    while b.len > n && b[b.len - 1] == 0 {
        b.pop();
    }
    while b.len > n {
        b.pop();
        print(n);
    }
}

fn main() {
    var b: u8[>..] = [];
    var other: u8[>..] = [];
    run(
        b,
        other,
        "abcd",
        1,
        1
    );
}
