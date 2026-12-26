fn side(i: i64) -> i64 {
    print(i);
    return i;
}

fn mix(
    a: u8[:],
    b: u8[:],
    k: i64
) {
    for i in 1..a.len {
        a[i] = a[i - 1];
    }
    for i in 1..a.len {
        b[i - 1] = a[i];
    }
    for i in 1..a.len {
        a[i - 1] = b[i];
    }
    for i in 1..b.len {
        a[i - 1] = a[i];
    }
    for i in 1..a.len {
        a[i - 1] ^= a[i];
    }
    for i in 1..a.len {
        a[i - 1] = a[side(i)];
    }
    for i in 1..a.len {
        a[i - 1] = a[i];
        print(i);
    }
    for i in 1..a.len {
        a[i - 1] = a[i]; /* keep */
    }
    for i in 1..a.len {
        a[i - 1] = a[i] + 1;
    }
    for i in k..a.len {
        a[i - 1] = a[i];
    }
    for i in a.len - 2 {
        a[i] = a[i + 1];
    }
    for i in a.len - 1 {
        a[i + 1] = a[i];
    }
    for i in a.len {
        a[i] = b[i];
    }
    print(a, b);
}

fn main() {
    var a: u8[>..] = [];
    a.append("the quick brown fox");
    var b: u8[>..] = [];
    b.append("the quick brown fox");
    mix(a[..], b[..], 3);
}
