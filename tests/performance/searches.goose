import std;

fn answer(
    s: const u8[:],
    t: const u8[:],
    q: u8
) {
    let index = find(s, t);
    let ok = index >= 0;
    let fingerprint = hash(s);
    let seen = rfind(s, t) >= 0;
    let again = hash(s);
    let prefix = starts_with(s, t);
    print(
        index,
        ok,
        fingerprint,
        seen,
        again,
        prefix
    );

    let hit = rfind(s, t) >= 0;
    let missed = find(s, t) == -1;
    print(hit, missed);

    let last = rfind(t, s);
    let absent = find(t, s) < 0;
    print(last, absent);

    let head = starts_with(s, t);
    let different = find(s, t) != 0;
    print(head, different);
    let same = starts_with(t, s);
    let zero = find(t, s) == 0;
    print(same, zero);

    let member = contains(s, q);
    let lost = position(s, q) < 0;
    print(member, lost);
    let present = position(t, q) != -1;
    let exists = contains(t, q);
    print(present, exists);

    let begins = position(s, q) == 0;
    print(begins);
    let other = position(t, q) != 0;
    print(other);

    let initial = find(s, t);
    let tag = hash(t);
    let repeated = find(s, t);
    print(initial, tag, repeated);
}

fn main() {
    answer("", "", 0);
    answer("", "x", 0);
    answer("ababa", "aba", 'a');
    answer("aaa", "", 'b');
    answer("a\0b", "\0", 0);
    answer("x", "xy", 'x');
    answer("abcdefghijklmno", "o", 'o');
    answer("abcdefghijklmnopqrstuvwxyz0123456789", "89", 'g');
}
