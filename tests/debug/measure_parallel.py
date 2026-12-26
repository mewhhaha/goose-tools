"""Time the verified claim example and a complete multi-process schedule search."""
from pathlib import Path
import re
from statistics import median
import subprocess
from time import perf_counter_ns

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "bin/goose-tools"


def debug(guest, *options):
    return subprocess.check_output(
        [TOOL, "debug", "--parallel", ROOT / "build" / f"{guest}.wasm", "--input", "7", *options],
        text=True, timeout=120,
    )


def measure(guest, mode):
    line = debug(guest, "--schedule", "0012", mode, "200")
    fields = {k: int(v) for k, v in (pair.split("=") for pair in line.split())}
    if fields["dispatches"] != 2:
        raise RuntimeError(f"unexpected outcome {line!r}")
    return fields


def execution():
    rows = []
    print("Claim 0012, 9 batches of 200 warm runs")
    print("plain_ns,probes_ns,record_ns,replay_ns")
    for i in range(9):
        if i % 2 == 0:
            plain = measure("claim-plain", "--normal")
        probes = measure("claim", "--bench")
        if i % 2:
            plain = measure("claim-plain", "--normal")
        row = plain["normal_ns"], probes["normal_ns"], probes["record_ns"], probes["replay_ns"]
        rows.append(row)
        print(*row, sep=",")
    times = [median(column) for column in zip(*rows)]
    print("medians", *times)
    print("relative to plain", *(f"{value/times[0]:.3f}x" for value in times))


def search():
    samples = {1: [], 4: []}
    answer = None
    print("Locks, full search including process startup and checked witness")
    print("jobs,elapsed_ns")
    for i in range(8):
        for jobs in ((1, 4) if i % 2 == 0 else (4, 1)):
            start = perf_counter_ns()
            text = debug("locks", "--explore", "4096", "--jobs", str(jobs), "replay")
            elapsed = perf_counter_ns() - start
            normalized = re.sub(r"jobs=\d+", "jobs=N", text)
            if (not text.startswith("explored=2623 status=complete") or "deadlock=28" not in text
                    or "replay matched schedule=" not in text or (answer and normalized != answer)):
                raise RuntimeError(f"changed search result {text}")
            answer = normalized
            if i:
                samples[jobs].append(elapsed)
                print(jobs, elapsed, sep=",")
    a, b = [median(samples[jobs]) for jobs in (1, 4)]
    print("medians", a, b)
    print(f"speedup {a/b:.3f}x")


if __name__ == "__main__":
    execution()
    search()
