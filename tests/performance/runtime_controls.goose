// Every function contains a near miss. Run lint --performance-only
// --explain-skipped to see the cost or ownership veto for each one.
import std;

fn prefix(s: const u8[:], t: const u8[:]) -> bool {
    return find(s, t) == 0;
}

fn score(s: const u8[:]) -> u64 {
    let a = hash(s);
    let b = hash(s);
    return a % 257 + b % 241;
}

fn changed(s: u8[:], v: u8) {
    let key: const u8[:] = s[..32];
    let a = hash(key);
    s[28] = v;
    let b = hash(key);
    print(a, b);
}

fn first(s: const u8[:], q: u8) -> bool {
    return position(s, q) == 0;
}

fn suffix(s: const u8[:], t: const u8[:]) {
    let a = rfind(s, t);
    let b = ends_with(s, t);
    print(a, b);
}

fn repeated(s: const u8[:], t: const u8[:]) -> i64 {
    let a = find(s, t);
    let b = starts_with(s, t);
    return a + (if b { 3 } else { 0 });
}

fn trimmed(s: const u8[:]) -> i64 {
    let v = trim_end(trim_end(s));
    return v.len;
}

fn word(b: const u8[:]) -> u16 {
    if b.len < 2 { return 0; }
    return b[0] + ((b[1] as u16) << 8);
}

fn main() {
    print(prefix("abcd", "ab"), score("abc"));
    let unused = first("abcd", 'z');
    print(first("abcd", 'z'));

    var data: u8[>..] = [];
    data.resize(16384, 17);
    let tail = data[8191..];
    tail[0] = 3;
    print(word(data[4095..]));
    changed(data, 7);
    data[5] = 92;
    suffix(data[..113], data[2..11]);
    print(trimmed("         "));

    var total = 0;
    for i in 12 {
        total += repeated("xbaaaaaaaa", "b");
        var fresh: u8[>..] = [];
        fresh.resize(0);
        print(fresh.len + i + total);
    }
}
