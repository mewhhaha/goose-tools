extern fn input() -> i64 = "worker_input";
extern fn dispatch(job: i64) = "worker_dispatch";
extern fn read_slot(slot: i64) -> i64 = "worker_atomic_load";
extern fn claim_slot(
    slot: i64,
    expected: i64,
    owner: i64
) -> i64 = "worker_cas";

fn try_claim(job: i64, me: i64) {
    let seen = read_slot(0);
    if seen == 0 {
        let prior = claim_slot(0, 0, me);
        if prior == 0 {
            dispatch(job);
        }
    }
}

thread_fn claimant(job: i64, me: i64) {
    try_claim(job, me);
}

fn main() {
    let job = input();
    let a = thread_spawn(claimant, job, 1);
    let b = thread_spawn(claimant, job, 2);
    let ok_a = thread_wait(a);
    let ok_b = thread_wait(b);
}
