"""Time the actual CLI edits to one trusted, self-contained Goose benchmark.

This command compiles and EXECUTES your benchmark. Run only on trusted local
code with deterministic inputs and a printed checksum. Run from the repository
root after ./build.sh. Ordinary goose-tools lint never executes input programs.
"""
import argparse
import hashlib
import json
import math
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

if __package__:
    from . import measure
else:
    import measure


def digest(data):
    return hashlib.sha256(data).hexdigest()


def consistent_gain(stats):
    """Require consistent wins and a net saving in every execution order."""
    groups = []
    n = stats["rounds"]
    if n < 32 or n % 2:
        raise ValueError("need an even number of at least 32 pairs")
    for metric, series in (("elapsed", stats), ("cpu", stats["cpu"])):
        rows = series["samples_ms"]
        if len(rows) != n or any(t <= 0 or not math.isfinite(t) for row in rows for t in row):
            raise ValueError("incomplete or unresolved timing sample")
        for offset, order in enumerate(("original-first", "edited-first")):
            pairs = rows[offset::2]
            wins = sum(100 * b <= 98 * a for a, b in pairs)
            before, after = map(math.fsum, zip(*pairs))
            # A large loss in the remaining pairs must not be hidden by the win count.
            groups.append(dict(metric=metric, order=order, wins=wins, pairs=len(pairs),
                               total_percent=round(100 * (after / before - 1), 3),
                               passed=4 * wins >= 3 * len(pairs) and 100 * after <= 98 * before))
    return groups


def command(args, directory, codes=(0,), *, data=None):
    proc = subprocess.run(args, cwd=directory, env=dict(measure.ENV, PWD=str(directory)),
                          capture_output=True, input=data if data is not None else b"", timeout=180)
    if proc.returncode not in codes:
        name = Path(args[0]).name
        raise ValueError(f"{name} exited {proc.returncode}, expected {codes}")
    return proc.stdout, proc.stderr


def read_edits(src):
    raw, errors = command([measure.TOOL, "lint", "--json", "--performance-only", src],
                          src.parent, (0, 1))
    rows = json.loads(raw)
    if errors or not rows:
        raise ValueError("need at least one performance edit from the CLI")
    for row in rows:
        if (row["severity"] != "warning" or not row.get("fix") or
                row["range"] != row["fix"]["range"] or Path(row["path"]) != src):
            raise ValueError("need a valid single file with a checked edit for every warning")
    return rows


def comparisons(source, rows):
    """Measure each edit alone, their union, then each edit added last."""
    changes = [r["fix"] for r in rows]
    together = measure.apply_edits(source, changes)
    for i, change in enumerate(changes):
        yield [], source, [i], measure.apply_edits(source, [change])
    if len(changes) == 1:
        return
    all_edits = list(range(len(changes)))
    yield [], source, all_edits, together
    # Compare against every one-edit deletion of the patch. A win over the
    # original can still be a loss relative to keeping the other edits.
    for i in all_edits:
        base = all_edits[:i] + all_edits[i+1:]
        without = measure.apply_edits(source, [changes[j] for j in base])
        yield base, without, all_edits, together


def executable(src, data, profile, name):
    # Compile both versions at the exact same source path in scratch.
    src.write_bytes(data)
    wasm = src.parent / (name + ".wasm")
    elf = src.parent / (name + ".elf")
    command([str(Path(shutil.which(measure.GOOSEW) or measure.GOOSEW).resolve()), src,
             "--target", "wasm-direct", "--wasm-bundled-host", profile, "-o", wasm], src.parent)
    command([str(Path(shutil.which(measure.WTIME) or measure.WTIME).resolve()), wasm,
             "--backend", "x64", "-o", elf], src.parent)
    return elf


def checked_patch(src, original, changed):
    """Only apply to scratch. Require the exact bytes that passed the gate."""
    src.write_bytes(original)
    patch, _ = command([measure.TOOL, "lint", "--performance-only", "--diff", src],
                       src.parent, (1,))
    command(["git", "apply", "--no-index", "--whitespace=nowarn", "-"], src.parent, data=patch)
    if src.read_bytes() != changed:
        raise ValueError("patch differs from measured edit set")
    return patch


def check(path, rounds, diff, inputs=()):
    original = path.read_bytes()
    if any(not p.is_file() for p in inputs):
        raise ValueError("each --input must be a regular file")
    # Freeze input bytes before running any code. Compare every profile
    # and edit combination with the same baseline output for that case.
    cases = [p.read_bytes() for p in inputs] or [b""]
    outputs = [None] * len(cases)
    checks = []
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp).resolve() / path.name
        src.write_bytes(original)
        rows = read_edits(src)
        for profile in ("-O0", "-O2"):
            baseline = executable(src, original, profile, "original")
            combined = None
            for base, left, indexes, changed in comparisons(original, rows):
                before = executable(src, left, profile, "without") if base else baseline
                # Reuse the same full-patch binary across all its comparisons.
                if len(indexes) == len(rows):
                    if combined is None:
                        combined = executable(src, changed, profile, "combined")
                    after = combined
                else:
                    after = executable(src, changed, profile, "edited")
                for i, payload in enumerate(cases):
                    def run(cmd, data=payload):
                        return command(cmd, src.parent, data=data)

                    stats, outputs[i] = measure.collect(
                        [before, after], rounds, wanted=outputs[i], program=run)
                    groups = consistent_gain(stats)
                    result = dict(baseline_edits=base, before=digest(left), profile=profile,
                                  edits=indexes, after=digest(changed),
                                  groups=groups, passed=all(g["passed"] for g in groups), **stats)
                    if inputs:
                        result["input"] = i
                    checks.append(result)
        passed = all(result["passed"] for result in checks)
        patch = checked_patch(src, original, changed) if passed and diff else b""
        if path.read_bytes() != original:
            raise ValueError("benchmark changed during measurement")
        if any(p.read_bytes() != data for p, data in zip(inputs, cases)):
            raise ValueError("benchmark input changed during measurement")
        report = dict(file=path.name, machine=platform.machine(), source=digest(original),
                      after=digest(changed), passed=passed, checks=checks,
                      edits=[dict(rule=r["rule"], range=r["range"]) for r in rows])
        if inputs:
            report["inputs"] = [dict(sha256=digest(data), bytes=len(data),
                                     stdout_sha256=digest(output[0]))
                                for data, output in zip(cases, outputs)]
        else:
            report["stdout_sha256"] = digest(outputs[0][0])
        return report, patch


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("benchmark", type=Path, help="Trusted .goose file. Compiled and executed.")
    parser.add_argument("--rounds", type=int, default=32, help="Even number of pairs, at least 32.")
    parser.add_argument("--input", type=Path, action="append", default=[], metavar="FILE",
                        help="Feed this file to stdin. Repeat for independent required cases. "
                             "Default: empty stdin.")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--json", action="store_true", help="Include all samples and SHA-256 digests.")
    mode.add_argument("--diff", action="store_true",
                      help="Print the CLI patch relative to the file's directory only if all checks pass.")
    args = parser.parse_args()
    if args.rounds < 32 or args.rounds % 2:
        parser.error("--rounds must be even and at least 32")
    if args.benchmark.suffix != ".goose" or not args.benchmark.is_file():
        parser.error("expected a trusted .goose benchmark file")
    try:
        report, patch = check(args.benchmark, args.rounds, args.diff, args.input)
    except (AssertionError, KeyError, OSError, subprocess.SubprocessError, ValueError) as err:
        parser.error(str(err) or "failed to verify the benchmark or edit set")
    if args.json:
        print(json.dumps(report))
    else:
        stream = sys.stderr if args.diff else sys.stdout
        for result in report["checks"]:
            base = result["baseline_edits"]
            names = ", ".join(f"{i+1} {report['edits'][i]['rule']}"
                              for i in result["edits"] if i not in base)
            if base:
                names += " added to " + ", ".join(str(i+1) for i in base)
            if "input" in result:
                names = f"input {result['input'] + 1} · " + names
            print(result["profile"], names, "elapsed %", result["paired_percent"][1],
                  "CPU %", result["cpu"]["paired_percent"][1],
                  "passed" if result["passed"] else "gain unconfirmed", file=stream)
            for g in result["groups"]:
                if not g["passed"]:
                    print(" ", g["metric"], g["order"], g["wins"], "of", g["pairs"],
                          "pairs gained at least 2%, total %", g["total_percent"], file=stream)
    if not report["passed"]:
        return 1
    if args.diff:
        sys.stdout.buffer.write(patch)
    return 0


if __name__ == "__main__":
    sys.exit(main())
