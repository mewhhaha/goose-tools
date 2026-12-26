root struct Store {
    units: u16[>..] = [],
}

fn shift(s: const u8[:]) {
    var a: u8[>..] = [];
    a.append(s);
    for i in 1..a.len {
        a[i - 1] = a[i];
    }
    print(a);
    for i in a.len - 3 {
        a[i] = a[i + 3];
    }
    print(a);
    for i in 4..a.len {
        a[i - 2] = a[i];
    }
    print(a);
    slice_shift(a[..]);
    print(a);
}

fn slice_shift(s: u8[:]) {
    for i in 2..s.len {
        s[i - 2] = s[i];
    }
}

fn members(b: Store&) {
    for i in 32 {
        b.units.push((i * 3) as! u16);
    }
    for i in 1..b.units.len {
        b.units[i - 1] = b.units[i];
    }
    print(b.units);
}

fn suffix(s: u8[:], at: i64) {
    for i in at + 1..s.len {
        s[i - 1] = s[i];
    }
}

fn pair(s: u8[:], at: i64) {
    for i in at + 2..s.len {
        s[i - 2] = s[i];
    }
}

fn main() {
    var buf: u8[..32] = [];
    buf.append("0123456789");
    for i in 2..buf.len {
        buf[i - 2] = buf[i];
    }
    print(buf);
    suffix(buf[..], 3);
    print(buf);
    pair(buf[..], 1);
    print(buf);
    shift("");
    shift("a");
    shift("ab");
    shift("abc");
    shift("abcd");
    shift("abcde");
    shift("abcdefghijklmnopqrstuvwxyz0123456789");
    var store = Store {};
    members(store);
}
