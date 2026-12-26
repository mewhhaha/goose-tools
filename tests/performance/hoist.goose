import std;

fn answer(
    s: const u8[:],
    t: const u8[:],
    q: u8
) {
    var count = 0;
    for i in 16 {
        if contains(s, q) {
            count += i;
        }
    }
    var missing = 0;
    for i in 8 {
        if !starts_with(s, t) {
            missing -= 1;
        }
    }
    var hits = 0;
    for i in 13 {
        if rfind(s, t) >= 0 {
            hits ^= i;
        }
    }
    var total = 0;
    for i in 11 {
        total += find(s, t) + i;
    }
    var rev = 0;
    for i in 9 {
        rev -= i - position(s, q);
    }
    var order = 0;
    for i in 10 {
        let earlier = compare(s, t);
        order ^= earlier;
    }
    var word: u64 = 0;
    for i in 23 {
        word ^= hash(s);
    }
    var sum1: u8 = 0;
    for i in 12 {
        sum1 += sum(s);
    }
    print(
        count,
        missing,
        hits,
        total,
        rev,
        order,
        word,
        sum1
    );
}

fn main() {
    answer("", "", 0);
    answer("", "long", 1);
    answer("ababa", "aba", 'a');
    answer("a\0b", "\0", 0);
    answer("abcdefghijklmnopqrstuvwx", "xyz", 25);
    answer("abc1234567890zzzyyyyxxxwvwgace/defqrstuvwxyz", "xyz", 't');
}
