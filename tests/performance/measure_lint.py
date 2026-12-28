"""Median process wall time on identical inputs. Run from the repository root."""
import argparse
import json
from pathlib import Path
import statistics
import subprocess
import time

from measure import ENV, TOOL


def sample(tool, extra, entry):
    command = [tool, "lint", "--json", *extra, entry]
    start = time.perf_counter_ns()
    run = subprocess.run(command, env=ENV, capture_output=True, timeout=240)
    ms = (time.perf_counter_ns() - start) / 1e6
    assert run.returncode in (0, 1) and not run.stderr, (command, run.stderr[:500])
    rows = json.loads(run.stdout)
    assert run.returncode == int(any(x["severity"] == "warning" for x in rows)), command
    return ms, run.stdout


def compare(entry, baseline, rounds):
    commands = {"default": (TOOL, []), "advice": (TOOL, ["--advice"]),
                "diagnostics": (TOOL, ["--no-fixes"]),
                "diagnostics-advice": (TOOL, ["--no-fixes", "--advice"])}
    if baseline:
        commands.update({"baseline": (baseline, []), "baseline-advice": (baseline, ["--advice"])})
    times = {key: [] for key in commands}
    outputs = {}
    order = list(commands)
    # First round warms the cache, then rotate the first command.
    for i in range(rounds + 1):
        for key in order:
            elapsed, raw = sample(*commands[key], entry)
            assert outputs.setdefault(key, raw) == raw, (entry, key, "nondeterministic output")
            if i:
                times[key].append(elapsed)
        order = order[1:] + order[:1]
    reports = {key: json.loads(data) for key, data in outputs.items()}
    for key, other in [("default", "advice"), ("baseline", "baseline-advice")]:
        if key in reports:
            assert reports[key] == [r for r in reports[other] if r["severity"] != "advice"]
    for key, other in [("default", "diagnostics"), ("advice", "diagnostics-advice")]:
        expected = [{k: v for k, v in row.items() if k != "fix"} for row in reports[key]]
        assert expected == reports[other], (entry, key, "diagnostics changed without fixes")
    print(json.dumps({
        "entry": str(entry), "rounds": rounds,
        "rows": {key: len(rows) for key, rows in reports.items()},
        "same_default": (outputs["default"] == outputs["baseline"] if baseline else None),
        "median_ms": {key: round(statistics.median(t), 3) for key, t in times.items()},
        "samples_ms": {key: [round(ms, 3) for ms in t] for key, t in times.items()},
    }), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rounds", default=9, type=int)
    parser.add_argument("--baseline", type=Path, help="another built goose-tools wrapper")
    parser.add_argument("entry", nargs="*", type=Path, default=[
        Path("tests/performance/controls.goose"), Path("tests/performance/costs.goose"), Path("src/main.goose")])
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("rounds must be positive")
    for path in args.entry:
        compare(path, args.baseline, args.rounds)
