import std;

fn answer(
    s: const u8[:],
    t: const u8[:],
    q: u8
) {
    let first = find(s, t);
    let prefix = starts_with(s, t);
    let last = rfind(s, t);
    let suffix = ends_with(s, t);
    let byte = position(s, q);
    let found = contains(s, q);
    let order = compare(s, t);
    let opposite = compare(t, s);
    print(
        first,
        prefix,
        last,
        suffix,
        byte,
        found,
        order,
        opposite
    );
}

fn main() {
    answer("ababa", "aba", 'q');
    answer("abcde", "bcde", 'e');
    answer("abcde", "abcd", 'e');
    answer("cbaad", "baad", 'z');
    answer("abcx\0", "bcx\0", 0);
    answer("a\0bzz", "a\0bz", 'x');
    answer("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzx", "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzy", 'y');
}
