"""Common byte-range editing and paired wall and CPU time measurement."""
import os
from pathlib import Path
import re
import resource
import statistics
import subprocess
import time

if not __debug__:
    raise RuntimeError("The benchmark requires Python assertions to check edits and output.")

TOOL = Path(__file__).resolve().parents[1] / "bin/goose-tools"
GOOSEW = os.environ.get("GOOSEW", "goosew")
WTIME = os.environ.get("WTIME_AOT", "wtime-aot")
ENV = dict(os.environ, GOOSEW_DAEMON="0")


def run(args, ok=(0,)):
    r = subprocess.run(args, capture_output=True, timeout=180, env=ENV)
    if r.returncode not in ok:
        raise RuntimeError(args, r.returncode, r.stdout[:500], r.stderr[:500])
    return r.stdout, r.stderr


def apply_edits(source, changes):
    """Apply ordered CLI fixes at the original UTF-8 byte coordinates."""
    starts = [0] + [m.end() for m in re.finditer(b"\n", source)]

    def offset(pos):
        line, column = pos["line"], pos["character"]
        assert 0 <= line < len(starts)
        end = starts[line + 1] - 1 if line + 1 < len(starts) else len(source)
        assert 0 <= column <= end - starts[line]
        return starts[line] + column

    out = bytearray()
    last = 0
    for change in changes:
        location = change["range"]
        start, end = offset(location["start"]), offset(location["end"])
        assert last <= start < end <= len(source), "overlapping or invalid CLI ranges"
        text = change["newText"].encode()
        assert text.count(b"\n") == source[start:end].count(b"\n")
        out.extend(source[last:start])
        out.extend(text)
        last = end
    out.extend(source[last:])
    return bytes(out)


def quartiles(samples):
    return [round(x, 3) for x in statistics.quantiles(samples, n=4, method="inclusive")]


def child_ms():
    # This harness starts one child at a time. CPU time helps separate
    # a preemption from work in the child. Both totals include startup.
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return (usage.ru_utime + usage.ru_stime) * 1000


def paired_stats(rows):
    changes = [(b/a-1)*100 for a, b in rows]
    return dict(quartiles_ms=[quartiles(v) for v in zip(*rows)],
                paired_percent=quartiles(changes), wins=sum(v < 0 for v in changes),
                original_first_pct=round(statistics.median(changes[::2]), 3),
                edited_first_pct=round(statistics.median(changes[1::2]), 3),
                samples_ms=[[round(a, 6), round(b, 6)] for a, b in rows])


def collect(pair, rounds, *, program=run, wanted=None):
    """Match complete output on every execution, including the three warmups."""
    samples, cpu = [], []
    for i in range(-3, rounds):
        row, work = [None, None], [None, None]
        for j in (i % 2, 1 - i % 2):
            before = child_ms()
            start = time.perf_counter_ns()
            result = program([pair[j]])
            row[j] = (time.perf_counter_ns() - start) / 1e6
            work[j] = child_ms() - before
            assert work[j] > 0, "increase workload for this clock's resolution"
            if wanted is None:
                wanted = result
            if not wanted[0] or wanted[1] or result != wanted:
                raise ValueError("need identical, nonempty stdout and empty stderr on every run")
        if i >= 0:
            samples.append(row)
            cpu.append(work)
    return dict(rounds=rounds, cpu=paired_stats(cpu), **paired_stats(samples)), wanted
