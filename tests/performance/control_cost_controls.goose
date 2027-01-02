coro fn gen_before_yield(n: i64) yield i64 {
    var scratch: u8[128] = [0; 128];
    scratch[0] = n as! u8;
    let first: i64 = scratch[0];
    yield first;
    yield first + 1;
}

coro fn gen_after_yield(n: i64) yield i64 {
    yield n;
    var scratch: u8[128] = [0; 128];
    scratch[0] = n as! u8;
    yield scratch[0];
}

coro fn gen_small(n: i64) yield i64 {
    let kept = n + 1;
    yield 1;
    yield kept;
}

fn clean_scalar_and_defer(
    xs: const i64[:],
    us: const u64[:],
    denom: i64,
    n: i64
) -> i64 {
    var total = 0;
    defer {
        total += 1;
    }
    let once = n / denom;
    total += once;
    for i in n {
        total += i / 8;
        total += xs[0] / (i + 1);
    }
    for x in xs {
        total += x % 8;
        total += x % 257;
        total += x / 1;
        total += 10 / 3;
    }
    var utotal: u64 = 0;
    for u in us {
        utotal += u / 8;
    }
    if false {
        for x in xs {
            total += x / denom;
            total += x / 8;
        }
    }
    for i in 1 {
        defer {
            total += 1;
        }
        total += xs[0] / denom;
    }
    return total + (utotal as! i64);
}

fn main() {
    let xs: i64[4] = [16, 24, 32, 48];
    let us: u64[4] = [16, 24, 32, 48];
    var g1 = gen_before_yield { n: 5, .. };
    let a1, _ = g1.resume();
    let a2, _ = g1.resume();
    var g2 = gen_after_yield { n: 6, .. };
    let b1, _ = g2.resume();
    let b2, _ = g2.resume();
    var g3 = gen_small { n: 7, .. };
    let c1, _ = g3.resume();
    let c2, _ = g3.resume();
    print(clean_scalar_and_defer(xs, us, 3, 4), a1 + a2 + b1 + b2 + c1 + c2);
}
