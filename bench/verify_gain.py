"""Time the actual CLI edits to one trusted, self-contained Goose benchmark.

This command compiles and EXECUTES your benchmark. Run only on trusted local
code with deterministic inputs and a printed checksum. Each edit must earn
a gain alone and added last. Up to four edits, also test every intermediate
combination. Require the full patch and each comparison to pass on every
input in both profiles. Ordinary lint never executes code.
"""
import argparse
import hashlib
from itertools import combinations
import json
import math
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
from typing import NamedTuple

if __package__:
    from . import samples as measure
else:
    import samples as measure


def digest(data):
    return hashlib.sha256(data).hexdigest()


def gain_summary(pairs, *, whole):
    wins = sum(100 * b <= 98 * a for a, b in pairs)
    before, after = map(math.fsum, zip(*pairs))
    enough = 4 * wins >= 3 * len(pairs) if whole else 2 * wins >= len(pairs)
    return dict(wins=wins, pairs=len(pairs), total_percent=round(100 * (after / before - 1), 3),
                passed=enough and 100 * after <= 98 * before)


def consistent_gain(stats):
    """Check both orders and metrics for a sustained gain without a p90 loss."""
    groups = []
    n = stats["rounds"]
    if n < 32 or n % 2:
        raise ValueError("need an even number of at least 32 pairs")
    for metric, series in (("elapsed", stats), ("cpu", stats["cpu"])):
        rows = series["samples_ms"]
        if len(rows) != n or any(len(row) != 2 for row in rows) or any(
                t <= 0 or not math.isfinite(t) for row in rows for t in row):
            raise ValueError("incomplete or unresolved timing sample")
        for offset, order in enumerate(("original-first", "edited-first")):
            pairs = rows[offset::2]
            group = gain_summary(pairs, whole=True)
            # A large early gain can hide a later slowdown. Split *within*
            # each order, preserving time order and every sample. When
            # odd, the later half gets the extra pair.
            mid = len(pairs) // 2
            halves = [gain_summary(batch, whole=False)
                      for batch in (pairs[:mid], pairs[mid:])]
            # Losing pairs must not consume the saving or make the slow
            # end of either distribution worse. Nearest-rank p90 on each
            # side, computed from the same raw samples we publish.
            rank = (9 * len(pairs) - 1) // 10
            tail = [sorted(times)[rank] for times in zip(*pairs)]
            group["passed"] = (group["passed"] and tail[1] <= tail[0] and
                               all(half["passed"] for half in halves))
            groups.append(dict(metric=metric, order=order, p90_ms=tail, halves=halves, **group))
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


# Testing every way to add one edit takes n * 2**(n-1) comparisons.
# Bound that cost at 32, plus the full patch. For larger sets, keep
# testing both extremes of each interaction with linear space and time
# in the number of comparisons.
ALL_CONTEXTS = 4


def comparisons(source, rows):
    """Build both sides at the original offsets, even for subsets."""
    changes = [r["fix"] for r in rows]
    together = measure.apply_edits(source, changes)
    for i, change in enumerate(changes):
        yield [], source, [i], measure.apply_edits(source, [change])
    if len(changes) == 1:
        return
    all_edits = list(range(len(changes)))
    yield [], source, all_edits, together
    if len(changes) <= ALL_CONTEXTS:
        # A pair may interfere even if both edits help alone and added
        # last. Visit each intermediate edge once in stable source order.
        for count in range(1, len(changes) - 1):
            for subset in combinations(all_edits, count):
                base = list(subset)
                before = measure.apply_edits(source, [changes[j] for j in base])
                for i in all_edits:
                    if i not in base:
                        added = sorted([*base, i])
                        after = measure.apply_edits(source, [changes[j] for j in added])
                        yield base, before, added, after
    # Compare against every one-edit deletion of the patch. A win over the
    # original can still be a loss relative to keeping the other edits.
    for i in all_edits:
        base = all_edits[:i] + all_edits[i+1:]
        without = measure.apply_edits(source, [changes[j] for j in base])
        yield base, without, all_edits, together


def compile_wasm(src, profile, wasm):
    command([str(Path(shutil.which(measure.GOOSEW) or measure.GOOSEW).resolve()), src,
             "--target", "wasm-direct", "--wasm-bundled-host", profile, "-o", wasm], src.parent)


def executable(src, data, profile, name, reference=None):
    # Compile every variant at one path. Also compile the untouched
    # benchmark in its real directory. Fail closed if moving the file
    # into scratch changed any lowering or resolved a different import.
    src.write_bytes(data)
    wasm = src.parent / (name + ".wasm")
    elf = src.parent / (name + ".elf")
    compile_wasm(src, profile, wasm)
    if reference is not None:
        check = src.parent / "reference.wasm"
        compile_wasm(reference, profile, check)
        if wasm.read_bytes() != check.read_bytes():
            raise ValueError(f"{profile} Wasm differs in scratch. Use a standalone benchmark.")
    command([str(Path(shutil.which(measure.WTIME) or measure.WTIME).resolve()), wasm,
             "--backend", "x64", "-o", elf], src.parent)
    return elf


class Build(NamedTuple):
    path: Path
    wasm: str
    elf: str


def prepare(src, data, profile, name, reference=None):
    """Fingerprint each output before the next build can reuse a scratch path."""
    path = executable(src, data, profile, name, reference)
    return Build(path, digest(path.with_suffix(".wasm").read_bytes()), digest(path.read_bytes()))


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
    if path.is_symlink():
        raise ValueError("use the benchmark file directly, without a symlink")
    path = path.resolve(strict=True)
    original = path.read_bytes()
    if any(not p.is_file() for p in inputs):
        raise ValueError("each --input must be a regular file")
    # Freeze input bytes before running any code. Compare every profile
    # and edit combination with the same baseline output for that case.
    cases = [p.read_bytes() for p in inputs] or [b""]
    outputs = [None] * len(cases)
    checks = []
    rows = read_edits(path)
    together = measure.apply_edits(original, [row["fix"] for row in rows])
    exhaustive = len(rows) <= ALL_CONTEXTS
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp).resolve() / path.name
        src.write_bytes(original)
        if read_edits(src) != [dict(row, path=str(src)) for row in rows]:
            raise ValueError("lint results differ in scratch. Use a standalone benchmark.")
        for profile in ("-O0", "-O2"):
            compiled = {(): prepare(src, original, profile, "original", reference=path)}

            def variant(indexes, data, side):
                key = tuple(indexes)
                if key in compiled:
                    return compiled[key]
                if exhaustive or len(indexes) == len(rows):
                    name = f"variant-{len(compiled):02d}"
                    compiled[key] = prepare(src, data, profile, name)
                    return compiled[key]
                return prepare(src, data, profile, side)

            for base, left, indexes, changed in comparisons(original, rows):
                before = variant(base, left, "before")
                after = variant(indexes, changed, "after")
                # A source change can disappear during lowering or AOT.
                # Timing noise cannot turn the same program into a gain.
                identical = [kind for kind in ("wasm", "elf")
                             if getattr(before, kind) == getattr(after, kind)]
                for i, payload in enumerate(cases):
                    def run(cmd, data=payload):
                        return command(cmd, src.parent, data=data)

                    stats, outputs[i] = measure.collect(
                        [before.path, after.path], rounds, wanted=outputs[i], program=run)
                    groups = consistent_gain(stats)
                    result = dict(baseline_edits=base, before=digest(left), profile=profile,
                                  edits=indexes, after=digest(changed),
                                  before_wasm=before.wasm, after_wasm=after.wasm,
                                  before_elf=before.elf, after_elf=after.elf, identical=identical,
                                  groups=groups, passed=not identical and all(g["passed"] for g in groups),
                                  **stats)
                    if inputs:
                        result["input"] = i
                    checks.append(result)
        passed = all(result["passed"] for result in checks)
        patch = checked_patch(src, original, together) if passed and diff else b""
        if path.read_bytes() != original:
            raise ValueError("benchmark changed during measurement")
        if any(p.read_bytes() != data for p, data in zip(inputs, cases)):
            raise ValueError("benchmark input changed during measurement")
        report = dict(file=path.name, machine=platform.machine(), source=digest(original),
                      after=digest(together), passed=passed, checks=checks,
                      contexts="all" if exhaustive else "alone-and-last",
                      edits=[dict(rule=r["rule"], range=r["range"]) for r in rows])
        if inputs:
            report["inputs"] = [dict(sha256=digest(data), bytes=len(data),
                                     stdout_sha256=digest(output[0]))
                                for data, output in zip(cases, outputs)]
        else:
            report["stdout_sha256"] = digest(outputs[0][0])
        return report, patch


def main():
    parser = argparse.ArgumentParser(
        prog="goose-tools verify-gain", description=__doc__,
        epilog="Exits 0 on a measured gain, 1 if unconfirmed or 2 on error. "
               "Only a passing --diff writes a patch. Never changes the source.")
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
        if report["contexts"] != "all":
            print("Testing each edit alone and added last, plus the full patch. "
                  "Use up to four edits for every subset.", file=stream)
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
            if result["identical"]:
                print("  identical compiled output", ", ".join(result["identical"]), file=stream)
            for g in result["groups"]:
                if not g["passed"]:
                    print(" ", g["metric"], g["order"], g["wins"], "of", g["pairs"],
                          "pairs gained at least 2%, total %", g["total_percent"],
                          "p90 ms", *g["p90_ms"], file=stream)
                    for phase, part in zip(("first", "second"), g["halves"]):
                        if not part["passed"]:
                            print("   ", phase, "half", part["wins"], "of", part["pairs"],
                                  "pairs gained at least 2%, total %", part["total_percent"], file=stream)
    if not report["passed"]:
        return 1
    if args.diff:
        sys.stdout.buffer.write(patch)
    return 0


if __name__ == "__main__":
    sys.exit(main())
