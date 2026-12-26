import std;

fn effect(s: const u8[:]) -> const u8[:] {
    print(s.len);
    return s;
}

fn run(
    s: const u8[:],
    t: const u8[:],
    q: u8
) {
    var a = 0;
    for i in 16 {
        a += find(effect(s), t);
    }
    var b = 0;
    for i in 16 {
        if contains(s, q) {
            b += i;
        } else {
            b -= i;
        }
    }
    var c = 0;
    for i in 16 {
        if contains(s, q) {
            c += i;
            break;
        }
    }
    var d = 0;
    for i in 16 {
        if contains(s, q) {
            d += i;
            print(d);
        }
    }
    var e = 0;
    for i in 16 {
        if position(s, q) >= i {
            e += 1;
        }
    }
    var f = 0;
    for i in 16 {
        if position(s, q) >= f {
            f += i;
        }
    }
    var g = 0;
    for i in 16 {
        g += find(s, t);
        print(g);
    }
    var h = 0;
    for i in 16 {
        h += find(s[i..], t);
    }
    var j = 0;
    for i in 1 {
        j += find(s, t);
    }
    print(
        a,
        b,
        c,
        d,
        e,
        f,
        g,
        h,
        j
    );
}

fn main() {
    run("abcdefghijklmnopqrstuvwxyz", "abc", 'z');
}
