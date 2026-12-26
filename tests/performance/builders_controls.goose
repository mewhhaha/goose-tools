import std;

root struct Pair {
    left: u8[>..] = [],
    right: u8[>..] = [],
}

fn side() -> u8 {
    print(1);
    return 2;
}

fn test(
    b: Pair&,
    s: const u8[:],
    t: const u8[:],
    n: i64
) {
    b.left.append(s);
    b.right.append(t);
    for i in 1 {
        b.left.push(0);
    }
    for i in 4..5 {
        b.left.push(1);
    }
    for i in n {
        b.left.push(side());
    }
    for i in n {
        b.left.push(i as! u8);
    }
    for i in s.len {
        b.right.push(s[s.len - i - 1]);
    }
    for i in n {
        b.right.push(b.right[i]);
    }
    for i in s.len {
        b.left.push(t[i]);
    }
    for i in s.len {
        b.left.push(s[i]);
        print(i);
    }
    b.left.push(1);
    b.right.push(2);
    b.right.push(side());
    b.right.push(3);
    b.right.append("a");
    b.left.append("b");
    b.left.append(s[..n]);
    b.left.append(t[n..]);
    b.left.append(s[..n]);
    b.left.append(s[n + 1..]);
    for i in n {
        print(b.right.pop());
    }
    while b.left.len > b.right.len {
        b.left.pop();
    }
    while b.right.len > 0 {
        print(b.right.pop());
    }
    if false {
        for i in n {
            b.left.pop();
        }
    }
    for i in 1 {
        insert_at(b.left, 0, 1);
    }
    for i in 0 {
        remove_at(b.left, 0);
    }
}

fn main() {
    var b = Pair {};
    test(
        b,
        "abcd",
        "efgh",
        2
    );
}
