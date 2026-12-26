extern fn dispatch(worker: i64) = "worker_dispatch";

recursive fn cost(n: i64) -> i64 {
    var total = n;
    if n > 0 {
        let last = cost(n - 1);
        total += last;
    }
    return total;
}

fn main() {
    let result = cost(3) + cost(2);
    dispatch(result);
}
