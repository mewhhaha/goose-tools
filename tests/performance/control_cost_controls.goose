var g_denom: i64 = 3;

fn bump_denom() {
    g_denom += 1;
}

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

// Constructed only inside a constant-false branch: unreachable.
coro fn dead_gen(n: i64) yield i64 {
    var scratch: u8[128] = [0; 128];
    scratch[0] = n as! u8;
    yield 1;
    yield scratch[0];
}

fn clean_scalar_and_defer(
    xs: const i64[:],
    us: const u64[:],
    denom: i64,
    maybe_zero: i64,
    n: i64
) -> i64 {
    var total = 0;
    defer {
        total += 1;
    }
    let once = n / denom;
    total += once;
    // Single-exit defer inside a loop lowers identically without duplication.
    for i in n {
        defer {
            total += 1;
        }
        total += i;
    }
    // Unreachable exit after defer must not trigger loop-defer-unwind.
    for i in n {
        defer {
            total += 1;
        }
        if false { continue; }
        total += i;
    }
    // Guarded divisions must not be hoisted past zero-divisor checks.
    for x in xs {
        if maybe_zero != 0 {
            total += 12 / maybe_zero;
        }
    }
    for x in xs {
        if maybe_zero == 0 { continue; }
        total += x / maybe_zero;
    }
    // Aliased mutable divisor is not loop-invariant.
    var aliased = denom;
    let alias_ref .= aliased;
    for x in xs {
        alias_ref += 1;
        total += x / aliased;
    }
    // Global divisor mutated by helper call is not loop-invariant.
    for x in xs {
        bump_denom();
        total += x / g_denom;
    }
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
        var gd = dead_gen { n: 9, .. };
        let d1, _ = gd.resume();
        total += d1;
        for x in xs {
            total += x / denom;
            total += x / 8;
        }
    }
    for i in 1 {
        defer {
            total += 1;
        }
        if i == 0 { continue; }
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
    print(clean_scalar_and_defer(xs, us, 3, 0, 4), a1 + a2 + b1 + b2 + c1 + c2);
}
