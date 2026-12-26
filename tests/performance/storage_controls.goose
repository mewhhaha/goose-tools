import std;
import dictionary;

fn effect() -> i64 {
    print(1);
    return 1;
}

fn sample(
    n: i64,
    v: i64,
    s: const u8[:]
) {
    var d = dictionary<i64, i64> {};
    for i in 5 {
        d.insert(i, i);
    }
    var e = dictionary<i64, i64> {};
    for i in 32 {
        e.insert(0, i);
    }
    var f = dictionary<i64, i64> {};
    f.reserve(32);
    for i in 32 {
        f.insert(i, i);
    }
    if d.contains(n) {
        let found = e.get(n);
        print(found);
    }
    if d.contains(n) {
        d.remove(v);
    }
    if !d.contains(n) {
        d.insert(n, effect());
    }
    if d.contains(n) {
        d.insert(v, n);
    }
    if d.contains(n) {
        print(n);
        d.remove(n);
    }
    if d.contains(n) {
        d.update(n, v) {
            it += v;
        };
    } else {
        d.insert(n, v);
    }
    if d.contains(n) {
        d.update(n, v) {
            it = v;
            print(n);
        };
    } else {
        d.insert(n, v);
    }
    if d.contains(n) {
        d.update(n, v) {
            it = v;
        };
    } else {
        e.insert(n, v);
    }
    if d.contains(n) {
        d.update(n, v) {
            it = v;
        };
    } else {
        d.insert(n, n);
    }
    if d.contains(n) {
        d.update(v, v) {
            it = v;
        };
    } else {
        d.insert(n, v);
    }
    if d.contains(n) {
        d.update(n, v) {
            it = n;
        };
    } else {
        d.insert(n, v);
    }
    if v > 0 && d.contains(n) {
        d.update(n, v) {
            it = v;
        };
    } else {
        d.insert(n, v);
    }
    if !d.contains(n) && v > 0 {
        d.insert(n, v);
    }
    if v > 0 || !d.contains(n) {
        d.insert(n, v);
    }
    if false && !d.contains(n) {
        d.insert(n, v);
    }
    let has = d.contains(n);
    let entry = d.get(effect());
    print(has, entry, d.count);
    var a: u8[>..] = [];
    a.resize(n, 0);
    for i in n {
        a[i] = a[i] + s[i];
    }
    a.clear();
    a.resize(n, 0);
    for i in n - 1 {
        a[i] = 2;
    }
    a.resize(n, 0);
    for i in n {
        a[i] = 3;
    }
    a.clear();
    a.resize(n, 0);
    for i in n {
        a[n - 1 - i] = 3;
    }
    a.clear();
    a.resize(n, 0);
    for i in n {
        a[i] = s[i];
        print(i);
    }
    print(a);
}

fn main() {
    sample(2, 1, "abc");
}
