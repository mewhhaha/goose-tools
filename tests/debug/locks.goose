extern fn take(slot: i64) = "worker_lock";
extern fn release(slot: i64) = "worker_unlock";

thread_fn transfer(first: i64, second: i64) {
    take(first);
    take(second);
    release(second);
    release(first);
}

fn main() {
    let a = thread_spawn(transfer, 0, 1);
    let b = thread_spawn(transfer, 1, 0);
    let ok_a = thread_wait(a);
    let ok_b = thread_wait(b);
}
