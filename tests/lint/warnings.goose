fn large(n: u8) -> bool {
    return n > 255;
}

struct Box {
    value: i64&
}

fn main() {
    var x = 1;
    let box = Box { value: &x };
    let n: u8 = 1;
    let m: i64 = n as i64;
    print(box.value, m, large(n));
}
