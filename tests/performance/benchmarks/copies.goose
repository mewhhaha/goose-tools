import std;
import os;

// A one-byte input selects a busy path (any nonzero byte) or a cold one (zero).
// Read both copies in a changing order so neither can be discarded.
fn copy(data: u8[256], k: i64) -> i64 {
    var a: u8[..256] = [];
    for i in data.len {
        a.push(data[i]);
    }
    var b: u8[..256] = [];
    for x in data {
        b.push(x);
    }
    let left: i64 = a[k % 256];
    let right: i64 = b[(k * 19) % 256];
    return left + right + a.len + b.len;
}

fn main() {
    var input: u8[>..] = [];
    assert(read_stdin(input, 1) && input.len == 1);
    var data: u8[256] = [42; 256];
    let n = if input[0] == 0 { 1 } else { 32768 };
    var total = 0;
    for it in n {
        data[it % 256] = (it + input[0]) as! u8;
        total += copy(data, it);
    }
    print(total);
}
