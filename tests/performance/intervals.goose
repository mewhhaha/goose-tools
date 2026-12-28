import std;

fn observe(bytes: u8[:], c: u8) {
    let v: const u8[:] = bytes[16..48];
    let w = bytes[4..];
    let pos = 48;
    var total: u64 = 0;
    for i in 12 {
        let a = hash(v);
        w[i] = c;
        let b = hash(v);
        total += a % 257 + b % 263;
    }
    for i in 3..16 {
        let a = hash(v);
        bytes[i + 45] = c;
        let b = hash(v);
        total += a % 269 + b % 271;
    }
    for i in 13 {
        let a = hash(v);
        w[i] = c;
        let b = hash(v);
        total += a % 277 + b % 281;
    }
    let a = hash(v);
    bytes[pos] = c;
    let b = hash(v);
    print(a, b, total, bytes);
}

fn main() {
    var bytes: u8[64] = [3; 64];
    for i in 3 { observe(bytes, i as! u8); }
}
