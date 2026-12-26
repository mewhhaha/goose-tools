"""Measure guest execution separately from interactive, end-to-end back steps."""
import os
from pathlib import Path
import select
from statistics import median
import subprocess
from time import perf_counter_ns

ROOT = Path(__file__).resolve().parents[2]
TOOL = ROOT / "bin/goose-tools"


def launch(module):
    return [TOOL, "debug", ROOT / "build" / f"{module}.wasm", "--input", "7"]


def sample(module, mode, n):
    line = subprocess.check_output([*launch(module), mode, str(n)], text=True, timeout=120)
    return {k: int(v) for k, v in (pair.split("=") for pair in line.split())}


def batch_means(plain_name, mapped_name, n):
    rows = []
    print(f"{mapped_name}   9 batches of {n}")
    print("plain_ns,probes_ns,record_ns,replay_ns")
    for batch in range(9):
        if batch % 2 == 0:
            plain = sample(plain_name, "--normal", n)
        mapped = sample(mapped_name, "--bench", n)
        if batch % 2:
            plain = sample(plain_name, "--normal", n)
        row = plain["normal_ns"], mapped["normal_ns"], mapped["record_ns"], mapped["replay_ns"]
        rows.append(row)
        print(*row, sep=",")
    medians = [median(column) for column in zip(*rows)]
    print("medians", *medians)
    print("relative to plain", *(f"{value/medians[0]:.3f}x" for value in medians))


def back_steps():
    with subprocess.Popen(launch("long"), stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as p:
        def prompt(command=None):
            if command:
                p.stdin.write((command + "\n").encode())
            reply = bytearray()
            while not reply.endswith(b"(goose) "):
                if not select.select([p.stdout], [], [], 10)[0]:
                    raise TimeoutError(command)
                data = os.read(p.stdout.fileno(), 4096)
                if not data:
                    raise RuntimeError(reply)
                reply.extend(data)
            return reply

        def expect(text, response):
            if text.encode() not in response:
                raise RuntimeError(f"expected {text!r}, got {response!r}")

        try:
            print("back steps   50 samples after 10 warmups, including pipes and display")
            prompt()
            for pos in (10, 5000, 9998):
                expect(f"#{pos} ", prompt(f"goto {pos}"))
                durations = []
                for i in range(60):
                    start = perf_counter_ns()
                    result = prompt("back")
                    elapsed = perf_counter_ns() - start
                    expect(f"#{pos - 1} ", result)
                    expect(f"#{pos} ", prompt("step"))
                    if i >= 10:
                        durations.append(elapsed)
                print(pos, "median_ns", int(median(durations)), prompt("stats").splitlines()[0].decode())
            expect("replay matched", prompt("replay"))
            p.stdin.write(b"quit\n")
            if p.wait(timeout=5):
                raise RuntimeError("debugger failed on quit")
        finally:
            if p.poll() is None:
                p.kill()


if __name__ == "__main__":
    batch_means("plain", "worker", 250)
    batch_means("long-plain", "long", 8)
    back_steps()
