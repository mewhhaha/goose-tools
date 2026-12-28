fn run(a: i64[>..]&, b: i64[>..]&) {
    for k in 0 {
        a.pop();
    }
    for k in 1 {
        a.pop();
    }
    for k in a.len {
        print(a.pop());
    }
    for k in b.len {
        a.pop();
        print(k);
    }
    for k in a.len {
        print(a.len);
        a.pop();
    }
    for k in a.len {
        if k > 3 {
            a.pop();
        }
    }
}

fn main() {
    var a: i64[>..] = [
        1,
        2,
        3,
        4
    ];
    var b: i64[>..] = [];
    run(a, b);
}
