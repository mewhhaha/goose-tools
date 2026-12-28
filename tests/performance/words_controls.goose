fn side(x: i64) -> i64 {
    print("side");
    return x;
}

fn cases(a: const u8[:], b: const u8[:]) {
    let absent = a[0] + (a[1] as i64) * 256;
    if a.len > 0 {
        let short = a[0] + (a[1] as i64) * 256;
        print(short);
    }
    if b.len > 1 {
        let other = a[0] + (a[1] as i64) * 256;
        print(other);
    }
    if a.len < 4 { return; }
    let mixed = a[0] + (b[1] as i64) * 256;
    if a.len >= 2 {
        let swapped = a[1] + (a[0] as i64) * 256;
        print(swapped);
    }
    if a.len >= 2 {
        let gap = a[0] + (a[2] as i64) * 256;
        print(gap);
    }
    if a.len >= 2 {
        let overlap = a[0] + (a[1] as i64) * 128;
        print(overlap);
    }
    if a.len >= 2 {
        let duplicate = a[0] + (a[0] as i64) * 256;
        print(duplicate);
    }
    if a.len >= 2 {
        let already = a[0] | ((a[1] as i64) << 8);
        print(already);
    }
    if a.len >= 2 {
        let keep = a[0] + /* keep */ (a[1] as i64) * 256;
        print(keep);
    }
    if a.len >= 2 {
        let call = a[0] + (a[side(1)] as i64) * 256;
        print(call);
    }
    if a.len >= 4 {
        let signed = a[0] + ((a[1] as i32) << 8) + ((a[2] as i32) << 16) + ((a[3] as i32) << 24);
        print(signed);
    }
    if a.len >= 2 {
        let partial = a[0] + (a[1] as i64) * 256 + side(1);
        print(partial);
    }
    if a.len >= 2 {
        let narrow = (a[0] as i64) + (((a[1] as u16) << 8) as i64);
        print(narrow);
    }
    if a.len >= 2 {
        print(1);
        let gap_call = a[0] + (a[1] as i64) * 256;
        print(gap_call);
    }
    print(absent, mixed);
}

fn main() {
    cases("abcd", "xyz");
}
