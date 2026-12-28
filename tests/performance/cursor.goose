fn run(s: const u8[:], extra: const u8[:]) {
    var a: u8[>..] = [];
    a.append(s);
    let start = a.len;
    a.append(extra);
    var cursor = start;
    var cells = 0;
    while cursor < a.len && cells < 3 {
        let c = a[cursor];
        cursor += 1;
        if c >= 192 {
            while cursor < a.len && a[cursor] >= 128 && a[cursor] < 192 {
                cursor += 1;
            }
        }
        cells += 1;
    }
    while a.len > cursor {
        a.pop();
    }
    print(a, cursor, cells);
    a.append(extra);
    while a.len > start {
        a.pop();
    }
    print(a);
    if a.len < 6 { return; }
    while a.len > 2 {
        a.pop();
    }
    a.push(101);
    print(a);
}

fn guarded(s: const u8[:], n: i64) {
    var a: u8[>..] = [];
    a.append(s);
    if n >= 0 {
        while a.len > n {
            a.pop();
        }
    }
    print(a);
    a.append(s);
    if n < 0 { return; }
    while a.len > n {
        a.pop();
    }
    print(a);
}

fn main() {
    guarded("abcdef", -1);
    guarded("abc", 100);
    guarded("", 0);
    guarded("abcdefghijklmnpqrstuv", 2);
    guarded("goose", 0);
    run("", "");
    run("", "é🪿Zabcde");
    run("goose", "abcdefg");
    run("already", "a");
    run("before", "0123456789abcdefghijklmnopqrstuvwxyz");
}
