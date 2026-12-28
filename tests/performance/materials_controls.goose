import std;

fn effect(x: u8) -> bool {
    print(x);
    return x != 0;
}

fn next(n: i64) -> i64 {
    print(n);
    return n;
}

fn examine(
    s: const u8[:],
    t: const u8[:],
    n: i64
) {
    var values: u8[>..] = [];
    values.append(s);
    var dst: u8[>..] = [];
    dst.append(values);
    let snap = copy(values);
    let item = copy(values)[next(0)];
    let search = position(snap, 'd');
    for x in copy(values) {
        values.push(x);
    }
    let head = words(s)[1];
    let amount = (filter(s) {
            effect(it)
        }).len;
    let matches = (count(s) {
            it > 0
        }) > 1;
    let noisy = (count(s) {
            effect(it)
        }) > 0;
    let risky = (count(s) {
            5 / it > 1
        }) != 0;
    let captured = (count(s) {
            it > n
        }) > 0;
    for x in (filter(s) {
            it > 0
        }) {
        dst.push(x);
    }
    let first = (filter(s) {
            effect(it)
        })[0];
    let parts = concat(s, t);
    let joined = concat(s, t)[next(n)];
    for x in concat(s, t) {
        print(effect(x));
    }
    let sum1 = sum(parts);
    let sum2 = sum(snap);
    let text = str(n);
    dst.append(text);
    print(text);
    format(dst, text);
    let piece = copy(values)[0..next(n)].len;
    let all_match = (count(s) {
            it > 0
        }) == t.len;
    let hits = sum(filter(s) {
            effect(it)
        });
    let pos = position(parts, 'b');
    print(snap, parts);
    dst.append(filter(s) {
            effect(it)
        });
    print(all_match, hits, pos);
    print(
        item,
        search,
        head,
        amount,
        matches,
        noisy,
        risky,
        captured,
        first,
        parts,
        joined,
        sum1,
        sum2,
        dst,
        piece
    );
}

fn main() {
    examine("ab cd", "ef", 2);
}
