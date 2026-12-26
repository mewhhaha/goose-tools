import std;

fn observe(v: u8) -> u8 {
    print(v);
    return v;
}

fn examine(
    s: const u8[:],
    n: i64,
    q: u8
) {
    var dst: u8[>..] = [];
    let a = (map(s) {
            observe(it)
        }).len;
    let b = (map(s) {
            it == q
        }).len;
    let c = (map(s) {
            it ^ 1
        })[observe(q)];
    let d = sum(map(s) {
            20 / it
        });
    for x in (map(s) {
            it ^ 1
        }) {
        dst.push(x);
    }
    dst.append(map(s) {
            it ^ q
        });
    let k = position(
        map(s) {
            it ^ 1
        },
        observe(q)
    );
    let m = (filter(s) {
            observe(it) > 0
        }).len == s.len;
    let saved = map(s) {
        it ^ 1
    };
    let length = saved.len;
    let f = words(s);
    let count1 = f.len;
    let g = split(s, q);
    let count2 = g.len;
    print(
        a,
        b,
        c,
        d,
        k,
        m,
        length,
        saved,
        count1,
        f,
        count2,
        g,
        dst,
        n
    );
}

fn main() {
    examine("a b", 1, 1);
}
