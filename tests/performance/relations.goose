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
    answer("", "", 0);
    answer("", "x", 0);
    answer("a", "ab", 'a');
    answer("xx", "", 'y');
    answer("ababa", "aba", 'b');
    answer("abc", "b", 'c');
    answer("abc", "abc", 'a');
    answer("cba", "ba", 'z');
    answer("abc", "abcde", 'z');
    answer("abc", "cab", 'c');
    answer("abc\0", "\0", 0);
    answer("a\0bzz", "a\0b", 0);
    answer(
        "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzx",
        "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzy",
        'y'
    );
}
