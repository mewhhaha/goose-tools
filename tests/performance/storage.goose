import std;
import dictionary;

fn sample(
    n: i64,
    v: i64,
    s: const u8[:]
) {
    var d = dictionary<i64, i64> {};
    for i in 32 {
        d.insert(i, i);
    }
    if d.contains(n) {
        let found = d.get(n);
        print(found);
    }
    d.insert(n, n);
    if d.contains(n) {
        d.remove(n);
    }
    if !d.contains(n) {
        d.insert(n, v);
    }
    if d.contains(n) {
        d.insert(n, v);
    }
    if d.contains(v) {
        d.remove(v);
        print(v);
    }
    let replacement = v;
    if d.contains(n) {
        d.update(n, replacement) {
            it = replacement;
        };
    } else {
        d.insert(n, replacement);
    }
    if v > 0 && !d.contains(n) {
        d.insert(n, v);
    }
    let has = d.contains(n);
    let entry = d.get(n);
    print(has, entry, d.count);
    var a: u8[>..] = [];
    a.resize(n, 0);
    for i in n {
        a[i] = s[i];
    }
    a.clear();
    a.resize(n, 0);
    for i in n {
        a[i] = 2;
    }
    print(a);
}

fn main() {
    sample(2, 1, "abc");
}
