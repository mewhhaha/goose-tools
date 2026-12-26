import std;

fn ping(s: const u8[:]) -> const u8[:] {
    print("effect");
    return s;
}

fn work(
    s: const u8[:],
    t: const u8[:],
    n: i64,
    q: u8
) {
    let first = find(s, t);
    let changed = find(t, s);
    let side = find(ping(t), s);
    let other = rfind(s, t);
    let byte = position(s, q);
    let clean = trim_start(trim_end(s));
    var total = 0;
    for i in n {
        total += find(s, t);
        print(i);
    }
    var buf: u8[>..] = [];
    for x in s {
        buf.push(x + 1);
    }
    for i in n {
        buf.push(i as! u8);
    }
    let saved = copy(buf);
    let joined = concat(s, t);
    buf.append(joined);
    let fields = split(s, ',');
    let all = words(s);
    for part in fields {
        print(part);
    }
    for word in all {
        print(word);
    }
    for i in n {
        insert_at(buf, 1, q);
    }
    while buf.len > 1 {
        remove_at(buf, 1);
    }
    print(
        first,
        changed,
        side,
        other,
        byte,
        clean,
        total,
        saved.len,
        joined.len,
        fields.len,
        fields[1],
        all.len,
        find(s, t) == 1
    );
}

fn unused(s: const u8[:], t: const u8[:]) {
    let a = find(s, t);
    let b = find(s, t);
    print(a, b);
}

fn dead(s: const u8[:], t: const u8[:]) {
    if false {
        let a = find(s, t);
        let b = find(s, t);
        print(a, b);
    }
    for i in 0 {
        print(words(s).len);
    }
}

fn main() {
    work(
        "ab,cd",
        "x",
        2,
        55
    );
    dead("a", "b");
}
