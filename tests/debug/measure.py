"""Print nine batch means and the median per fresh worker run, in ns."""
from pathlib import Path
from statistics import median
import subprocess

ROOT = Path(__file__).resolve().parents[2]


def sample(module, mode):
    line = subprocess.check_output(
        [ROOT / "bin/goose-tools", "debug", ROOT / "build" / module,
         "--input", "7", mode, "250"], text=True
    )
    return {k: int(v) for k, v in (pair.split("=") for pair in line.split())}


rows = []
print("plain_ns,probes_ns,record_ns,replay_ns")
for batch in range(9):
    if batch % 2 == 0:
        plain = sample("plain.wasm", "--normal")
    mapped = sample("worker.wasm", "--bench")
    if batch % 2:
        plain = sample("plain.wasm", "--normal")
    row = plain["normal_ns"], mapped["normal_ns"], mapped["record_ns"], mapped["replay_ns"]
    rows.append(row)
    print(*row, sep=",")
medians = [median(column) for column in zip(*rows)]
print("medians", *medians)
print("relative to plain", *(f"{value/medians[0]:.3f}x" for value in medians))
