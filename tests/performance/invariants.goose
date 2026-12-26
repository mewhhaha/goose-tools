import std;

fn count_bytes(
    s: const u8[:],
    t: const u8[:],
    n: i64,
    q: u8
) {
    var total = 0;
    for i in n {
        if contains(s, q) {
            total += i;
        }
    }
    var pref = 0;
    for j in 3 {
        if starts_with(s, t) {
            pref += 1;
        }
    }
    var suff = 0;
    for j in n {
        if ends_with(s, t) {
            suff += 1;
        }
    }
    var scan = 0;
    for i in n {
        let hit = find(s, t);
        scan += hit + i;
    }
    var rev = 0;
    for i in n {
        rev += i - rfind(s, t);
    }
    var comp = 0;
    for i in n {
        let a = compare(s, t);
        comp ^= a;
    }
    var hits = 0;
    for i in 1..n {
        if rfind(s, t) >= 0 {
            hits += i;
        }
    }
    var equal = 0;
    for c in s {
        if 0 == compare(s, t) {
            equal += 1;
        }
    }
    var score = 0;
    for i in n {
        if min(s) <= q {
            score -= i;
        }
    }
    var missing = 0;
    for i in n {
        if !contains(s, q) {
            missing += i;
        }
    }
    print(
        hits,
        equal,
        score,
        missing
    );
    print(
        total,
        pref,
        suff,
        scan,
        rev,
        comp
    );
}

fn main() {
    count_bytes(
        "abc",
        "c",
        3,
        98
    );
    count_bytes(
        "a",
        "",
        0,
        1
    );
}
