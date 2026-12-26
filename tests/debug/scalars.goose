extern fn dispatch(worker: i64) = "worker_dispatch";

fn main() {
    let ready = true;
    let small:  i8  = -7;
    let change: i16 = -300;
    let offset: i32 = -400000;
    var total: i64 = 7;
    let byte:   u8  = 255;
    let mask:   u16 = 65535;
    let code:   u32 = 4000000000;
    let flags:  u64 = 18446744073709551615;
    let weight: f32 = 1.5;
    let rate:   f64 = 2.25;
    if ready {
        let total = 11;
        dispatch(total);
    }
    total++;
    dispatch(total);
}
