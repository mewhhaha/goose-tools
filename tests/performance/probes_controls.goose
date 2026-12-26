import std;
import dictionary;

fn loud(d: const dictionary<i64, i64>&, k: i64) -> i64 {
    print(k);
    let r = d.get(k);
    if r { return r; }
    return 0;
}

fn other(d: const dictionary<i64, i64>&, k: i64) -> i64 {
    let v = d.get(k + 1);
    if v { return v; }
    return 0;
}

fn next(k: i64) -> i64 {
    print(k);
    return k;
}

fn inspect(n: i64, m: i64) {
    var d = dictionary<i64, i64> {};
    var e = dictionary<i64, i64> {};
    d.insert(1, 2);
    var key = n;
    while d.contains(key) {
        e.remove(key);
        key += 1;
    }
    while d.contains(key) {
        d.remove(m);
        key += 1;
    }
    while d.contains(key) {
        d.remove(key);
        key += 2;
    }
    while d.contains(key) {
        print(key);
        d.remove(key);
        key += 1;
    }
    while d.contains(key) {
        d.remove(key);
        key += 1;
        print(key);
    }
    while d.contains(key) && n > 0 {
        d.remove(key);
        key += 1;
    }
    while d.contains(next(key)) {
        d.remove(next(key));
        key += 1;
    }
    for i in n {
        if d.contains(i) { continue; }
        d.insert(i, next(i));
        if d.contains(i) { continue; }
        e.insert(i, 1);
        if d.contains(i) { continue; }
        d.insert(n, 1);
    }
    if d.contains(n) {
        let a = loud(d, n);
        print(a);
    }
    if d.contains(n) {
        let a = other(d, n);
        print(a);
    }
    if d.contains(n) {
        let a = other(d, m);
        print(a);
    }
    var acc = n;
    let v = d.get(n);
    if v {
        acc -= v;
    }
    d.insert(n, acc);
    let w = d.get(n);
    if w {
        acc += w;
    }
    d.insert(m, acc);
    let y = d.get(m);
    if y {
        acc += y;
        print(y);
    }
    d.insert(m, acc);
    let z = d.get(m);
    if z {
        acc += z;
    }
    e.insert(m, acc);
    print(acc);
}

fn main() {
    inspect(3, 0);
}
