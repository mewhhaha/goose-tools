import std;

fn examine(
    s: const u8[:],
    t: const u8[:],
    n: i64
) {
    var values: u8[>..] = [];
    values.append(s);
    var dst: u8[>..] = [];
    dst.append(copy(values));
    let item = copy(values)[0];
    let search = position(copy(values), 'd');
    for x in copy(values) {
        print(x);
    }
    let head = words(s)[0];
    let amount = (filter(s) {
            it > 0
        }).len;
    let any_match = (count(s) {
            it > 0
        }) > 0;
    for x in (filter(s) {
            it > 0
        }) {
        print(x);
    }
    let first = (filter(s) {
            it > 0
        })[0];
    let parts = concat(concat(s, t), s);
    let joined = concat(s, t)[n];
    for x in concat(s, t) {
        print(x);
    }
    let sum1 = sum(concat(s, t));
    let sum2 = sum(copy(values));
    dst.append(str(n));
    print(str(n));
    format(dst, str(n));
    let piece = copy(values)[0..n].len;
    let all_match = (count(s) {
            it > 0
        }) == s.len;
    let hits = sum(filter(s) {
            it > 0
        });
    let pos = position(concat(s, t), 'b');
    print(copy(values));
    print(concat(s, t));
    dst.append(filter(s) {
            it > 0
        });
    print(all_match, hits, pos);
    print(
        item,
        search,
        head,
        amount,
        any_match,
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
