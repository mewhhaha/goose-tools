import std;

fn work(
    s: const u8[:],
    t: const u8[:],
    n: i64,
    q: u8
) {
    let first = find(s, t);
    let again = find(s, t);
    let last = rfind(s, t);
    let back = rfind(s, t);
    let byte = position(s, q);
    let same = position(s, q);
    let clean = trim_start(trim(s));
    var total = 0;
    for i in n {
        total += find(s, t);
    }
    var buf: u8[>..] = [];
    for x in s {
        buf.push(x);
    }
    for i in n {
        buf.push(q);
    }
    let size = copy(buf).len;
    let joined = concat(s, t).len;
    buf.append(concat(s, t));
    let head = split(s, ',')[0];
    let fields = split(s, ',').len;
    let count = words(s).len;
    for part in split(s, ',') {
        print(part);
    }
    for word in words(s) {
        print(word);
    }
    for i in n {
        insert_at(buf, 0, q);
    }
    while buf.len > 0 {
        remove_at(buf, 0);
    }
    print(
        first,
        again,
        last,
        back,
        byte,
        same,
        clean,
        head,
        total,
        size,
        joined,
        fields,
        count,
        find(s, t) == 0
    );
}

fn later(s: const u8[:], t: const u8[:]) {
    print(find(s, t) == 0);
}

fn main() {
    later("abcdefgh", "ef");
    work(
        "eight more bytes",
        "more",
        32,
        0
    );
    work(
        "xxx",
        "x",
        0,
        0
    );
    work(
        "  one, two, ",
        "o",
        3,
        'o'
    );
    work(
        "aab",
        "abc",
        1,
        'x'
    );
    work(
        "aaaa",
        "aa",
        2,
        'a'
    );
    work(
        " x\0y ",
        "y",
        4,
        0
    );
}
