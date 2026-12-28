import std;

fn render(
    s: const u8[:],
    n: i64,
    q: u8
) {
    var dst: u8[>..] = [];
    let a = (map(s) {
            it ^ 1
        }).len;
    let b = (map(s) {
            it == 1
        }).len;
    let c = (map(s) {
            it ^ 1
        })[n];
    let d = sum(map(s) {
            it ^ 2
        });
    for x in (map(s) {
            it ^ 1
        }) {
        print(x);
    }
    dst.append(map(s) {
            it ^ 1
        });
    let k = position(
        map(s) {
            it & 15
        },
        q
    );
    let m = (filter(s) {
            it > 0
        }).len == s.len;
    let orig = map(s) {
        it
    };
    let length = orig.len;
    print(k, m, length);
    let e = (filter(s) {
            it > 0
        }).len > 0;
    let f = words(s).len == 0;
    let g = split(s, q).len > 1;
    let h = position(s, q) >= 0;
    print(
        a,
        b,
        c,
        d,
        e,
        f,
        g,
        h,
        dst
    );
}

fn main() {
    render("a b", 1, 97);
}
