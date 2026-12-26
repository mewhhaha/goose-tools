import std;

fn headed(s: const u8[:], t: const u8[:]) -> bool {
    return find(s, t) == 0;
}

fn not_byte(s: const u8[:], q: u8) -> bool {
    return position(s, q) != 0;
}

fn answer(
    s: const u8[:],
    t: const u8[:],
    q: u8
) {
    let first = find(s, t) != 0;
    print(first, headed(s, t), not_byte(s, q));
    if position(s, q) == 0 {
        print("byte");
    }
    if find(s, t) != 0 {
        print("not prefix");
    }
    while find(s, t) == 0 {
        print("prefix");
        break;
    }
    while position(s, q) != 0 {
        print("not byte");
        break;
    }
}

fn main() {
    answer("", "", 0);
    answer("", "x", 1);
    answer("ababa", "aba", 'a');
    answer("ba", "a", 'a');
    answer("abc", "abcd", 'b');
    answer("a\0b", "\0", 0);
    answer("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab", "aaaaaaaaaab", 'b');
    answer("abcdefghijklmnopqrstuvwxyz", "", 0);
}
