import os;

extern fn queue_depth() -> i64 = "worker_input";
extern fn dispatch(worker: i64) = "worker_dispatch";

fn estimate(depth: i64, urgent: bool) -> i64 {
    var total: i64 = 0;
    for i in 3 {
        let candidate = depth + i;
        if urgent {
            // Bug: the second job is charged twice.
            let charge = if i == 1 { candidate * 2 } else { candidate };
            total += charge;
        }
    }
    return total;
}

fn main() {
    let queued = queue_depth();
    let tick = clock_ns() & 1;
    let jitter = (random_seed() & 1) as i64;
    let capacity = 29 + tick + jitter;
    let load = estimate(queued, true);
    let chosen = if load > capacity { 1 } else { 0 };
    dispatch(chosen);
}
