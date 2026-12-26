fn large(n: u8) -> bool {
    return n > 254;
}

struct Box {
    value: i64&
}

fn main() {
    var x = 1;
    let r = &x;
    let box = Box { value: r };
    let n: u8 = 1;
    let m = n as i64;
    print(
        box.value,
        m,
        large(n),
        n & 1,
        "as i64 &x"
    );
}
