struct Item {
    key: i64
}

fn main() {
    var a: i64[>..] = [];
    var b: i64[>..] = [];
    var c: Item[>..] = [];
    c.push(Item { 1 });
    c.resize(0);
    a.resize(0, 0);
    b.resize(a.len);
    if a.len > 0 {
        b.resize(a.len - 1);
    }
    while a.len > 0 {
        print(a.pop());
    }
    while b.len > 0 {
        b.pop();
        print(0);
    }
    while a.len > 0 {
        b.pop();
    }
    while c.len > 0 {
        c.pop();
    }
    print(a.len, b.len, c.len);
}
