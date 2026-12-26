extern fn input() -> i64 = "worker_input";
extern fn dispatch(job: i64) = "worker_dispatch";
extern fn read_slot(slot: i64) -> i64 = "worker_load";
extern fn set_slot(slot: i64, owner: i64) = "worker_store";

thread_fn producer(job: i64) {
    set_slot(0, job);
    let sent = qput(job);
}

thread_fn consumer() {
    let job = qget<i64>();
    let seen = read_slot(0);
    if job == seen {
        dispatch(job);
    }
}

fn main() {
    let job = input();
    let a = thread_spawn(consumer);
    let b = thread_spawn(producer, job);
    let ok_a = thread_wait(a);
    let ok_b = thread_wait(b);
}
