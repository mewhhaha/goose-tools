"""Count executed Wasm instructions on controlled examples at both profiles.

Run from the repository root with goosew, wtime-aot and WABT on PATH.
All programs come from the reviewed local test inputs. No application or
downloaded source is executed. Do not time instrumented binaries.
"""
import json
import os
from pathlib import Path
import shutil
import sys
import tempfile

from check_edits import EDITS, fix_rows
from differential import CASES, assemble, scenarios
from measure import GOOSEW, WTIME, WAT, TOOL, run
from test_performance import COSTS, edit

WASM2WAT = WAT or shutil.which("wasm2wat")
WAT2WASM = os.environ.get("WAT2WASM") or (
    Path(WASM2WAT).with_name("wat2wasm") if WASM2WAT else None)
GROUPS = {
    "load8": ("i32.load8_s", "i32.load8_u", "i64.load8_s", "i64.load8_u"),
    "load16": ("i32.load16_s", "i32.load16_u", "i64.load16_s", "i64.load16_u"),
    "store8": ("i32.store8", "i64.store8"),
    "wordStores": ("i32.store",),
    "i64Stores": ("i64.store",),
    "i32Loads": ("i32.load",),
    "i64Loads": ("i64.load",),
    "i64Multiplies": ("i64.mul",),
    "divs": ("i32.div_s", "i32.div_u", "i64.div_s", "i64.div_u",
             "i32.rem_s", "i32.rem_u", "i64.rem_s", "i64.rem_u"),
    "branches": ("br_if", "if"),
    "calls": ("call",),
    "unsignedCompares": ("i32.lt_u", "i32.gt_u", "i64.lt_u", "i64.gt_u"),
}
SIMPLE = {op: name for name, ops in GROUPS.items() for op in ops}
COUNTERS = ("loop", *GROUPS, "copy", "fill", "copyBytes", "fillBytes")


def increment(key, amount="i64.const 1"):
    return f"global.get $probe_{key}\n{amount}\ni64.add\nglobal.set $probe_{key}"


def instrument(body):
    """Instrument WABT's unfolded, named direct Wasm32 text after optimization."""
    entry = '(export "_start" (func $_start))'
    assert body.count(entry) == 1 and "(func $print_i64 " in body
    assert "(func $newline " in body and "$probe_" not in body
    body = body.replace(entry, '(export "_start" (func $probe_entry))').strip()
    assert body.endswith(")")
    out = []
    for line in body[:-1].splitlines():
        op = line.lstrip().split(" ", 1)[0].rstrip(")")
        if op == "loop":
            # Count entries, including back edges, not just loop declarations.
            assert ";;" in line
            out.extend((line, increment("loop")))
            continue
        if op in SIMPLE:
            out.append(increment(SIMPLE[op]))
        if op in ("memory.copy", "memory.fill"):
            # The top operand is an unsigned byte count. Restore it exactly.
            key = op.split(".")[1]
            out.extend(("global.set $probe_size", increment(key),
                        increment(key + "Bytes", "global.get $probe_size\ni64.extend_i32_u"),
                        "global.get $probe_size"))
        out.append(line)
    out.append("(global $probe_size (mut i32) (i32.const 0))")
    out.extend(f"(global $probe_{k} (mut i64) (i64.const 0))" for k in COUNTERS)
    # Snapshot all counters before calling the instrumented print helpers.
    out.append("(func $probe_entry")
    out.extend(f"(local $saved_{k} i64)" for k in COUNTERS)
    out.append("call $_start")
    out.extend(f"global.get $probe_{k}\nlocal.set $saved_{k}" for k in COUNTERS)
    out.extend(f"local.get $saved_{k}\ncall $print_i64\ncall $newline" for k in COUNTERS)
    out.append("))")
    return "\n".join(out)


def probe(root, source, opt):
    src, wasm, wat, elf = (root / ("test." + ext) for ext in ("goose", "wasm", "wat", "elf"))
    src.write_bytes(source)
    run([GOOSEW, src, "--target", "wasm-direct", "--wasm-bundled-host",
         "--wasm-names", opt, "-o", wasm])
    run([WTIME, wasm, "--backend", "x64", "-o", elf])
    expected, err = run([elf])
    assert expected and not err
    text = run([WASM2WAT, "--enable-all", wasm])[0].decode()
    wat.write_text(instrument(text))
    run([WAT2WASM, "--enable-all", wat, "-o", wasm])
    run([WTIME, wasm, "--backend", "x64", "-o", elf])
    measured, err = run([elf])
    assert not err and measured.startswith(expected), (err, expected, measured[:120])
    counts = list(map(int, measured[len(expected):].splitlines()))
    assert len(counts) == len(COUNTERS)
    return expected, dict(zip(COUNTERS, counts))


def samples(root):
    for name, count in EDITS.items():
        src = COSTS.with_name(name + ".goose").read_bytes()
        scratch = root / "edit.goose"
        scratch.write_bytes(src)
        options = fix_rows(scratch)
        assert len(options) == count
        for i, row in enumerate(options, 1):
            yield f"{name}-{i}", row["rule"], src, edit(src, [row["fix"]]), row.get("evidence", {})
    for name, a, b, post, reason in scenarios():
        if reason:
            continue
        # Fail the first predicate to exercise early exit.
        if name in ("count-all", "filter-all"):
            post = post.replace('"ab cd"', r'"\0b cd"')
        original = assemble(a, post).encode()
        # A change in the cost model must not silently turn a positive
        # measurement into a measurement of a withheld substitution.
        scratch = root / "manual.goose"
        scratch.write_bytes(original)
        output, err = run([TOOL, "lint", "--advice", "--json", scratch])
        row, = json.loads(output)
        assert not err and row["rule"] == name and row["severity"] == "advice" and "fix" not in row, (name, row)
        yield name, name, original, assemble(b, post).encode(), {}


def main():
    if not __debug__:
        sys.exit("Run without python -O to enable verification.")
    if not WASM2WAT or not WAT2WASM or not Path(WAT2WASM).is_file():
        sys.exit("Set WASM2WAT and WAT2WASM to the WABT executables.")
    requested = set(sys.argv[1:])
    with tempfile.TemporaryDirectory(dir="build") as directory:
        root = Path(directory).resolve()
        cases = list(samples(root))
        missing = requested - {key for name, rule, *_ in cases for key in (name, rule)}
        if missing:
            sys.exit("Unknown rule or sample " + ", ".join(sorted(missing)))
        for name, rule, original, after, evidence in cases:
            if requested and name not in requested and rule not in requested:
                continue
            for opt in ("-O0", "-O2"):
                a, before = probe(root, original, opt)
                b, changed = probe(root, after, opt)
                assert a == b, (name, opt, a, b)
                # Check the resource targeted by each edit on this
                # particular fixture. Manual alternatives can trade costs.
                if rule in ("drain-loop", "bounded-truncate", "counted-pop"):
                    assert changed["loop"] < before["loop"], (name, opt, before, changed)
                elif rule in ("resize-zero", "guarded-pop", "bounded-fill", "bounded-append", "shift-left", "shift-right"):
                    if rule in ("bounded-append", "shift-left", "shift-right"):
                        assert changed["loop"] < before["loop"], (name, opt, before, changed)
                        if rule == "shift-right" and evidence["elementBytes"] == 10:
                            # The packed record already used memory.copy per element.
                            assert changed["copy"] < before["copy"], (name, opt, before, changed)
                            assert changed["copyBytes"] == before["copyBytes"], (name, opt, before, changed)
                        else:
                            assert changed["copyBytes"] > before["copyBytes"], (name, opt, before, changed)
                    assert changed["branches"] < before["branches"], (name, opt, before, changed)
                elif rule in ("remove-once", "remove-loop"):
                    assert changed["i64Multiplies"] < before["i64Multiplies"], (name, opt, before, changed)
                elif rule in ("invariant-guard", "invariant-value"):
                    assert changed["loop"] < before["loop"], (name, opt, before, changed)
                    assert changed["load8"] < before["load8"], (name, opt, before, changed)
                elif rule == "duplicate-hash":
                    # The pinned 4..8 byte branch hashes two overlapping
                    # 32-bit loads. Longer strings can use 64-bit loads.
                    loads = ("load8", "i32Loads", "i64Loads")
                    assert sum(changed[k] for k in loads) < sum(before[k] for k in loads), (name, opt, before, changed)
                    assert changed["i64Multiplies"] < before["i64Multiplies"], (name, opt, before, changed)
                elif rule == "wide-byte-load":
                    # The words fixture includes both plain views and an owner whose
                    # metadata loads also change. The new data load must cover all lanes.
                    width = evidence["operations"]
                    wider = {2: "load16", 4: "i32Loads", 8: "i64Loads"}[width]
                    assert (before["load8"] - changed["load8"] ==
                            width * (changed[wider] - before[wider]) > 0), (name, opt, before, changed)
                elif rule in ("reuse-prefix", "reuse-prefix-test", "reuse-search-hit", "reuse-suffix"):
                    # On the eight-byte inputs the optimized equality
                    # loop can read entire words instead of single bytes.
                    def volume(row):
                        return row["load8"] + 2*row["load16"] + 4*row["i32Loads"] + 8*row["i64Loads"]
                    assert volume(changed) < volume(before), (name, opt, before, changed)
                elif rule not in CASES:
                    assert changed["load8"] < before["load8"], (name, opt, before, changed)
                assert any(changed[k] < before[k] for k in COUNTERS), (name, opt, before, changed)
                print(json.dumps(dict(name=name, rule=rule, opt=opt, before=before, after=changed)),
                      flush=True)


if __name__ == "__main__":
    main()
