import std;

fn side(s: const u8[:]) -> const u8[:] {
    print("x");
    return s;
}

fn check(
    s: const u8[:],
    t: const u8[:],
    n: i64,
    q: u8
) {
    var total = 0;
    for i in n {
        if contains(s, q) {
            total += i;
        } else {
            total += 1;
        }
    }
    var pref = 0;
    for j in 1 {
        if starts_with(s, t) {
            pref += 1;
        }
    }
    var suff = 0;
    for j in n {
        if ends_with(side(s), t) {
            suff += 1;
        }
    }
    var scan = 0;
    for i in n {
        let hit = find(s, t);
        scan += hit + i;
        print(i);
    }
    var rev = 0;
    for i in n {
        rev += i - rfind(s[i..], t);
    }
    var comp = 0;
    for i in n {
        let a = compare(s, t);
        comp ^= i;
    }
    var flag = 0;
    for i in n {
        if contains(s, q) {
            print(i);
            flag += 1;
        }
    }
    print(
        total,
        pref,
        suff,
        scan,
        rev,
        comp,
        flag
    );
}

fn main() {
    check(
        "abc",
        "c",
        3,
        98
    );
}
