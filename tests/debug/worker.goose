import os;

extern fn queue_depth() -> i64 = "worker_input";
extern fn dispatch(worker: i64) = "worker_dispatch";

fn main() {
    let queued = queue_depth();
    let tick = clock_ns() & 1;
    let jitter = (random_seed() & 1) as i64;
    let east = queued + tick;
    let west = 1 + jitter;
    // Bug: the longer queue wins. For input 7, west should win.
    let chosen = if east > west { 0 } else { 1 };
    dispatch(chosen);
}
