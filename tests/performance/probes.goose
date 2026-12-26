import std;
import dictionary;

fn lookup(
    d: const dictionary<i64, i64>&,
    key: i64,
    other: i64
) -> i64 {
    let v = d.get(key);
    if v { return v; }
    return other;
}

fn visit(
    n: i64,
    start: i64,
    probe: i64
) {
    var d = dictionary<i64, i64> {};
    for i in n {
        d.insert(i, 2 * i);
    }
    var key = start;
    while d.contains(key) {
        d.remove(key);
        key += 1;
    }
    print(d.count, key);
    var seen = dictionary<i64, bool> {};
    for i in 12 {
        let q = i % 4;
        if seen.contains(q) { continue; }
        seen.insert(q, true);
        print(q);
    }
    if d.contains(probe) {
        let v = lookup(d, probe, -1);
        print(v);
    }
    var bytes = n;
    let previous = d.get(probe);
    if previous {
        bytes += previous;
    }
    d.insert(probe, bytes);
    print(d.count, bytes);
}

fn main() {
    visit(12, 4, 2);
    visit(6, 0, 3);
    visit(3, 5, 1);
    visit(0, 0, 0);
}
