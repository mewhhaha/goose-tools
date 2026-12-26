"""Explore disjoint choice prefixes on independent sandboxed wtime processes."""

import os
import subprocess
import sys
from collections import deque
from contextlib import ExitStack
from pathlib import Path


HOST = Path(__file__).resolve().parents[1] / "build" / "debug.elf"
MAX_TURNS = 1024
MAX_SCHEDULES = 65536
MAX_JOBS = 8
# Keep the traversal and selected counterexample independent of CPU count.
WINDOW = 32
KINDS = ("duplicate", "deadlock", "trap", "race")


def number(text, limit, label, low=1):
    if not text.isascii() or not text.isdigit() or len(text) > 10 or not low <= int(text) <= limit:
        raise ValueError(f"{label} must be {low}..{limit}")
    return int(text)


def worker(stack, module, value):
    # No shell, file, network, environment or threading grants for the guest.
    child = stack.enter_context(subprocess.Popen(
        [HOST, "--", "--walk", str(len(module)), str(value), "0"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
    ))
    stack.callback(child.kill)
    child.stdin.write(module)
    child.stdin.flush()
    return child


def result(child, prefix):
    # The runtime, not the coordinator, decides when to switch, who can
    # run, and whether a shared access is ordered by synchronization.
    line = child.stdout.readline(2 * MAX_TURNS + 16)
    parts = line.rstrip(b"\n").split(b" ")
    if len(parts) != 4 or not line.endswith(b"\n"):
        raise ValueError("schedule worker stopped without a complete result")
    path, masks, flags, count = parts
    if (len(path) > MAX_TURNS or len(path) != len(masks) or not path.startswith(prefix)
            or len(flags) != len(KINDS) or flags.strip(b"01")):
        raise ValueError("invalid result from schedule worker")
    for step, code in zip(path, masks):
        mask = code - 64
        if not (48 <= step <= 52 and 0 < mask < 32 and mask & (mask - 1) and mask & (1 << (step - 48))):
            raise ValueError("invalid runnable set from schedule worker")
    if not count.isdigit() or len(count) > 4 or int(count) > 4096:
        raise ValueError("invalid dispatch count from schedule worker")
    return path, masks, flags, int(count)


def alternatives(path, masks, depth):
    # A worker completes one leaf by always choosing the lowest ready ID
    # after its prefix. Every other leaf first disagrees at one unique
    # contested turn. Each such disagreement starts one disjoint subtree.
    for i in range(depth, len(path)):
        mask = masks[i] - 64
        for tid in range(5):
            if mask & (1 << tid) and path[i] != 48 + tid:
                yield path[:i] + bytes([48 + tid])


def explore(workers, prefix, budget):
    pending = deque([prefix])
    counts = [0] * len(KINDS)
    best = None
    checked = 0
    low, high = 4096, 0
    truncated = False
    while pending and checked < budget:
        width = min(WINDOW, len(pending), budget - checked)
        batch = [pending.popleft() for _ in range(width)]
        # Send a request to each process before reading any reply. Consume
        # results in request order, regardless of which child finished first.
        for start in range(0, width, len(workers)):
            tasks = list(zip(workers, batch[start:start + len(workers)]))
            for child, key in tasks:
                child.stdin.write((key or b"-") + b"\n")
                child.stdin.flush()
            for child, key in tasks:
                path, masks, flags, count = result(child, key)
                low, high = min(low, count), max(high, count)
                checked += 1
                rank = flags.find(b"1")
                if rank < 0:
                    rank = len(KINDS)
                candidate = (rank, len(path), path, flags)
                if best is None or candidate < best:
                    best = candidate
                for i, flag in enumerate(flags):
                    counts[i] += flag == 49
                for other in alternatives(path, masks, len(key)):
                    # Do not keep siblings which could never fit in the
                    # remaining budget. Report truncation even at exactly N.
                    if len(pending) >= budget - checked:
                        truncated = True
                        break
                    pending.append(other)
    rank, _, path, flags = best
    kind = KINDS[rank] if rank < len(KINDS) else "clean"
    status = "bounded" if pending or truncated else "complete"
    findings = " ".join(f"{name}={n}" for name, n in zip(KINDS, counts))
    return (f"explored={checked} status={status} jobs={len(workers)} {findings} "
            f"dispatches={low}..{high} selected={kind} flags={flags.decode('ascii')} schedule={path.decode('ascii')}")


def main():
    size, value, limit, jobs, schedule = sys.argv[1:]
    size = number(size, 1048576, "module size")
    value = number(value, 1000000, "input", 0)
    budget = number(limit, MAX_SCHEDULES, "schedule budget")
    available = len(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else os.cpu_count()
    count = min(budget, number(jobs, MAX_JOBS, "jobs") if jobs else min(4, available or 1))
    prefix = schedule.encode("ascii")
    if len(prefix) > MAX_TURNS or prefix.strip(b"01234"):
        raise ValueError("invalid schedule prefix")
    module = sys.stdin.buffer.read(size)
    if len(module) != size:
        raise ValueError("truncated worker module")
    with ExitStack() as stack:
        workers = [worker(stack, module, value) for _ in range(count)]
        summary = explore(workers, prefix, budget)
        for child in workers:
            child.stdin.close()
        for child in workers:
            if child.wait():
                raise ValueError("schedule worker failed")
    print(summary)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f"goose-tools debug: {error}")
