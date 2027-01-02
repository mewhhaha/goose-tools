struct BigFrame {
    tag: i64,
    data: u8[64],
}

coro fn gen_array(n: i64) yield i64 {
    var scratch: u8[128] = [0; 128];
    scratch[0] = n as! u8;
    yield 1;
    yield scratch[0];
}

coro fn gen_struct(n: i64) yield i64 {
    let st = BigFrame { tag: n, data: [2; 64] };
    yield 1;
    yield st.tag + st.data[0];
}

fn scalar_and_defer(
    xs: const i64[:],
    denom: i64,
    limit: i64,
    n: i64
) -> i64 {
    var total = 0;
    for x in xs {
        total += x / denom;
    }
    for x in xs {
        total += x % denom;
    }
    for i in n {
        total += (limit / 3) + i;
    }
    for x in xs {
        total += x / 8;
    }
    var buf: u8[>..] = [];
    for i in n {
        defer {
            buf.clear();
        }
        buf.push(i as! u8);
        if i == 1 { continue; }
        if i > 2 { break; }
        total += buf[0] + i;
    }
    return total;
}

fn main() {
    let xs: i64[4] = [16, 24, 32, 48];
    var g1 = gen_array { n: 5, .. };
    let a1, _ = g1.resume();
    let a2, _ = g1.resume();
    var g2 = gen_struct { n: 7, .. };
    let b1, _ = g2.resume();
    let b2, _ = g2.resume();
    print(scalar_and_defer(xs, 3, 21, 5), a1 + a2 + b1 + b2);
}
