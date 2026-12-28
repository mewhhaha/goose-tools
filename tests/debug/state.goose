import os;

extern fn queue_depth() -> i64 = "worker_input";
extern fn dispatch(worker: i64) = "worker_dispatch";

var jobs: i64[>..] = [];
var sum: i64 = 0;

fn update(n: i64) -> i64 {
    for i in 750 {
        let jitter = random_seed() & 1;
        let tick = clock_ns() & 1;
        jobs.push(n + i + tick + (jitter as i64));
        sum += jobs[i];
        if i % 100 == 99 {
            dispatch(sum);
        }
    }
    return sum;
}

fn main() {
    let count = queue_depth();
    let result = update(count);
    dispatch(result);
}
