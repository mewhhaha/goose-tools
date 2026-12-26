import std;

fn touch(s: const u8[:]) -> i64 {
    print(s);
    return 0;
}

fn trial(
    s: const u8[:],
    t: const u8[:],
    q: u8,
    r: u8
) {
    let index = find(s, t);
    let notHead = rfind(s, t) != 0;
    let afterZero = rfind(s, t) > 0;
    let other = rfind(t, s) < 0;
    print(
        index,
        notHead,
        afterZero,
        other
    );

    let offset = find(s, t);
    let effect = touch(s);
    let maybe = rfind(s, t) >= 0;
    print(offset, effect, maybe);

    let first = starts_with(s, t);
    let end = rfind(s, t) == 0;
    let any = find(s, t) >= 0;
    print(first, end, any);

    let has = contains(s, q);
    let changed = position(s, r) >= 0;
    let different = position(t, q) == -1;
    let next = position(s, q) == 1;
    print(
        has,
        changed,
        different,
        next
    );

    let a = find(s, t);
    let a = 0;
    let b = find(s, t);
    print(a, b);

    let c = hash(s);
    var flag = true;
    flag = false;
    let d = hash(s);
    print(c, d, flag);

    let before = find(s, t);
    if q == r {
        print(before);
    }
    let inside = find(s, t);
    print(before, inside);

    let sliced = position(s[..], q) == 0;
    let order = compare(s, t) >= 0;
    let opposite = compare(t, s) >= 0;
    print(sliced, order, opposite);
}

fn main() {
    trial(
        "abc",
        "bc",
        'a',
        'c'
    );
}
