"""Typed performance findings via the Linux wrapper. No benchmark thresholds."""
import ast
import json
import re
import os
import subprocess
import sys
from pathlib import Path
import tempfile
import unittest
from client import ROOT, TOOL
from test_lint import lint

sys.path.insert(0, str(ROOT))

COSTS = ROOT / "tests/performance/costs.goose"
CONTROLS = COSTS.with_name("controls.goose")
RULES = (["duplicate-scan"] * 3 +
         "repeat-trim loop-scan push-loop fill-loop copy-length concat-length append-concat split-first "
         "split-count word-count split-iteration word-iteration front-insertion front-removal prefix-search".split())

# Expected default edits per source file, also used by the executable checks.
EDITS = {
    "aliases": 4, "bounded": 5, "buffers": 1, "builders": 1, "costs": 4, "counted": 3,
    "disjoint": 4, "fields": 9, "intervals": 3, "owners": 6, "packed_fields": 3, "reserved": 8, "resets": 2,
    "cursor": 1, "headroom": 7, "heads": 7, "indexed_copy": 4, "slice_append": 3, "hoist": 8, "probes": 1, "queries": 8, "relations": 4,
    "right": 4, "searches": 12, "shifts": 7, "shrink": 5, "storage": 1, "store_calls": 3, "tails": 1,
    "branch_space": 4, "hash_window": 2, "masked_store": 3, "asserted": 4, "value_paths": 2,
    "saved_fill": 3, "forward_store": 3, "sparse_store": 3, "rebound_fields": 1,
    "tiled_store": 3, "returned_subview": 3, "strided_store": 3, "window_bounds": 2, "words": 6,
}


def span(source, location):
    starts = [0] + [m.end() for m in re.finditer(b"\n", source)]
    return tuple(starts[x["line"]] + x["character"] for x in (location["start"], location["end"]))


def edit(source, fixes):
    limit = len(source)
    for fix in reversed(fixes):
        start, end = span(source, fix["range"])
        assert 0 <= start < end <= limit
        replacement = fix["newText"].encode()
        assert source[start:end].count(b"\n") == replacement.count(b"\n")
        source = source[:start] + replacement + source[end:]
        limit = start
    return source


def simulated_build(value, data):
    from bench.verify_gain import Build, digest

    return Build(value, digest(b"wasm" + data), digest(b"elf" + data))


class Performance(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.entry = Path(d.name) / "main.goose"

    def rows(self, path, status, *args):
        rc, text, err = lint("--json", *args, path)
        self.assertEqual((rc, err), (status, ""), text)
        return json.loads(text)

    def test_catalogue(self):
        before = COSTS.read_bytes()
        rows = self.rows(COSTS, 1, "--advice")
        self.assertEqual([r["rule"] for r in rows], RULES)
        self.assertEqual(self.rows(COSTS, 1), rows[:4])
        self.assertEqual([r["severity"] for r in rows], ["warning"] * 4 + ["advice"] * 14)
        self.assertEqual([r["rule"] for r in rows if "fix" in r], RULES[:4])
        expected = ["find(s, t)", "rfind(s, t)", "position(s, q)", "trim_start(trim(s))", "find", "push",
                    "push", "copy", "concat", "concat", "split", "split", "words", "split", "words",
                    "insert_at", "remove_at", "find"]
        for r, token in zip(rows, expected):
            a, b = r["range"]["start"], r["range"]["end"]
            self.assertEqual(a["line"], b["line"])
            self.assertEqual(before.splitlines()[a["line"]][a["character"]:b["character"]], token.encode())
            self.assertEqual(str(COSTS), r["path"])
            self.assertGreater(len(r["message"]), 50)
        self.assertEqual(lint("--advice", "--json", COSTS), lint("--json", "--advice", COSTS))
        self.assertEqual(before, COSTS.read_bytes())

    def test_documented_coverage(self):
        warnings, advice, edited = set(), set(), set()
        forms = 0
        for path in sorted(COSTS.parent.glob("*.goose")):
            with self.subTest(path=path.name):
                status = int(path.stem in EDITS)
                rows = self.rows(path, status, "--advice")
                defaults = [r for r in rows if r["severity"] == "warning"]
                self.assertEqual(self.rows(path, status), defaults)
                self.assertEqual(sum("fix" in r for r in defaults), EDITS.get(path.stem, 0))
                if path.stem.endswith("controls"):
                    self.assertEqual(rows, [])
                    continue
                self.assertTrue(rows)
                lines = path.read_bytes().split(b"\n")
                for row in rows:
                    proof = row["evidence"]
                    self.assertTrue(proof["fact"].strip())
                    a, b = proof["range"]["start"], proof["range"]["end"]
                    self.assertEqual(a["line"], b["line"])
                    self.assertTrue(0 <= a["line"] < len(lines))
                    line = lines[a["line"]]
                    self.assertTrue(0 <= a["character"] < b["character"] <= len(line))
                    self.assertTrue(line[a["character"]:b["character"]].decode().strip())
                    self.assertIn(row["severity"], ("warning", "advice"))
                    self.assertTrue(row["message"].strip())
                    rule = row["rule"]
                    if row["severity"] == "advice":
                        self.assertNotIn("fix", row)
                        advice.add(rule)
                    else:
                        warnings.add(rule)
                        if "fix" in row:
                            edited.add(rule)
                            forms += 1
        self.assertEqual((len(warnings), len(advice), len(edited), forms), (30, 104, 30, sum(EDITS.values())))
        rc, text, err = lint("--list-rules", "--json")
        self.assertEqual((rc, err), (0, ""))
        catalogue = [r for r in json.loads(text) if r["category"] == "performance"]
        self.assertCountEqual([r["rule"] for r in catalogue if r["enabledByDefault"]], warnings)
        self.assertCountEqual([r["rule"] for r in catalogue if not r["enabledByDefault"]], advice)
        self.assertCountEqual([r["rule"] for r in catalogue if r["canFix"]], edited)
        self.assertFalse(warnings & advice)
        self.assertEqual(warnings, edited)
        guide = (ROOT / "PERFORMANCE.md").read_text()
        documented = re.findall(r"^\| `([a-z0-9-]+)` \|", guide, re.MULTILINE)
        self.assertCountEqual(documented, warnings | advice)
        # Compare actual dictionary keys, including duplicates, without importing
        # the differential runner or depending on any build tool being on PATH.
        tree = ast.parse(COSTS.with_name("differential.py").read_text())
        cases, = [node.value for node in tree.body if isinstance(node, ast.Assign)
                  and any(isinstance(t, ast.Name) and t.id == "CASES" for t in node.targets)]
        self.assertCountEqual([ast.literal_eval(k) for k in cases.keys], (warnings | advice) - edited)

    def test_related_tokens(self):
        # The same move may have different receivers, uses and input paths.
        # Verify the checked operand, not just the presence of a second range.
        def evidence(fixture, status, rule):
            path = COSTS.with_name(fixture + ".goose")
            data = path.read_bytes()
            for row in self.rows(path, status, "--advice", "--no-fixes"):
                if row["rule"] != rule:
                    continue
                fact = row["evidence"].copy()
                a, b = span(data, fact.pop("range"))
                start, _ = span(data, row["range"])
                yield data[a:b].decode(), a < start, fact

        saved, = evidence("passes", 0, "copy-length")
        self.assertEqual(saved, ("len", False, {"input": "a", "fact": "length of the materialized result"}))
        sort, = evidence("passes", 0, "repeat-sort")
        self.assertEqual(sort, ("sort", True, {"receiver": "a", "operations": 2, "elementBytes": 1,
                                             "fact": "previous call on the same sequence"}))
        fill, = evidence("passes", 0, "overwritten-fill")
        self.assertEqual(fill[:2], ("fill", False))
        bulk, = evidence("passes", 0, "bulk-push")
        self.assertNotIn("iterations", bulk[2])
        reserve, = evidence("storage", 1, "dictionary-reserve")
        self.assertEqual(reserve, ("32", True, {"receiver": "d", "input": "i", "iterations": 32,
                                              "fact": "consecutive loop index keys"}))
        lookup, = evidence("storage", 1, "dictionary-remove")
        self.assertEqual(lookup, ("contains", True, {"receiver": "d", "input": "v",
                                                    "fact": "membership check on the same key"}))
        copies = list(evidence("tails", 1, "resize-tail-copy"))
        self.assertEqual([(t, prev, f["receiver"], f["input"]) for t, prev, f in copies],
                         [("copy_from", False, "b.data", "src")])
        inner, = evidence("costs", 1, "repeat-trim")
        self.assertEqual(inner, ("trim", False, {
            "input": "s", "fact": "inner trim covers this boundary", "checkedPaths": 6,
            "metric": "whitespace bytes removed by the inner trim",
            "minimum": 0, "maximum": 3, "ceiling": 4,
        }))

    def test_gain_launcher_keeps_lint_nonexecuting(self):
        # Resolve all relative files in the caller's directory. This path
        # must fail before any compiler or benchmark can run.
        self.entry.write_text("fn main(){print(42);}")
        before = self.entry.read_bytes()
        help_text = subprocess.run([TOOL, "verify-gain", "--help"], cwd=self.entry.parent,
                                   capture_output=True, check=True)
        self.assertIn(b"EXECUTES", help_text.stdout)
        self.assertIn(b"verify-gain", subprocess.check_output([TOOL, "--help"]))
        self.assertFalse(help_text.stderr)
        self.assertEqual(lint("--verify-gain", self.entry)[0], 2)
        env = dict(os.environ, GOOSEW="/no-compiler", WTIME_AOT="/no-runtime")
        for extra, message in [([], b"at least one performance edit"),
                               (["--input", "missing"], b"regular file"),
                               (["--rounds", "31"], b"even and at least 32"),
                               (["--json"], b"not allowed")]:
            p = subprocess.run([TOOL, "verify-gain", self.entry.name, "--diff", *extra],
                               cwd=self.entry.parent, env=env, capture_output=True)
            self.assertEqual((p.returncode, p.stdout), (2, b""), p.stderr)
            self.assertIn(message, p.stderr)
            self.assertEqual(self.entry.read_bytes(), before)

    def test_gain_corrupt_cache_cannot_leak_into_patch(self):
        import shutil

        root = self.entry.parent
        for name in ("bin", "bench", "build", "tmp"):
            (root/name).mkdir()
        for name in ("bin/goose-tools", "bench/run.sh", "toolchain.sh"):
            shutil.copy(ROOT/name, root/name)
        (root/"build/goose-tools.elf").symlink_to(ROOT/"build/goose-tools.elf")
        for digest in re.findall("[0-9a-f]{64}", (root/"toolchain.sh").read_text()):
            (root/"build"/(digest + ".tar.gz")).write_bytes(b"bad archive")
        env = dict(os.environ, HOME=str(root), TMPDIR=str(root/"tmp"), GOOSEW="", WTIME_AOT="")
        p = subprocess.run([root/"bin/goose-tools", "verify-gain", self.entry, "--diff"],
                           cwd=root, env=env, capture_output=True)
        self.assertEqual((p.returncode, p.stdout), (2, b""), p.stderr)
        self.assertIn(b"sha256sum", p.stderr)
        self.assertEqual(list((root/"tmp").iterdir()), [])

    def test_gain_check_requires_both_metrics_and_orders(self):
        # Only deterministic synthetic samples belong in the unit suite.
        from performance.measure import gain_issues

        good = [(10, 9)] * 32
        tie = [(10, 10)] * 32
        half = [(10, 9), (10, 11)] * 16
        pauses = [(20, 1), (10, 11)] * 8 + [(10, 10), (10, 9)] * 8
        report = {"category":"cli", "rounds":32, "samples_ms":good, "cpu":{"samples_ms":good}}
        self.assertEqual(gain_issues(report), [])
        report["cpu"]["samples_ms"] = half
        self.assertEqual(gain_issues(report), [
            {"metric":"cpu", "order":"edited-first", "wins":0, "pairs":16}])
        report["samples_ms"] = pauses
        self.assertEqual(gain_issues(report), [
            {"metric":"elapsed", "order":"original-first", "wins":8, "pairs":16},
            {"metric":"elapsed", "order":"edited-first", "wins":8, "pairs":16},
            {"metric":"cpu", "order":"edited-first", "wins":0, "pairs":16}])
        report["cpu"]["samples_ms"] = tie
        self.assertEqual(len(gain_issues(report)), 4)
        for category in ("withheld", "manual"):
            self.assertIsNone(gain_issues({"category":category}))

    def test_gain_gate_by_order(self):
        from bench.verify_gain import consistent_gain

        # Exact boundary, net saving, order sensitivity and missing data.
        good = [(100, 98)] * 32
        cpu = [(100, 90)] * 24 + [(100, 100)] * 8
        report = dict(rounds=32, samples_ms=good, cpu=dict(samples_ms=cpu))
        self.assertTrue(all(g["passed"] for g in consistent_gain(report)))
        good[0] = (100, 175)
        cpu[1] = (100, 99)
        groups = consistent_gain(report)
        self.assertEqual([(g["metric"], g["order"], g["wins"]) for g in groups if not g["passed"]],
                         [("elapsed", "original-first", 15), ("cpu", "edited-first", 11)])
        for rows in (good[:-1], [(1, 0)] * 32, [(float("inf"), 1)] * 32):
            with self.assertRaises(ValueError):
                consistent_gain(dict(report, samples_ms=rows))

    def test_gate_p90_rejects_tail_regression(self):
        from bench.verify_gain import consistent_gain

        # Two slower pairs in one order raise its nearest-rank p90
        # despite 14/16 wins and a large positive net saving.
        for n in (32, 40, 42):
            for metric in ("elapsed", "cpu"):
                for offset in range(2):
                    cpu, wall = [(100, 60)]*n, [(100, 60)]*n
                    series = cpu if metric == "cpu" else wall
                    stats = dict(rounds=n, samples_ms=wall, cpu=dict(samples_ms=cpu))
                    for i in range(n//20):
                        series[offset+2*i] = (100, 101)
                    self.assertTrue(all(g["passed"] for g in consistent_gain(stats)))
                    series[offset+2*(n//20)] = (100, 101)
                    bad, = [g for g in consistent_gain(stats) if not g["passed"]]
                    self.assertEqual((bad["metric"], bad["order"], bad["p90_ms"]),
                                     (metric, ("original-first", "edited-first")[offset], [100, 101]))
                    self.assertLess(bad["total_percent"], -2)
                    self.assertGreaterEqual(4*bad["wins"], 3*bad["pairs"])

    def test_gate_rejects_a_gain_concentrated_in_one_half(self):
        from bench.verify_gain import consistent_gain

        for n in (32, 34, 38, 42):
            for metric in ("elapsed", "cpu"):
                for offset in (0, 1):
                    for later in (False, True):
                        cpu, wall = [(100, 60)]*n, [(100, 60)]*n
                        series = cpu if metric == "cpu" else wall
                        stats = dict(rounds=n, samples_ms=wall, cpu=dict(samples_ms=cpu))
                        sizes = (n//4, n//2-n//4)
                        pos = offset + 2*(sizes[0] if later else 0)
                        # Even a 2% saving on the weaker half is enough.
                        series[pos] = (100, 38*sizes[later]+60)
                        self.assertTrue(all(g["passed"] for g in consistent_gain(stats)))
                        # The overall rate, mean and p90 still pass. One
                        # half no longer meets the saving threshold.
                        series[pos] = (100, 40*sizes[later]+90)
                        g, = [q for q in consistent_gain(stats) if not q["passed"]]
                        self.assertEqual((g["metric"], g["order"]),
                                         (metric, ("original-first", "edited-first")[offset]))
                        self.assertLess(g["total_percent"], -2)
                        self.assertGreaterEqual(4*g["wins"], 3*g["pairs"])
                        self.assertLessEqual(g["p90_ms"][1], g["p90_ms"][0])
                        self.assertEqual(tuple(h["pairs"] for h in g["halves"]), sizes)
                        self.assertEqual([h["passed"] for h in g["halves"]], [later, not later])
                        self.assertGreater(g["halves"][later]["total_percent"], 0)

    def test_gate_rejects_identical_compiled_code_despite_fast_samples(self):
        from unittest.mock import patch
        from bench import verify_gain as gate

        original = COSTS.with_name("resets.goose").read_bytes()
        self.entry.write_bytes(original)

        def lower(src, data, opt, name, reference):
            path = src.with_name(name + ".elf")
            for kind in ("elf", "wasm"):
                # Only one artifact in one profile collapses. Compile
                # every other variant to distinguishable test bytes.
                payload = b"same" if opt == "-O2" and kind == stage else data
                path.with_suffix("." + kind).write_bytes(payload)
            return path

        def sample(pair, rounds, *, program, wanted):
            rows = [(100,50)] * rounds
            return dict(rounds=rounds, samples_ms=rows, cpu=dict(samples_ms=rows)), (b"ok",b"")

        for stage in ("elf", "wasm"):
            with patch.object(gate, "executable", side_effect=lower), \
                    patch.object(gate.measure, "collect", side_effect=sample), \
                    patch.object(gate, "checked_patch") as patcher:
                report, diff = gate.check(self.entry,32,True)
            patcher.assert_not_called()
            self.assertEqual((report["passed"], diff), (False, b""))
            for check in report["checks"]:
                same = check["profile"] == "-O2"
                self.assertEqual(check["identical"], [stage] if same else [])
                self.assertEqual(check["passed"], not same)
                self.assertTrue(all(g["passed"] for g in check["groups"]))
                self.assertEqual(check["before_"+stage] == check["after_"+stage], same)
        self.assertEqual(self.entry.read_bytes(), original)

    def test_gate_requires_real_file_and_matching_compilation(self):
        from unittest.mock import patch
        from bench import verify_gain as gate

        original = COSTS.read_bytes()
        self.entry.write_bytes(original)
        link = self.entry.with_name("link.goose")
        link.symlink_to(self.entry)
        with self.assertRaisesRegex(ValueError, "symlink"):
            gate.check(link, 32, True)
        read = gate.read_edits

        def changed(src):
            rows = read(src)
            if src != self.entry:
                rows[0]["rule"] = "changed"
            return rows

        with patch.object(gate, "read_edits", side_effect=changed), \
                patch.object(gate, "compile_wasm") as compile_wasm:
            with self.assertRaisesRegex(ValueError, "lint results differ"):
                gate.check(self.entry, 32, True)
            compile_wasm.assert_not_called()

        def lower(src, profile, wasm):
            self.assertEqual(src.read_bytes(), original)
            self.assertNotEqual(wasm.parent, self.entry.parent)
            wasm.write_bytes(b"caller" if src == self.entry else b"scratch")

        with patch.object(gate, "compile_wasm", side_effect=lower), \
                patch.object(gate.measure, "collect") as collect:
            with self.assertRaisesRegex(ValueError, "Wasm differs"):
                gate.check(self.entry, 32, True)
            collect.assert_not_called()
        self.assertEqual(self.entry.read_bytes(), original)

    def test_gate_compares_all_output_including_warmups(self):
        from unittest.mock import patch
        from bench import samples as measure

        for result in ((b"", b""), (b"x", b"error"), (b"different", b"")):
            with patch.object(measure, "child_ms", side_effect=[1, 2]):
                with self.assertRaises(ValueError):
                    measure.collect(["a", "b"], 32, wanted=(b"x", b""), program=lambda _: result)

    def test_gain_gate_keeps_inputs_separate(self):
        from unittest.mock import patch
        from bench import verify_gain as gate

        original = COSTS.with_name("resets.goose").read_bytes()
        self.entry.write_bytes(original)
        files = [self.entry.with_name(name) for name in ("early", "miss")]
        payloads = [b"a", b"b"*4096+b"\x00"]
        outputs = [(b"one", b""), (b"two", b"")]
        real = gate.command
        seen = []

        def command(args, directory, codes=(0,), *, data=None):
            if isinstance(args[0], tuple):
                seen.append((args[0], data))
                return outputs[payloads.index(data)]
            return real(args, directory, codes, data=data)

        def sample(pair, rounds, *, program, wanted):
            i = len(seen)//2 % 2
            self.assertEqual(wanted, outputs[i] if len(seen)>=4 else None)
            for executable in pair:
                self.assertEqual(program([executable]), outputs[i])
                self.assertEqual(seen[-1][1], payloads[i])
            if mutate and len(seen) == 2:
                files[-1].write_bytes(b"changed")
            cost = 101 if losing and len(seen)==20 else 90
            rows = [(100, cost)]*rounds
            return dict(rounds=rounds, samples_ms=rows, cpu=dict(samples_ms=rows)), outputs[i]

        for losing, mutate in [(False,False), (True,False), (False,True)]:
            for path, data in zip(files, payloads):
                path.write_bytes(data)
            seen.clear()
            with patch.object(gate, "command", side_effect=command), \
                    patch.object(gate, "prepare", side_effect=lambda src, data, opt, name, **kw: simulated_build((opt, name), data)), \
                    patch.object(gate.measure, "collect", side_effect=sample):
                if mutate:
                    with self.assertRaisesRegex(ValueError, "input changed"):
                        gate.check(self.entry,32,True,files)
                    continue
                report, diff = gate.check(self.entry,32,True,files)
            self.assertEqual([x["input"] for x in report["checks"]], [0,1]*10)
            self.assertEqual([x["bytes"] for x in report["inputs"]], [1,4097])
            self.assertEqual([x["stdout_sha256"] for x in report["inputs"]],
                             [gate.digest(x[0]) for x in outputs])
            self.assertEqual([x["sha256"] for x in report["inputs"]], [gate.digest(p) for p in payloads])
            self.assertEqual((report["passed"],bool(diff)), (not losing,not losing))
            self.assertEqual(self.entry.read_bytes(),original)
        with self.assertRaisesRegex(ValueError, "regular file"):
            gate.check(self.entry,32,True,[self.entry.parent])

    def test_gain_gate_checks_each_edit_and_patch(self):
        # Use the real linter and patch. Only the binaries and samples are synthetic.
        from unittest.mock import patch
        from bench import verify_gain as gate

        original = COSTS.with_name("resets.goose").read_bytes()
        self.entry.write_bytes(original)
        calls = []
        output = (b"checksum", b"")

        def sample(pair, rounds, *, wanted, program):
            self.assertEqual(wanted, output if calls else None)
            calls.append(pair)
            rows = [(100, 90)] * rounds
            cpu = [(100, 101)] * rounds if len(calls) == failing else rows
            return dict(rounds=rounds, samples_ms=rows, cpu=dict(samples_ms=cpu)), output

        for failing in (0, 1, 2, 3, 4, 5, 6, 8, 10):
            calls.clear()
            with patch.object(gate, "prepare", side_effect=lambda src, data, opt, name, **kw: simulated_build((opt, data), data)), \
                    patch.object(gate.measure, "collect", side_effect=sample):
                report, diff = gate.check(self.entry, 32, True)
            expected = [([], [0]), ([], [1]), ([], [0,1]), ([1], [0,1]), ([0], [0,1])]
            self.assertEqual([(x["baseline_edits"],x["edits"]) for x in report["checks"]], expected*2)
            self.assertEqual([a[0] for a, _ in calls], ["-O0"] * 5 + ["-O2"] * 5)
            self.assertEqual(len({b[1] for _, b in calls}), 3)
            for i,(before,after) in enumerate(calls):
                row = report["checks"][i]
                self.assertEqual(before[0],after[0])
                self.assertEqual(row["before"],gate.digest(before[1]))
                self.assertEqual(row["after"],gate.digest(after[1]))
                if i%5<3:
                    self.assertEqual(before[1],original)
                else:
                    self.assertEqual(before[1],calls[4-i%5][1][1])
                    self.assertEqual(after[1],calls[2][1][1])
            self.assertEqual((report["passed"], bool(diff)), (not failing, not failing))
            self.assertEqual(self.entry.read_bytes(), original)
        self.entry.write_text("fn main(){ print(1); }")
        with self.assertRaisesRegex(ValueError, "at least one performance edit"):
            gate.check(self.entry, 32, True)

    def test_gate_requires_each_edit_to_help_the_rest(self):
        # Both singles and the union beat the original. The union can still
        # be slower than the best subset. Use actual CLI edits and simulate
        # just the timings to make this ordering reproducible on any host.
        from unittest.mock import patch
        from bench import verify_gain as gate

        original = COSTS.with_name("resets.goose").read_bytes()
        self.entry.write_bytes(original)
        rows = gate.read_edits(self.entry)
        a,b = (r["fix"] for r in rows)
        cost = {original:100, edit(original,[a]):70, edit(original,[b]):85,
                edit(original,[a,b]):80}

        def sample(pair, rounds, *, wanted, program):
            a,b = (cost[v] for v in pair)
            timed = [(a,b)]*rounds
            return dict(rounds=rounds,samples_ms=timed,cpu=dict(samples_ms=timed)), (b"ok",b"")

        with patch.object(gate, "prepare", side_effect=lambda src,data,opt,name,**kw:simulated_build(data,data)), \
                patch.object(gate.measure, "collect", side_effect=sample):
            report, diff = gate.check(self.entry,32,True)
        self.assertFalse(report["passed"])
        self.assertEqual(diff,b"")
        self.assertEqual([x["baseline_edits"] for x in report["checks"] if not x["passed"]],
                         [[0],[0]])
        self.assertEqual(self.entry.read_bytes(),original)

    def test_gate_rejects_a_loss_only_in_a_partial_patch(self):
        from unittest.mock import patch
        from bench import verify_gain as gate

        original = COSTS.with_name("strided_store.goose").read_bytes()
        self.entry.write_bytes(original)
        changes = [r["fix"] for r in gate.read_edits(self.entry)]
        self.assertEqual(len(changes), 3)
        # 0 saves more alone than with 1. Adding 2 hides that loss from
        # all comparisons against the original and the complete patch.
        costs = [100, 70, 90, 75, 85, 55, 60, 30]
        times = {edit(original, [f for i,f in enumerate(changes) if mask & (1<<i)]):cost
                 for mask,cost in enumerate(costs)}

        def sample(pair, rounds, *, wanted, program):
            timed = [tuple(times[v] for v in pair)]*rounds
            return dict(rounds=rounds,samples_ms=timed,cpu=dict(samples_ms=timed)), (b"ok",b"")

        with patch.object(gate, "prepare", side_effect=lambda src,data,opt,name,**kw:simulated_build(data,data)) as build, \
                patch.object(gate.measure, "collect", side_effect=sample):
            report, diff = gate.check(self.entry,32,True)
        self.assertEqual((report["contexts"], report["passed"], diff), ("all",False,b""))
        self.assertEqual((len(report["checks"]), build.call_count), (26,16))
        self.assertEqual([(x["baseline_edits"],x["edits"]) for x in report["checks"] if not x["passed"]],
                         [([0],[0,1])]*2)
        self.assertEqual(self.entry.read_bytes(),original)

    def test_gate_contexts_apply_original_ranges(self):
        # Different replacement lengths change later offsets. Always build
        # each side from the same original UTF-8 bytes.
        from bench import verify_gain as gate

        original = COSTS.with_name("bounded.goose").read_bytes()
        self.entry.write_bytes(original)
        rows = gate.read_edits(self.entry)
        self.assertEqual(len(rows),5)
        for count,total in enumerate((1,5,13,33,11), 1):
            cases = list(gate.comparisons(original,rows[:count]))
            self.assertEqual(len(cases), total)
            for base,left,applied,right in cases:
                self.assertEqual(left,edit(original,[rows[i]["fix"] for i in base]))
                self.assertEqual(right,edit(original,[rows[i]["fix"] for i in applied]))
                if base:
                    self.assertEqual(len(set(applied)-set(base)),1)
                    self.assertTrue(set(base) < set(applied))
                    if count>4:
                        self.assertEqual(applied,list(range(count)))
                else:
                    self.assertIn(len(applied), (1,count))
            self.assertEqual(len({(left,right) for _,left,_,right in cases}),len(cases))

    def test_timing_inputs_match_the_cli(self):
        # Exercise the actual commands and byte ranges even on machines without
        # a compiler on PATH. The optional script times binaries separately.
        from performance.measure import CONTROLS, PAIRS, apply_edits

        rc, text, err = lint("--list-rules", "--json")
        self.assertEqual((rc, err), (0, ""))
        warnings = {r["rule"] for r in json.loads(text)
                    if r["category"] == "performance" and r["enabledByDefault"]}
        timed = set()
        for label, (source, old, new) in PAIRS.items():
            with self.subTest(workload=label):
                rule = label.partition("/")[0]
                self.assertEqual(source.count(old), 1)
                self.entry.write_text(source)
                if label in CONTROLS:
                    self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
                    self.entry.write_text(source.replace(old, new))
                    self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
                    continue
                row, = self.rows(self.entry, int(rule in warnings), "--advice")
                self.assertEqual(row["rule"], rule)
                expected = source.replace(old, new).encode()
                if rule in warnings:
                    self.assertEqual(edit(source.encode(), [row["fix"]]), expected)
                    self.assertEqual(apply_edits(source.encode(), [row["fix"]]), expected)
                    timed.add(rule)
                else:
                    self.assertNotIn("fix", row)
                self.entry.write_bytes(expected)
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
        self.assertEqual(timed, warnings)

    def test_fix_individually_and_together(self):
        rows = self.rows(COSTS, 1)
        fixes = [r["fix"] for r in rows if "fix" in r]
        self.assertEqual([f["newText"] for f in fixes], ["first", "last", "byte", "trim(s)"])
        for subset in [[fix] for fix in fixes] + [fixes]:
            self.entry.write_bytes(edit(COSTS.read_bytes(), subset))
            result = self.rows(self.entry, int(len(subset) < len(fixes)), "--advice")
            expected = [r["rule"] for r in rows if r["fix"] not in subset]
            self.assertEqual([r["rule"] for r in result], expected + RULES[4:])

    def test_close_controls(self):
        self.assertEqual(self.rows(CONTROLS, 0, "--advice"), [])

    def test_conditional_only(self):
        self.entry.write_text("import std; fn main() { print(words(\"one two\").len); }")
        self.assertEqual(self.rows(self.entry, 0), [])
        row, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(row["rule"], "word-count")
        self.assertNotIn("fix", row)
        self.assertIn("advice[word-count]", lint("--advice", self.entry)[1])

    def test_library_identity(self):
        std = ROOT / "build/stdlib/std.goose"
        self.entry.with_name("std.goose").write_bytes(b"// custom library\n" + std.read_bytes())
        rows = self.rows(COSTS, 0, "--advice", "--stdlib", self.entry.parent)
        self.assertEqual([r["rule"] for r in rows], ["push-loop", "fill-loop", "copy-length"])
        self.entry.write_text("fn words(x: i64) -> i64[2] { return [x,x]; } fn main() { print(words(3).len); }")
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_wide_byte_load(self):
        path = COSTS.with_name('words.goose')
        rows = self.rows(path, 1, '--advice')
        self.assertEqual([r['rule'] for r in rows], ['wide-byte-load'] * 6)
        self.assertEqual([r['evidence']['operations'] for r in rows], [2, 4, 8, 2, 4, 2])
        self.assertEqual(rows[0]['fix']['newText'], 'h[0] | ((h[1] as i64) << 8)')
        self.assertEqual(rows[1]['evidence']['input'], 'packet')
        self.assertEqual(rows[3]['fix']['newText'], 'b[0] | ((b[1] as u16) << 8)')
        for data in [path.read_bytes(), path.read_bytes().replace(b'\n', b'\r\n')]:
            self.entry.write_bytes(data)
            fixes = [r['fix'] for r in self.rows(self.entry, 1)]
            self.assertEqual(len(fixes), 6)
            changed = edit(data, fixes)
            self.assertEqual((changed.count(b'\r'), changed.count(b'\n')),
                             (data.count(b'\r'), data.count(b'\n')))
            self.entry.write_bytes(changed)
            self.assertEqual(self.rows(self.entry, 0, '--advice'), [])

    def test_wide_byte_after_store(self):
        from performance.measure import store_control

        def check(source, expected=0):
            self.entry.write_text(source)
            rows = self.rows(self.entry, int(bool(expected)), "--advice")
            self.assertEqual([r["rule"] for r in rows], ["wide-byte-load"] * expected, source)
            if expected:
                self.entry.write_bytes(edit(source.encode(), [r["fix"] for r in rows]))
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
            else:
                self.assertEqual(lint("--diff", self.entry), (0, "", ""))
                self.assertEqual(self.rows(self.entry, 0, "--no-fixes"), [])

        source, old, new = store_control()
        check(source)
        check(source.replace(old, new))
        for width in (2, 4, 8):
            ty = f"u{8 * width}"
            expr = "b[0]" + "".join(f" + ((b[{j}] as {ty}) << {8*j})" for j in range(1, width))
            word = (f"fn word(b: const u8[:]) -> {ty} {{ if b.len < {width} {{return 0;}}"
                    f" return {expr}; }}")
            main = ("fn main(){var data:u8[>..]=[]; data.resize(32,13);"
                    "var other:u8[>..]=[]; other.resize(32,13);"
                    f"var total:{ty}=0; for i in 12 {{ BODY }} print(total,other.len); }}")
            read = "total ^= word(data[i..]);"
            write = "data[i]=1; "
            for at in range(width + 1):
                with self.subTest(width=width, lane=at):
                    store = f"data[i+{at}]=1; "
                    # At width the previous iteration still overlaps.
                    check(word + main.replace("BODY", store + read))
            for body, expected in [
                (write + "print(word(data[i..]));", 0),
                (write + "let x=word(data[i..]); total ^= x;", 0),
                (write + read + read, 0),
                (read + write + read, 0),
                (f"data[{width+1}]=1; total ^= word(data[2..]);", 0),
                ("data[i+3]=1; total ^= word(data[i+2..]);", 0),
                ("data[1]=1; total ^= word(data[2..]);", 1),
                ("other[i]=1; " + read, 1),
                (read + write, 1),
                ("if false {" + write + read + "}" + read, 1),
            ]:
                with self.subTest(width=width, body=body):
                    check(word + main.replace("BODY", body), expected)

            # A caller found after visiting the reader must still veto it.
            late = "fn update(data:u8[>..]&){data[0]=1; print(word(data[..]));}"
            check(word + late + main.replace("BODY", "update(data); " + read))
            # Renaming the reader does not change the underlying storage.
            pair = word + word.replace("word", "safe")
            second = read.replace("word", "safe")
            check(pair + main.replace("BODY", write + read + second))
            check(pair + main.replace("BODY", write + read + second.replace("data", "other")), 1)
            local = "fn main(){var b:u8[16]=[1;16]; b[AT]=1; let x=" + expr + "; print(x);}"
            check(local.replace("AT", str(width - 1)))
            check(local.replace("AT", str(width)), 1)
            for guard in (f"if b.len >= {width} {{ READ }}", f"if b.len < {width} {{return;}} READ"):
                read = guard.replace("READ", f"let x={expr}; print(x);")
                owned = "fn main(){var b:u8[>..]=[]; b.resize(16,13); b[AT]=1; " + read + "}"
                check(owned.replace("AT", "0"))
                check(owned.replace("AT", str(width)), 1)

    def test_wide_byte_guard_invalidation(self):
        # The left clause of OR can be false and a later call can still
        # empty the buffer, even if the whole condition is false.
        for guard in ['if a.len < 2 || clear_it(a) { return; }',
                      'if a.len < 2 && ok { return; }',
                      'if a.len < 2 { print("short"); }',
                      'if a.len < 2 { return; } a.clear();',
                      'if a.len <= 0 { return; }']:
            self.entry.write_text('fn clear_it(a:u8[>..]&)->bool {a.clear();return false;} '
                                  'fn test(a:u8[>..]&,ok:bool){' + guard +
                                  ' let size=a[0]+(a[1] as i64)*256; print(size);} '
                                  'fn main(){var a:u8[>..]=[1,2];test(a,false);}')
            self.assertEqual(self.rows(self.entry, 0, '--advice'), [], guard)

    def test_skip_unsafe_edits(self):
        for second in ["find(t,s)", "rfind(s,t)", "find(s, /* keep */ t)", "find(s, t[..])",
                       "find(s, ping(t))", "find(s,t); print(1)"]:
            body = f"let a = find(s,t); let b = {second};"
            if second.endswith("print(1)"):
                body = "let a = find(s,t); print(1); let b = find(s,t);"
            self.entry.write_text("import std; fn ping(s: const u8[:]) -> const u8[:] { print(s); return s; } "
                                  "fn f(s: const u8[:], t: const u8[:]) { " + body +
                                  ' print(a,b); } fn main() { f("a","b"); }')
            self.assertEqual(self.rows(self.entry, 0, "--advice"), [], second)

    def test_source_as_data_veto(self):
        # The checked program can observe the exact source bytes. The old
        # replacement compiled but changed the printed length of CODE.
        pair = ('fn pair(s: const u8[:], t: const u8[:]) { '
                'let a=find(s,t); let b=find(s,t); print(a,b); }\n')
        main = 'fn main(){pair("abc","bc"); print(CODE.len);}\n'
        self.entry.write_text('import std; const CODE=embed_file("main.goose");\n' + pair + main)
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
        helper = self.entry.with_name('helper.goose')
        helper.write_text('import std;\n' + pair)
        self.entry.write_text('import helper; const NAME="./helper.goose"; const CODE=embed_file(NAME);\n' + main)
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
        # A veto applies to the observed file, not to independent fixes
        # in another import with equally long source and identical queries.
        second = helper.with_name('second.goose')
        second.write_text('import std;\n' + pair.replace("fn pair(", "fn some("))
        self.entry.write_text('import helper; import second; const CODE=embed_file("helper.goose");\n' +
                              main.replace('pair("abc","bc");', 'pair("abc","bc");some("abc","bc");'))
        row, = self.rows(self.entry, 1)
        self.assertEqual(row['path'], str(second))
        self.assertEqual(row["fix"]["newText"], "a")
        helper.with_name('text.bin').write_bytes(b"an unrelated resource")
        self.entry.write_text('import helper; const CODE=embed_file("text.bin");\n' + main)
        row, = self.rows(self.entry, 1)
        self.assertEqual(row['fix']['newText'], 'a')

    def test_nested_positions(self):
        for body in [
            'if yes { for i in n { print(words(s).len); } }',
            'if yes { print(n); } else { print(words(s).len); }',
            'match n { 1 => print(words(s).len), _ => print(n) };',
            'while yes { print(words(s).len); break; }',
            'loop { print(words(s).len); break; }',
            'let k = if yes { words(s).len } else { n }; print(k);',
            'var k = n; k = 1 + words(s).len; print(k);',
            'if yes && words(s).len > n { print(s); }',
            'if words(s).len > n { print(s); }',
            'for i in 1 { print(words(s).len); }',
            'print(words(s).len);',
        ]:
            with self.subTest(body=body):
                self.entry.write_text('import std; fn f(s: const u8[:], yes: bool, n: i64) { ' + body +
                                      ' } fn main() { f("ab",true,1); f("cd",false,2); }')
                row, = self.rows(self.entry, 0, "--advice")
                self.assertEqual(row["rule"], "word-count")
                self.assertEqual(row["range"]["start"]["character"], self.entry.read_text().index("words"))

    def test_capacity_comparisons(self):
        # Exhaust the two independent lengths. A branch remains interesting
        # if *any* possible pair reaches it, including an empty buffer.
        import operator
        from itertools import product
        operators = [("<", operator.lt), ("<=", operator.le), (">", operator.gt),
                     (">=", operator.ge), ("==", operator.eq), ("!=", operator.ne)]
        for capacity in (0, 1, 4):
            with self.subTest(capacity=capacity):
                source = ["import std;",
                          f"fn f(a:u8[..{capacity}]&, b:u8[..{capacity}]&, s:const u8[:]) {{"]
                expected = []
                limits = range(capacity + 1)
                models = [{
                    "a.len": a, "a.len - 1": a - 1, "b.len": b, "b.len - 1": b - 1,
                    "a.len + 1": a + 1, "1 + b.len": b + 1, "a.len - (-1)": a + 1, "a.len + (-1)": a - 1,
                    "-1": -1, "0": 0, f"({capacity} + 0)": capacity, f"({capacity} + 1)": capacity + 1,
                } for a, b in product(limits, repeat=2)]
                for (token, relation), left, right in product(operators, models[0], models[0]):
                    if ".len" not in left and ".len" not in right:
                        continue
                    source.append(f"if {left} {token} {right} {{")
                    possible = {relation(m[left], m[right]) for m in models}
                    for arm in (True, False):
                        if arm in possible:
                            expected.append(len(source))
                        source.extend(["print(words(s).len);", "} else {" if arm else "}"])
                source.extend(["}", f'fn main() {{var a:u8[..{capacity}] = []; var b:u8[..{capacity}] = [];'
                               'f(a,b,"one two");}'])
                self.entry.write_text("\n".join(source))
                rows = self.rows(self.entry, 0, "--performance-only", "--advice")
                self.assertEqual([(r["rule"], r["range"]["start"]["line"]) for r in rows],
                                 [("word-count", line) for line in expected])

    def test_capacity_visits(self):
        # The scan can run even on a single visit. Repeated front insertion
        # requires at least two. A same-typed sibling can have another length.
        for capacity in (0, 1, 2, 8):
            with self.subTest(capacity=capacity):
                source = ["import std;",
                          f"fn f(a:u8[..{capacity}]&, b:u8[..{capacity}]&, s:const u8[:], buf:u8[>..]&) {{"]
                expected = []
                for expr, maximum in [
                    ("a", capacity), ("a.len", capacity), ("0..a.len", capacity),
                    ("a.len-1", capacity - 1), ("1..a.len", capacity - 1),
                    ("0..a.len-1", capacity - 1), ("a.len-1..a.len", 1),
                    ("a.len..a.len", 0), ("a.len..b.len", capacity),
                    ("a.len..0", 0), ("a.len..1", 1), ("-1..a.len", capacity + 1),
                    ("a.len-9223372036854775807", 0), ("a.len-(-1)", capacity + 1),
                    ("a.len+1..a.len", 0), ("0..a.len+1", capacity + 1),
                    ("(-1)+a.len", capacity - 1), ("1+a.len", capacity + 1),
                ]:
                    if maximum > 0:
                        expected.append(("word-count", len(source)))
                    if maximum > 1:
                        expected.append(("front-insertion", len(source)))
                    source.append(f"for i in {expr} {{print(words(s).len); insert_at(buf,0,'x');}}")
                source.extend(["}", f'fn main() {{var a:u8[..{capacity}] = []; var b:u8[..{capacity}] = [];'
                               'var buf:u8[>..] = []; f(a,b,"one two",buf);}'])
                self.entry.write_text("\n".join(source))
                rows = self.rows(self.entry, 0, "--performance-only", "--advice")
                self.assertEqual([(r["rule"], r["range"]["start"]["line"]) for r in rows], expected)

    def test_capacity_does_not_remove_evaluation(self):
        # The first call is evaluated even though its result cannot exceed
        # capacity. The second call is on the skipped side of a short circuit.
        self.entry.write_text(
            'import std;\n'
            'fn first(s:const u8[:]) -> u8[..1] {print(words(s).len); return [1];}\n'
            'fn second(s:const u8[:]) -> bool {print(words(s).len); return true;}\n'
            'fn run(a:u8[..1]&, s:const u8[:]) {\n'
            'if first(s).len > 1 {print(words(s).len);}\n'
            'if a.len > 1 && second(s) {print(words(s).len);}\n'
            'if a.len + 9223372036854775807 < 0 {print(words(s).len);}\n'
            'if a.len - (-9223372036854775807 - 1) < 0 {print(words(s).len);}\n'
            'if a.len <= 1 {return;} print(words(s).len);\n'
            '}\nfn main(){var a:u8[..1] = [];run(a,"abc def");}\n')
        rows = self.rows(self.entry, 0, "--performance-only", "--advice")
        self.assertEqual([(r["rule"], r["range"]["start"]["line"]) for r in rows],
                         [("word-count", 1), ("word-count", 6), ("word-count", 7)])

    def test_nested_capacity_logic(self):
        # Independent owners admit all four pairs of zero and one. For each
        # condition keep precisely the arms reached by at least one pair.
        from itertools import product

        def facts(owner):
            return [(f"({owner}.len > 1)", (False, False)),
                    (f"({owner}.len <= 1)", (True, True)),
                    (f"({owner}.len == 1)", (False, True))]

        cases = [
            ("!({a} && {b})", lambda x, y: not (x and y)),
            ("!({a} || {b})", lambda x, y: not (x or y)),
            ("!{a} && !{b}", lambda x, y: not x and not y),
            ("!{a} || !{b}", lambda x, y: not x or not y),
            ("{a} == {b}", lambda x, y: x == y),
            ("{a} != {b}", lambda x, y: x != y),
            ("!({a} != !{b})", lambda x, y: x != y),
            ("({a} && {b}) == false", lambda x, y: not (x and y)),
            ("({a} || {b}) != true", lambda x, y: not (x or y)),
        ]
        lines = ["import std;", "fn f(a:u8[..1]&, b:u8[..1]&, s:const u8[:]) {"]
        expected = []
        for (expr, fn), (a, xs), (b, ys) in product(cases, facts("a"), facts("b")):
            lines.append("if " + expr.format(a=a, b=b) + " {")
            possible = {fn(x, y) for x, y in product(xs, ys)}
            for arm in (True, False):
                if arm in possible:
                    expected.append(("word-count", len(lines)))
                lines.extend(["print(words(s).len);", "} else {" if arm else "}"])
        lines.extend(["}", 'fn main(){var a:u8[..1] = []; var b:u8[..1] = [1]; f(a,b,"one two");}'])
        self.entry.write_text("\n".join(lines))
        rows = self.rows(self.entry, 0, "--performance-only", "--advice")
        self.assertEqual([(r["rule"], r["range"]["start"]["line"]) for r in rows], expected)

    def test_nested_logic_preserves_condition_work(self):
        self.entry.write_text(
            'import std;\n'
            'fn f(a:u8[..1]&, s:const u8[:], x:bool, n:i64, buf:u8[>..]&) {\n'
            'if (words(s).len > n && a.len > 1) && x { buf.resize(0); }\n'
            'if !(a.len <= 1) && words(s).len > n { buf.resize(0); }\n'
            'if !(a.len > 1) || words(s).len > n { buf.resize(0); }\n'
            'if !(a.len <= 1) == (words(s).len > n) { buf.resize(0); }\n'
            'while (a.len > 1 || a.len < 0) && x { buf.resize(0); }\n'
            'if !(a.len > 1 && x) { return; } buf.resize(0);\n'
            '}\nfn main(){var a:u8[..1] = []; var b:u8[>..] = []; f(a,"one two",true,1,b);}')
        rows = self.rows(self.entry, 0, "--performance-only", "--advice", "--explain-skipped")
        self.assertEqual([(r["rule"], r["range"]["start"]["line"]) for r in rows],
                         [("word-count", 2), ("resize-zero", 4), ("word-count", 5), ("resize-zero", 5)])
        self.assertTrue(all("fix" not in r for r in rows))
        self.assertEqual(self.rows(self.entry, 0, "--performance-only"), [])

    def test_limited_copy_bounds(self):
        for kind, size, start, offered in [
            ("u8", 1, 1, False), ("u8", 10, 9, False), ("u8", 32, 32, False),
            ("u8", 32, 33, False), ("u8", 32, 17, False), ("u8", 32, 16, False),
            ("i64", 32, 31, False), ("i64", 32, 30, False),
            ("u8", 80, 16, True), ("i64", 94, 30, True),
        ]:
            with self.subTest(kind=kind, size=size, start=start):
                ty = f"{kind}[..{size}]"
                self.entry.write_text(f'fn shift(a:{ty}&){{for i in {start}..a.len {{a[i-1]=a[i];}}}}'
                                      f'fn main(){{var a:{ty} = [];a.resize({size}, 1);shift(a);}}')
                rows = self.rows(self.entry, int(offered), "--advice", "--performance-only")
                self.assertEqual([r["rule"] for r in rows], ["shift-left"] * offered)
                if offered:
                    self.entry.write_bytes(edit(self.entry.read_bytes(), [rows[0]["fix"]]))
                    self.assertEqual(self.rows(self.entry, 0, "--advice", "--performance-only"), [])

    def test_dead_control_flow(self):
        for body in [
            'if false { SITE }', 'if true { print(n); } else { SITE }',
            'if !true { SITE }', 'if OFF { SITE }', 'let off = false; if off { SITE }',
            'if 2 * 3 > 9 { SITE }', 'if yes && false { SITE }',
            'if false && words(s).len > n { print(s); }',
            'if true || words(s).len > n { print(s); }',
            'if true { return; } SITE',
            'while false { SITE }', 'for i in 0 { SITE }', 'for i in (4 - 4) { SITE }',
            'for i in -1 { SITE }', 'for i in -2..-3 { SITE }', 'for i in 1..1 { SITE }', 'for i in n..n { SITE }', 'for x in "" { SITE }',
            'match 3 { 0 => print(words(s).len), _ => print(n) };',
        ]:
            with self.subTest(body=body):
                self.entry.write_text('import std; const OFF = false; fn f(s: const u8[:], yes: bool, n: i64) { ' +
                                      body.replace("SITE", "print(words(s).len);") +
                                      ' } fn main() { f("ab",true,1); }')
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_live_callees(self):
        head = ('import std; struct Box { n: i64, } '
                'fn work(s: const u8[:]) -> i64 { return words(s).len; } '
                'fn pair(s: const u8[:]) -> i64, i64 { return work(s), 1; } '
                'fn run() -> i64 { return work("hello"); } fn main() { ')
        for body in [
            'if false { print(run()); }', 'for i in 0 { print(run()); }',
            'if false && run() > 0 { print(1); }', 'if true { return; } print(run());',
            'if false { let a, b = pair("x"); print(a,b); }',
        ]:
            with self.subTest(body=body):
                self.entry.write_text(head + body + ' }')
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
        for body in [
            'if false { print(run()); } print(run(),run());',
            'let a, b = pair("x"); print(a,b);', 'let a, b = 1, run(); print(a,b);',
            'let b = Box { n: run() }; print(b.n);', 'defer { print(run()); }',
            'let a: i64 = pair("x"); print(a);',
        ]:
            with self.subTest(body=body):
                self.entry.write_text(head + body + ' }')
                row, = self.rows(self.entry, 0, "--advice")
                self.assertEqual(row["rule"], "word-count")

    def test_nested_fix_stays_local(self):
        self.entry.write_text('import std; fn f(s: const u8[:], t: const u8[:], n: i64) { '
                              'for i in n { if i != 0 { let x = find(s,t); let y = find(s,t); print(x,y); } } '
                              '} fn main() { f("abc","c",2); }')
        row, = self.rows(self.entry, 1)
        self.assertEqual(row["rule"], "duplicate-scan")
        self.assertEqual(row["fix"]["newText"], "x")
        self.entry.write_bytes(edit(self.entry.read_bytes(), [row["fix"]]))
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def catalogue(self, name, expected):
        path = COSTS.with_name(name + ".goose")
        before = path.read_bytes()
        status = int(any(len(item) == 3 for item in expected))
        rows = self.rows(path, status, "--advice")
        self.assertEqual(self.rows(path, status), [r for r in rows if r["severity"] == "warning"])
        self.assertEqual([r["rule"] for r in rows], [item[0] for item in expected])
        for r, (rule, token, *fix) in zip(rows, expected):
            self.assertEqual(r["severity"], "warning" if fix else "advice")
            if fix:
                self.assertEqual(r["fix"], {"range": r["range"], "newText": fix[0]})
            else:
                self.assertNotIn("fix", r)
            self.assertGreater(len(r["message"]), 55, rule)
            self.assertEqual(r["path"], str(path))
            start, end = span(before, r["range"])
            self.assertEqual(before[start:end], token.encode(), rule)
        self.assertEqual(self.rows(path, status, "--advice"), rows)
        self.assertEqual(path.read_bytes(), before)
        self.assertEqual(self.rows(COSTS.with_name(name + "_controls.goose"), 0, "--advice"), [])

    def test_builders(self):
        self.catalogue("builders", [
            ("fill-loop", "push"), ("indexed-append", "push"), ("indexed-append", "push"),
            ("byte-pushes", "push"), ("literal-appends", "append"), ("contiguous-appends", "append"),
            ("pop-loop", "pop"),
            ("drain-loop", "while b.output.len > 0 {\n        b.output.pop();\n    }",
             "if b.output.len > 0 {\n        b.output.clear();\n    }"),
            ("front-insertion", "insert_at"), ("front-removal", "remove_at"),
        ])

    def test_materials(self):
        self.catalogue("materials", [
            ("append-copy", "copy"), ("copy-index", "copy"), ("copy-search", "copy"),
            ("copy-iteration", "copy"), ("word-first", "words"), ("filter-count", "filter"),
            ("count-existence", "count"), ("filter-iteration", "filter"), ("filter-first", "filter"),
            ("nested-concat", "concat"), ("concat-index", "concat"), ("concat-iteration", "concat"),
            ("concat-reduction", "concat"), ("copy-reduction", "copy"), ("append-str", "str"),
            ("print-str", "str"), ("nested-format", "str"), ("copy-slice-length", "copy"),
            ("count-all", "count"), ("filter-reduction", "filter"), ("concat-search", "concat"),
            ("print-copy", "copy"), ("print-concat", "concat"), ("append-filter", "filter"),
        ])

    def test_storage(self):
        self.catalogue("storage", [
            ("dictionary-reserve", "insert"), ("dictionary-get", "get"),
            ("remove-once", "if d.contains(n) {\n        d.remove(n);\n    }", "{\n        d.remove(n);\n    }"),
            ("dictionary-insert-missing", "insert"),
            ("dictionary-replace", "insert"), ("dictionary-remove", "remove"), ("dictionary-upsert", "contains"),
            ("dictionary-insert-missing", "insert"), ("dictionary-get", "get"),
            ("resize-copy", "resize"), ("resize-fill", "resize"),
        ])

    def test_dictionary_single_probe_scope_and_call(self):
        for phrase, change in [
            ("if d.contains(n) { d.remove(n); }", "d.remove(n);"),
            ("if d.contains(n) { let _o = d.remove(n); }", "d.remove(n);"),
            ("if d.contains(n) { /* saved */ d.remove(n); }", "{ /* saved */ d.remove(n); }"),
            ("if n>1 {print(n);} else if d.contains(n) { d.remove(n); }", "{ d.remove(n); }"),
        ]:
            with self.subTest(phrase=phrase):
                self.entry.write_text("import std; import dictionary; fn f(n:i64) { "
                                      "var d=dictionary<i64,i64>{}; d.insert(n,2); "
                                      + phrase + " print(d.count);} fn main(){f(1); f(0);}")
                row, = self.rows(self.entry, 1, "--advice")
                self.assertEqual((row["rule"], row["fix"]["newText"]), ("remove-once", change))
                self.entry.write_bytes(edit(self.entry.read_bytes(), [row["fix"]]))
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_dictionary_single_probe_limits(self):
        for phrase in [
            "if d.contains(n) { d.remove(n); } else { print(7); }",
            "if d.contains(n) { let ok=d.remove(n); print(ok); }",
            "if d.contains(n) { d.remove(m); }",
            "if d.contains(n) { b.remove(n); }",
            "if d.contains(n) && ready() { d.remove(n); }",
            "if ready() && d.contains(n) { d.remove(n); }",
            "if d.contains(n) { print(1); d.remove(n); }",
            "if d.contains(next()) { d.remove(next()); }",
            "if d.contains(/* why */ n) { d.remove(n); }",
            "if d.contains(n) { var ok=d.remove(n); print(ok); }",
            "if d.contains(n) { d.remove(n); print(7); }",
        ]:
            with self.subTest(phrase=phrase):
                self.entry.write_text("import std; import dictionary; fn ready()->bool {print(7);return true;} "
                                      "fn next()->i64 {print(0);return 1;} fn f(n:i64,m:i64) { "
                                      "var d=dictionary<i64,i64>{};var b=dictionary<i64,i64>{}; d.insert(n,2); "
                                      + phrase + " print(d.count);} fn main(){f(1,2);}")
                self.assertEqual(self.rows(self.entry, 0), [])
                self.assertTrue(all("fix" not in r for r in self.rows(self.entry, 0, "--advice")))

    def test_trim_edit_limits(self):
        for outer in ("trim", "trim_start", "trim_end"):
            for inner in ("trim", "trim_start", "trim_end"):
                with self.subTest(inner=inner, outer=outer):
                    prefix = "import std; fn f(s:const u8[:]) {print("
                    suffix = ');} fn main(){f(" a ");}'
                    self.entry.write_text(f"{prefix}{outer}({inner}(s)){suffix}")
                    if inner == outer or inner == "trim":
                        row, = self.rows(self.entry, 1)
                        self.assertEqual(row["fix"]["newText"], inner + "(s)")
                        self.entry.write_text(f"{prefix}{outer}(/* keep */ {inner}(s)){suffix}")
                        row, = self.rows(self.entry, 1)
                        self.assertNotIn("fix", row)
                    else:
                        self.assertEqual(self.rows(self.entry, 0), [])

    def test_dictionary_probes(self):
        self.catalogue("probes", [
            ("remove-loop", "while d.contains(key) {\n        d.remove(key);",
             "loop {\n        if !d.remove(key) { break; }"),
            ("dictionary-seen", "insert"), ("dictionary-helper", "lookup"),
            ("dictionary-accumulate", "insert"),
        ])
        for step in ("+=", "-="):
            self.entry.write_text("import std; import dictionary; fn main(){ "
                                  "var d=dictionary<i64,i64>{};for i in 12 {d.insert(i,2*i);} var k=6; "
                                  "while d.contains(k){ /* keep */ d.remove(k); k" + step + "1; }print(k);}")
            row, = self.rows(self.entry, 1, "--advice")
            self.assertEqual(row["rule"], "remove-loop")
            self.assertIn("/* keep */", row["fix"]["newText"])
            self.entry.write_bytes(edit(self.entry.read_bytes(), [row["fix"]]))
            self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_dictionary_guards(self):
        for condition, expected in [
            ("n>0 && !d.contains(n)", ["dictionary-insert-missing"]),
            ("n>0 && d.contains(n)", ["dictionary-replace"]),
            ("n>0 || !d.contains(n)", []),
            ("!d.contains(n) && n>0", []),
            ("false && d.contains(n)", []),
        ]:
            with self.subTest(condition=condition):
                self.entry.write_text("import std; import dictionary; fn f(n:i64){ "
                                      "var d=dictionary<i64,i64>{}; d.insert(1,1); "
                                      "if " + condition + " {d.insert(n,3);} } fn main(){f(2);}")
                rows = self.rows(self.entry, 0, "--advice")
                self.assertEqual([r["rule"] for r in rows], expected)

    def test_dictionary_contract(self):
        std = ROOT / "build/stdlib"
        for changed in ("dictionary.goose", "std.goose"):
            for name in ("dictionary.goose", "std.goose"):
                prefix = b"// local changes\n" if name == changed else b""
                self.entry.with_name(name).write_bytes(prefix + (std / name).read_bytes())
            rows = self.rows(COSTS.with_name("storage.goose"), 0, "--advice", "--stdlib", self.entry.parent)
            self.assertEqual([r["rule"] for r in rows], ["resize-copy", "resize-fill"])

    def test_query_edits(self):
        path = COSTS.with_name("queries.goose")
        before = path.read_bytes()
        rows = self.rows(path, 1)
        self.assertEqual([r["rule"] for r in rows], [
            "duplicate-boundary", "duplicate-boundary", "duplicate-reduction",
            "duplicate-reduction", "duplicate-reduction", "duplicate-hash",
            "duplicate-comparison", "duplicate-membership",
        ])
        self.assertEqual([r["rule"] for r in self.rows(path, 1, "--advice")[len(rows):]],
                         ["loop-hash", "loop-reduction", "first-byte-search"])
        calls = ["starts_with(s, t)", "ends_with(s, t)", "sum(s)", "min(s)", "max(s)",
                 "hash(s)", "compare(s, t)", "contains(s, q)"]
        fixes = []
        for r, text, binding in zip(rows, calls, "acegikmx"):
            fix = r["fix"]
            self.assertEqual((r["severity"], r["range"], fix["newText"]), ("warning", fix["range"], binding))
            a, b = fix["range"]["start"], fix["range"]["end"]
            self.assertEqual(a["line"], b["line"])
            actual = before.splitlines()[a["line"]][a["character"]:b["character"]]
            self.assertEqual(actual, text.encode())
            fixes.append(fix)
        for subset in [[f] for f in fixes] + [fixes]:
            self.entry.write_bytes(edit(before, subset))
            after = self.rows(self.entry, int(len(subset) < len(rows)))
            self.assertEqual(len(after), len(rows) - len(subset))
        self.assertEqual(path.read_bytes(), before)
        self.assertEqual(self.rows(COSTS.with_name("queries_controls.goose"), 0, "--advice"), [])

    def test_query_rejections(self):
        for body in [
            "let a = hash(s); let b = hash(/* preserve */ s);",
            "let a = hash(s); let b = hash(\ns);",
            "let a = hash(s); let b = hash(s[..]);",
            "var a = hash(s); let b = hash(s);",
            "let a = hash(s); var b = hash(s);",
            "let a = hash(s); let b: u64 = hash(s);",
            "let a = min(s) { a, b => a < b }; let b = min(s) { a, b => a < b };",
            "let a = max(s) { a, b => a < b }; let b = max(s) { a, b => a < b };",
            "let a = min(n,n); let b = min(n,n);",
            "let a = hash(n); let b = hash(n);",
        ]:
            with self.subTest(body=body):
                self.entry.write_text('import std; fn f(s: const u8[:], n: i64) { ' + body +
                                      ' print(a,b); } fn main() { f("ab",3); }')
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_passes_and_single_use_temporaries(self):
        self.catalogue("passes", [
            ("repeat-sort", "sort"), ("double-reverse", "reverse"), ("repeat-case", "to_upper"),
            ("repeat-case", "to_lower"), ("overwritten-fill", "fill"), ("repeat-dedup", "dedup"),
            ("bulk-push", "push_n"), ("repeat-heap", "make_heap"), ("heap-extremum", "make_heap"),
            ("sort-extremum", "sort"), ("sort-extremum", "stable_sort"), ("word-count", "words"),
            ("copy-length", "copy"), ("append-concat", "concat"),
        ])

    def test_pack_input_must_be_invariant(self):
        for value in ("outer", "inner", "ordinal"):
            with self.subTest(value=value):
                self.entry.write_text("fn main(){var x: u8[>..] = []; for outer in 10 { "
                                      "for inner,ordinal in 4 { x.push((" + value +
                                      " >> (8 * inner)) as! u8); } } print(x); }")
                rows = self.rows(self.entry, 0, "--advice")
                self.assertEqual([r["rule"] for r in rows], ["packed-bytes"] if value == "outer" else [])

    def test_encoding_loops(self):
        self.catalogue("encoding_loops", [("packed-bytes", "push")] * 3 +
                       [("indexed-conversion", "push")] * 4)
        self.entry.write_text("fn main(){var out: u16[>..] = []; let s = \"an ordinary string\"; "
                              "for i in s.len { out.push(s[i] as u16); } print(out); }")
        rows = self.rows(self.entry, 1, "--advice")
        self.assertEqual([r["rule"] for r in rows], ["indexed-conversion", "redundant-cast"])
        self.assertEqual(self.rows(self.entry, 0, "--performance-only", "--advice"), rows[:1])

    def test_shrink_read_must_still_prove_the_lower_bound(self):
        for body in [
            "let x=a[0]; a.resize(a.len-2); print(x);",
            "a[0]=1; a.resize(a.len-2);",
            "a[a.len-1]=1; a.resize(a.len-2);",
            "a[0]=other(b); a.resize(a.len-1);",
            "let x=a[0]; b[x]=1; a.resize(a.len-2);",
            "let x=a[0]; b[other(a)]=x; a.resize(a.len-1);",
            "let x=a[0]; b[x]=other(a); a.resize(a.len-1);",
            "let x=b[0]; b[x]=1; a.resize(a.len-1);",
            "let x=a[0]; b[x]+=1; a.resize(a.len-1);",
            "let x=a[0]; a.clear(); b[x]=1; a.resize(a.len-1);",
            "let x=a[a.len-1]; a.resize(a.len-2); print(x);",
            "let x=b[b.len-1]; a.resize(a.len-1); print(x);",
            "let x=a[b.len-1]; a.resize(a.len-1); print(x);",
            "let x=a[a.len-1]; a.pop(); a.resize(a.len-1); print(x);",
            "let x=a[a.len-1]; ready(a); a.resize(a.len-1); print(x);",
            "if a[a.len-1]==0 && ready(a) {a.resize(a.len-1);}",
            "if a[a.len-1]==0 || ready(a) {a.resize(a.len-1);}",
            "if a[a.len-1]==0 {a.resize(a.len-2);}",
            "if a[a.len-1]==other(a) {a.resize(a.len-1);}",
            "if a.len>0 && a[a.len-1]==0 {a.resize(a.len-2);}",
        ]:
            with self.subTest(body=body):
                self.entry.write_text("fn ready(a:i64[>..]&) -> bool {a.clear();return true;} "
                                      "fn other(a:i64[>..]&) -> i64 {a.clear();return 5;} "
                                      "fn main(){var a:i64[>..] = [];var b:i64[>..] = []; "
                                      "a.resize(4,0); b.resize(4,0); " + body + "}")
                self.assertEqual(self.rows(self.entry, 0), [])
                self.assertTrue(all("fix" not in r for r in self.rows(self.entry, 0, "--advice")))

    def test_evidence_and_static_counts(self):
        self.entry.write_text("fn build(n:i64,pixels:u8[>..]&) {\n"
                              "  /* π */ for i in 1440000 { pixels.push(255); }\n"
                              "  for i in n { pixels.push(9); }\n"
                              "  for i in 2..18 { pixels.push(2); }\n"
                              "  pixels.push(1);pixels.push(2);pixels.push(3);\n"
                              "}\nfn main(){var b:u8[>..] = []; build(33,b);}")
        rows = self.rows(self.entry, 0, "--advice")
        self.assertEqual([r["rule"] for r in rows], ["fill-loop"] * 3 + ["byte-pushes"])
        facts = [r["evidence"] for r in rows]
        self.assertEqual(facts[0], {"fact": "loop", "receiver": "pixels", "elementBytes": 1,
                                    "iterations": 1440000, "checkedPaths": 1,
                                    "metric": "fill elements", "minimum": 1440000, "threshold": 16,
                                    "ownership": "no conflicting loan found",
                                    "range": {"start": {"line": 1, "character": 11},
                                              "end": {"line": 1, "character": 14}}})
        self.assertNotIn("iterations", facts[1])
        self.assertEqual(facts[1]["minimum"], 33)
        self.assertEqual(facts[2]["iterations"], 16)
        self.assertEqual(facts[3]["operations"], 3)
        self.assertFalse(any("fix" in r for r in rows))
        status, out, err = lint("--advice", self.entry)
        self.assertEqual((status, err), (0, ""))
        self.assertIn("loop at 2:12, receiver pixels, 1440000 iterations if completed", out)
        shrink = COSTS.with_name("shrink.goose")
        tails = [r["evidence"] for r in self.rows(shrink, 1, "--explain-skipped")
                 if r["rule"] == "guarded-pop" and r["evidence"]["receiver"] == "b.data"]
        self.assertEqual([e["fact"] for e in tails],
                         ["length test"] * 2 + ["preceding push", "early return on a short buffer"] +
                         ["successful indexed read"] * 4 + ["successful indexed read before an independent store"] +
                         ["successful indexed store"] * 2)
        self.assertTrue(all(e["receiver"] == "b.data" for e in tails))
        data = COSTS.read_bytes()
        for row, name in zip(self.rows(COSTS, 1)[:3], (b"first", b"last", b"byte")):
            a, b = span(data, row["evidence"]["range"])
            self.assertEqual(data[a:b], name)

    def test_guarded_shrinks(self):
        path = COSTS.with_name("shrink.goose")
        rows = self.rows(path, 1)
        self.assertEqual([r["rule"] for r in rows], ["guarded-pop"] * 4 + ["resize-zero"])
        self.assertEqual([r["fix"]["newText"] for r in rows],
                         [f"pop_n({k});\n\n\n" for k in (10, 10, 4, 6)] + ["var a: u8[>..] = [];\n"])
        self.entry.write_bytes(edit(path.read_bytes(), [r["fix"] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0), [])
        # Include both truth directions, a final fresh test after a call
        # and a loop where the test is re-evaluated at the top.
        cases = [
            ("if a.len > 0 {X}", 1), ("if a.len != 0 {X}", 1), ("if a.len == 2 {X}", 2),
            ("if a.len >= 2 {X}", 2), ("while a.len > 1 {X}", 2),
            ("if ready(a) && a.len > 0 {X}", 1),
            ("if a.len < 2 {return;} X", 2),
            ("if a.len == 0 {return;} X", 1),
            ("if a.len <= 1 {return;} X", 2),
            ("if a.len != 3 {return;} X", 3),
            ("a.push(7); X", 1),
        ]
        for sequence, count in cases:
            with self.subTest(sequence=sequence, count=count):
                body = sequence.replace("X", f"a.resize(a.len - {count});")
                self.entry.write_text("fn ready(a:i64[>..]&) -> bool {a.clear();return true;} "
                                      "fn main(){var a:i64[>..] = [];a.resize(4,0); " + body + "}")
                self.assertEqual(self.rows(self.entry, 0), [])
                row, = self.rows(self.entry, 0, "--explain-skipped")
                self.assertEqual((row["rule"], row["evidence"]["skipped"]), ("guarded-pop", "short-run"))
                self.assertNotIn("fix", row)

    def test_tail_read_may_cross_one_proven_step(self):
        def check(body, rules):
            self.entry.write_text("fn mutate(a:u8[>..]&)->bool{a.clear();return true;} "
                                  "fn side(a:u8[>..]&)->i64 {a.clear();return 1;} "
                                  "fn run(a:u8[>..]&,v:u8,b:u8[>..]&){" + body +
                                  "} fn main(){var a:u8[>..]=[10,20,30];var b:u8[>..]=[1];run(a,10,b);}")
            self.assertEqual(self.rows(self.entry, 0), [])
            rows = self.rows(self.entry, 0, "--explain-skipped")
            self.assertEqual([r["rule"] for r in rows], rules, body)
            self.assertTrue(all("fix" not in r for r in rows))

        cut = "a.resize(a.len-1);"
        first = "let x=a[a.len-1];"
        shift = "for i in 1..a.len {a[i-1]=a[i];}"
        check(first + "if x==v && v!=0 {" + cut + "}", ["guarded-pop"])
        check("if a[0]!=10 {return;}" + shift + cut, ["shift-left", "guarded-pop"])
        check("if b[0]!=10 {return;}" + shift + cut, ["shift-left"])
        for body in [
            first + "if mutate(a) {" + cut + "}",
            first + "if x==v && mutate(a) {" + cut + "}",
            first + "if b[side(a)]==0 {" + cut + "}",
            first + "while x==v {" + cut + "}",
            "if a[0]!=10 {print(v);}" + cut,
            "if a[0]!=10 {return;} else {a.clear();}" + cut,
            "if a[0]!=10 {return;} for i in 1..a.len {a.pop();print(i);}" + cut,
            "if a[0]!=10 {return;} for i in 1..a.len {a[i-1]=a[side(b)];}" + cut,
        ]:
            with self.subTest(body=body):
                check(body, [])

    def test_counted_pop(self):
        path = COSTS.with_name('counted.goose')
        rows = self.rows(path, 1, '--advice')
        self.assertEqual([r['rule'] for r in rows], ['counted-pop'] * 3)
        self.assertEqual(rows[0]['evidence']['iterations'], 4)
        self.assertEqual(rows[0]['evidence']['receiver'], 'b.data')
        self.assertEqual(rows[0]['fix']['newText'].split()[0], 'b.data.pop_n(')
        self.assertIn('if a.len > 0', rows[1]['fix']['newText'])
        self.assertIn('a.clear()', rows[1]['fix']['newText'])
        self.assertIn('if a.len > 3', rows[2]['fix']['newText'])
        self.assertIn('a.resize(3)', rows[2]['fix']['newText'])
        self.entry.write_bytes(edit(path.read_bytes(), [r['fix'] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0), [])

    def test_counted_pop_limits(self):
        for body in [
            'for k in 5 {a.pop();}', 'if a.len>=2 {for k in 3 {a.pop();}}',
            'if b.len>=4 {for k in 4 {a.pop();}}',
            'if a.len>=4 {a.pop();for k in 4 {a.pop();}}',
            'if a.len>=4 {for k in 4 { /* keep */ a.pop();}}',
            'if a.len>=4 {for k in 4 {a.pop();print(k);}}',
            'for k in b.len {a.pop();}', 'for k in n..a.len {a.pop();}',
            'for k in 1..b.len {a.pop();}', 'for k in 0..a.len+1 {a.pop();}',
            'for k in a.len {a.pop(); break;}', 'for k in a.len {print(a.pop());}',
        ]:
            with self.subTest(body=body):
                self.entry.write_text("fn trial(a:i64[>..]&,b:i64[>..]&,n:i64){" + body +
                                      "}fn main(){var a:i64[>..]=[1];var b:i64[>..]=[2];trial(a,b,-1);}")
                self.assertEqual(self.rows(self.entry, 0), [])
                self.assertTrue(all('fix' not in r for r in self.rows(self.entry, 0, '--advice')))

    def test_no_proof_for_a_tail(self):
        for sequence, count in [
            ("X", 1), ("if b.len > 0 {X}", 1), ("if a.len > 0 {X}", 2),
            ("if a.len >= 1 {X}", 2), ("if a.len != 1 {X}", 1),
            ("if a.len >= 0 {X}", 1), ("if a.len > 0 {} else {X}", 1),
            ("if a.len > 0 {a.clear(); X}", 1),
            ("if a.len > 0 && ready(a) {X}", 1), ("if a.len > 0 || ready(a) {X}", 1),
            ("if a.len < 1 {return;} else {a.clear();} X", 1),
            ("if a.len < 1 {print(0);} X", 1), ("if a.len < 1 {return;} X", 2),
            ("b.push(7); X", 1), ("a.push(7); X", 2),
        ]:
            with self.subTest(sequence=sequence, count=count):
                body = sequence.replace("X", f"a.resize(a.len - {count});")
                self.entry.write_text("fn ready(a:i64[>..]&) -> bool {a.clear();return true;} "
                                      "fn main(){var a:i64[>..] = [];var b:i64[>..] = []; "
                                      "a.resize(4,0); b.resize(4,0); " + body + "}")
                self.assertEqual(self.rows(self.entry, 0), [])
                rows = self.rows(self.entry, 0, "--advice")
                self.assertTrue(all(r["severity"] == "advice" and "fix" not in r for r in rows))

    def test_shrink_spans_and_source_lines(self):
        # The comment and exactly the same CRLFs survive the guard edit.
        before = ('fn main() {\r\n    var a:i64[>..] = []; a.resize(4, 1);\r\n'
                  '    while a.len > 0 { // λ\r\n        a.pop();\r\n    }\r\n'
                  '    print(src_line());\r\n}\r\n').encode()
        self.entry.write_bytes(before)
        row, = self.rows(self.entry, 1)
        self.assertEqual(row["rule"], "drain-loop")
        self.assertEqual(row["range"], {"start": {"line": 2, "character": 4},
                                        "end": {"line": 4, "character": 5}})
        result = edit(before, [row["fix"]])
        self.assertEqual(result, before.replace(b"while", b"if").replace(b".pop()", b".clear()"))
        self.entry.write_bytes(result)
        self.assertEqual(self.rows(self.entry, 0), [])
        for arg in ("/* keep */ 0", "(\n0)", "a.len - /* keep */1", "(a.len - 1)", "a.len - (1)"):
            self.entry.write_text("fn main(){var a:i64[>..] = []; a.push(2); a.resize(" + arg + ");}")
            self.assertEqual(self.rows(self.entry, 0), [], arg)
        self.entry.write_text('const B=embed_file("main.goose");fn main(){var a:i64[>..] = []; '
                              'a.resize(0); while a.len>0{a.pop();} print(B.len);}')
        self.assertEqual(self.rows(self.entry, 0), [])

    def test_bounded(self):
        path = COSTS.with_name("bounded.goose")
        before = path.read_bytes()
        rows = self.rows(path, 1, "--advice")
        self.assertEqual([r["rule"] for r in rows], ["bounded-fill", "bounded-append"] * 2 + ["bounded-fill"])
        facts = [r["evidence"] for r in rows]
        self.assertEqual([f["fact"] for f in facts], ["empty limited array"] * 3 + ["released buffer space"] * 2)
        self.assertEqual([f["spaceFor"] for f in facts], [16, 16, 100, 20, 16])
        self.assertEqual([f["iterations"] for f in facts], [16, 16, 64, 16, 16])
        self.assertEqual([f["elementBytes"] for f in facts], [1, 1, 8, 1, 1])
        self.assertEqual([before[slice(*span(before, f["range"]))] for f in facts],
                         [b"a", b"clear", b"b", b"pop_n", b"pop_n"])
        self.assertEqual([r["range"] for r in rows], [r["fix"]["range"] for r in rows])
        self.assertEqual([" ".join(r["fix"]["newText"].split()) for r in rows],
                         ["a.resize( 16, 255 );", "a.append( input );", "b.resize( 64, 2 );",
                          "c.append( input );", "c.resize( c.len + 16, 0 );"])
        self.entry.write_bytes(edit(before, [r["fix"] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
        crlf = b"fn main(){var x:u8[..19] = [];\r\nfor i in 19 {\r\n    x.push(3);\r\n}\r\nprint(x,src_line());}"
        self.entry.write_bytes(crlf)
        row, = self.rows(self.entry, 1)
        self.assertEqual(edit(crlf, [row["fix"]]),
                         crlf.replace(b"for i in 19 {", b"x.resize(").replace(b"x.push(3);\r\n}", b"19, 3\r\n);"))

    def test_bounded_abstentions(self):
        for before in ("", "a.clear();", "a.pop_n(7);", "a.pop_n(8);a.push(0);",
                       "a.pop_n(8);print(a.len);", "b.pop_n(8);", "a.pop_n(n);"):
            with self.subTest(before=before):
                self.entry.write_text("fn trial(n:i64){var a:u8[>..] = [];var b:u8[>..] = [];"
                                      "a.resize(20,1);b.resize(20,2);" + before +
                                      "for i in 8 { a.push(4); }print(a,b);}fn main(){trial(8);}")
                self.assertEqual(self.rows(self.entry, 0), [])
                self.assertTrue(all("fix" not in r for r in self.rows(self.entry, 0, "--advice")))
        for case in ("var a:u8[..7] = [];for i in 8 { a.push(1); }",
                     "var a:u8[..8] = [];for i in 8 { /* keep */ a.push(1); }",
                     "var a:u8[..8] = [];for i in 8 { a.push(1); // keep\n }",
                     "var a:u8[..8] = [];for i in 8 { a.push(\n 1); }",
                     "var a:u8[..8] = [];for i in 8 { a.push(1); break; }",
                     "var a:u8[..8] = [];for i in 8 { a.push((1)); }"):
            with self.subTest(case=case):
                self.entry.write_text("fn main(){" + case + "print(a);}")
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
        self.entry.write_text('const B=embed_file("main.goose");fn main(){var a:u8[..8] = [];'
                              'for i in 8 { a.push(1); }print(a,B.len);}')
        self.assertEqual(self.rows(self.entry, 0), [])

    def test_buffers(self):
        self.catalogue("buffers", [
            ("packed-bytes", "push"), ("packed-bytes", "push"), ("literal-byte-loop", "push"),
            ("packed-bytes", "push"), ("offset-append", "push"), ("indexed-append", "push"),
            ("offset-append", "push"), ("convert-push", "push"), ("convert-push", "push"),
            ("resize-push", "resize"), ("multiple-fills", "push"), ("resize-tail", "resize"),
            ("resize-tail", "resize"), ("resize-zero", "var out: u8[>..] = [];\n    out.resize(0);", "var out: u8[>..] = [];\n"),
        ])

    def test_related_byte_queries(self):
        path = COSTS.with_name("relations.goose")
        before = path.read_bytes()
        rows = self.rows(path, 1)
        self.assertEqual(self.rows(path, 1, "--advice"), rows)
        self.assertEqual([r["rule"] for r in rows], [
            "reuse-prefix", "reuse-suffix", "reuse-membership", "reverse-comparison"
        ])
        self.assertEqual([r["fix"]["newText"] for r in rows], [
            "first == 0", "last >= 0 && last + t.len == s.len", "byte >= 0", "-order"
        ])
        calls = ["starts_with(s, t)", "ends_with(s, t)", "contains(s, q)", "compare(t, s)"]
        for row, call in zip(rows, calls):
            self.assertEqual((row["severity"], row["range"]), ("warning", row["fix"]["range"]))
            a, b = row["range"]["start"], row["range"]["end"]
            self.assertEqual(before.splitlines()[a["line"]][a["character"]:b["character"]], call.encode())
        fixes = [r["fix"] for r in rows]
        for subset in [[f] for f in fixes] + [fixes]:
            self.entry.write_bytes(edit(before, subset))
            after = self.rows(self.entry, int(len(subset) < len(rows)), "--advice")
            self.assertEqual(len(after), len(rows) - len(subset))
        self.assertEqual(self.rows(COSTS.with_name("relations_controls.goose"), 0, "--advice"), [])

    def test_search_reuse_and_ranges(self):
        path = COSTS.with_name("searches.goose")
        before = path.read_bytes()
        rows = self.rows(path, 1)
        self.assertEqual(self.rows(path, 1, "--advice"), rows)
        expected = [
            ("reuse-search-hit", "rfind(s, t)", "index"),
            ("duplicate-hash", "hash(s)", "fingerprint"),
            ("reuse-prefix", "starts_with(s, t)", "index == 0"),
            ("reuse-search-hit", "find(s, t) == -1", "!hit"),
            ("reuse-search-hit", "find(t, s)", "last"),
            ("reuse-prefix-test", "find(s, t) != 0", "!head"),
            ("reuse-prefix-test", "find(t, s) == 0", "same"),
            ("reuse-byte-test", "position(s, q) < 0", "!member"),
            ("reuse-byte-test", "contains(t, q)", "present"),
            ("first-byte-test", "position(s, q) == 0", "s.len > 0 && s[0] == q"),
            ("first-byte-test", "position(t, q) != 0", "t.len == 0 || t[0] != q"),
            ("duplicate-scan", "find(s, t)", "initial"),
        ]
        self.assertEqual(len(rows), len(expected))
        for row, (rule, old, new) in zip(rows, expected):
            self.assertEqual((row["rule"], row["fix"]["newText"]), (rule, new))
            self.assertEqual(row["range"], row["fix"]["range"])
            a, b = row["range"]["start"], row["range"]["end"]
            self.assertEqual(a["line"], b["line"])
            self.assertEqual(before.splitlines()[a["line"]][a["character"]:b["character"]], old.encode())
        self.entry.write_bytes(edit(before, [r["fix"] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_head_queries(self):
        path = COSTS.with_name("heads.goose")
        before = path.read_bytes()
        rows = self.rows(path, 1)
        self.assertEqual(rows, self.rows(path, 1, "--advice"))
        prefix, byte = "prefix-test", "first-byte-test"
        self.assertEqual([r["rule"] for r in rows], [prefix, byte, prefix, byte, prefix, prefix, byte])
        for r in rows:
            text = before[slice(*span(before, r["range"]))].decode()
            self.assertEqual(r["range"], r["fix"]["range"])
            self.assertEqual(r["fix"]["newText"], {
                "position(s, q) == 0": "s.len > 0 && s[0] == q",
                "position(s, q) != 0": "s.len == 0 || s[0] != q",
                "find(s, t) == 0": "t.len == 0 || (t.len <= s.len && s[0] == t[0] && s[..t.len] == t)",
                "find(s, t) != 0": "t.len != 0 && (t.len > s.len || s[0] != t[0] || s[..t.len] != t)",
            }[text])
        self.entry.write_bytes(edit(before, [r["fix"] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0), [])

    def test_head_limits(self):
        for test in ["rfind(s,t)==0", "rfind(s,t)!=0", "position(s,q)==1", "find(s,t)>0",
                     "find(s,t)==0 || q==2", "q==2 && position(s,q)!=0",
                     "find(s, /*keep*/ t)==0", "find(s,t)\n!=0", "find(s[..],t)==0",
                     "0==position(s,q)", "find(s,t)==q as! i64", "find(s,t)==(0)"]:
            with self.subTest(test=test):
                self.entry.write_text("import std;fn f(s:const u8[:],t:const u8[:],q:u8)->bool{return " +
                                      test + ';}fn main(){print(f("aba","a",1));}')
                self.assertEqual(self.rows(self.entry, 0, "--performance-only"), [])
                self.assertTrue(all("fix" not in r for r in self.rows(self.entry, 0, "--performance-only", "--advice")))

    def test_search_predicate_matrix(self):
        # Opposite directions have the same hit set, not the same index.
        # Check both polarities of sentinel tests and reject near misses.
        hit = (">= 0", "!= -1", "> -1")
        miss = ("< 0", "== -1", "<= -1")
        other = ("== 0", "!= 0", "> 0", "<= 0", "== 1", ">= -1")
        body, expected = [], []
        for left, right in [("find", "rfind"), ("rfind", "find")]:
            for a in ("", *hit, *miss):
                for b in (*hit, *miss, *other):
                    i = len(body)
                    body.append(f"let a{i} = {left}(s,t) {a}; let b{i} = {right}(s,t) {b}; print(a{i}, b{i});")
                    if b in other:
                        if right == "find" and b in ("== 0", "!= 0"):
                            # This independent test uses only the first position.
                            # No result from the preceding reverse search can help.
                            text = ("t.len == 0 || (t.len <= s.len && s[0] == t[0] && s[..t.len] == t)" if b == "== 0"
                                    else "t.len != 0 && (t.len > s.len || s[0] != t[0] || s[..t.len] != t)")
                            expected.append((i + 1, text))
                        continue
                    negate = a and ((a in hit) != (b in hit))
                    expected.append((i + 1, ("!" if negate else "") + f"a{i}"))
        # A first search at either edge can be short. Check the same
        # predicates on a miss, an immediate hit and a hit at the end.
        source = "import std; fn f(s: const u8[:], t: const u8[:]) {\n" + "\n".join(body)
        for text, forward, reverse, heads in [
            ("aaaaa", True, True, 0), ("xxxxx", False, False, 14),
            ("bbbba", False, True, 14),
        ]:
            with self.subTest(text=text):
                self.entry.write_text(source + '\n} fn main(){f("' + text + '","a");}')
                rows = self.rows(self.entry, 1)
                want = [(line, replacement) for line, replacement in expected
                        if (heads if "t.len" in replacement else
                            forward if line <= len(body)//2 else reverse)]
                self.assertEqual([(r["range"]["start"]["line"], r["fix"]["newText"])
                                  for r in rows], want)
                self.assertEqual(sum(r["rule"] == "prefix-test" for r in rows), heads)
                self.assertEqual(sum(r["rule"] == "reuse-search-hit" for r in rows), len(want)-heads)
                self.entry.write_bytes(edit(self.entry.read_bytes(), [r["fix"] for r in rows]))
                self.assertEqual(self.rows(self.entry, 0), [])

    def test_query_window_and_shadow_barriers(self):
        def query(gap, status=0):
            self.entry.write_text('import std; fn f(s:const u8[:],t:const u8[:],q:u8){ '
                                  'let a=find(s,t); ' + gap + ' let b=find(s,t); print(a,b); } '
                                  'fn main(){f("xyz","x",1);}')
            return self.rows(self.entry, status)
        self.assertEqual(query("let byte=position(s,q); let a=position(s,q);"), [])
        self.assertEqual(query("let a=1;"), [])
        self.assertEqual(query("let x=a+1;"), [])
        self.assertEqual(query("let x=1; print(x);"), [])
        quiet = " ".join(f"let n{i}=a>=0;" for i in range(7))
        self.assertEqual(query(quiet, 1)[0]["fix"]["newText"], "a")
        self.assertEqual(query(quiet + " let n7=0;"), [])
        # Replacing a call may preserve following comments, never erase one.
        self.entry.write_text('import std; fn f(s:const u8[:],q:u8){ '
                              'let a=position(s, /* keep */ q)==0; print(a); '
                              'let b=position(s,q) !=\n0; print(b); } fn main(){f("abcdef",0);}')
        self.assertEqual(self.rows(self.entry, 0), [])
        self.assertEqual([r["rule"] for r in self.rows(self.entry, 0, "--advice")],
                         ["first-byte-search", "first-byte-search"])

    def test_obviously_empty_inputs(self):
        for expr in ['words("").len', '(map("") { it ^ 1 }).len',
                     '(filter("") { it > 0 }).len', '(count("") { it > 0 }) > 0']:
            self.entry.write_text("import std; fn main(){print(" + expr + ");}")
            self.assertEqual(self.rows(self.entry, 0, "--advice"), [], expr)
        self.entry.write_text("import std; fn main(){print(split(\"\",32).len);}")
        row, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(row["rule"], "split-count")

    def test_collection_queries(self):
        self.catalogue("collections", [
            ("map-length", "map"), ("map-length", "map"), ("map-index", "map"),
            ("map-reduction", "map"), ("map-iteration", "map"), ("append-map", "map"),
            ("map-search", "map"), ("filter-all", "filter"), ("map-length", "map"),
            ("filter-existence", "filter"), ("word-existence", "words"), ("split-existence", "split"),
        ])

    def test_length_query_thresholds(self):
        for expr, expected in [
            ("(filter(s) { it > 0 }).len > 1", "filter-count"),
            ("(filter(s) { it > 0 }).len == t.len", "filter-count"),
            ("words(s).len == 1", "word-count"),
            ("split(s, t).len > 1", "split-count"),
            ("split(s, q).len == 2", "split-count"),
        ]:
            with self.subTest(expr=expr):
                self.entry.write_text("import std; fn f(s: const u8[:], t: const u8[:], q: u8) { print(" +
                                      expr + '); } fn main() { f("a b","",32); }')
                row, = self.rows(self.entry, 0, "--advice")
                self.assertEqual(row["rule"], expected)

    def test_hoist_positive_trip_proof(self):
        path = COSTS.with_name("hoist.goose")
        before = path.read_bytes()
        rows = self.rows(path, 1)
        self.assertEqual(self.rows(path, 1, "--advice"), rows)
        self.assertEqual([r["rule"] for r in rows], ["invariant-guard"] * 3 + ["invariant-value"] * 5)
        self.assertEqual([r["evidence"]["iterations"] for r in rows], [16, 8, 13, 11, 9, 10, 23, 12])
        self.assertEqual([before[slice(*span(before, r["evidence"]["range"]))] for r in rows],
                         [b"contains", b"starts_with", b"rfind", b"find", b"position", b"compare", b"hash", b"sum"])
        self.assertEqual(rows[1]["fix"]["newText"], "if !starts_with(s, t) {\n        for i in 8 {")
        self.assertIn("rev -= i - cached_query;", rows[4]["fix"]["newText"])
        self.assertEqual([r["range"] for r in rows], [r["fix"]["range"] for r in rows])
        self.entry.write_bytes(edit(before, [r["fix"] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_hoist_limits(self):
        for body in [
            "for i in 7 { x += find(s,t); }",
            "for i in n { x += find(s,t); }",
            "for i in 0 { x += find(s,t); }",
            "for i in 8 { x += find(s, /* metadata */ t); }",
            "for i in 8 { /* retained */ x += find(s,t); }",
            "for cached_query in 8 { x += find(s,t) + cached_query; }",
            "for i in 8 { let cached_query=find(s,t); x+=cached_query; }",
            "for i in 8 { if min(s)>1 { x+=i; } }",
            "for i in 8 { if max(s)>1 { x+=i; } }",
            "for i in 8 { if find(s,t)>x { x+=i; } }",
            "for i in 8 { if contains(/* label */s,q) { x+=i; } }",
            "for i in 8 { if !contains(s,q) { x+=i; } print(x); }",
            "for i in 8 { if contains(s,q) { x+=i; } else { x-=1; } }",
        ]:
            with self.subTest(body=body):
                self.entry.write_text("import std;fn f(s:const u8[:],t:const u8[:],q:u8,n:i64){var x=0;" +
                                      body + 'print(x);}fn main(){f("abc","c",1,9);}')
                self.assertEqual(self.rows(self.entry, 0), [])
                self.assertTrue(all("fix" not in r for r in self.rows(self.entry, 0, "--advice")))

    def test_invariant_queries(self):
        self.catalogue("invariants", [
            ("loop-membership", "contains"), ("loop-boundary", "starts_with"),
            ("loop-boundary", "ends_with"), ("loop-scan", "find"),
            ("loop-scan", "rfind"), ("loop-scan", "compare"),
            ("loop-query-guard", "rfind"), ("loop-query-guard", "compare"),
            ("loop-query-guard", "min"), ("loop-membership", "contains"),
        ])

    def test_program_wide_rewrite_vetoes(self):
        body = ('fn f(s: const u8[:], t: const u8[:]) { let x = find(s,t); '
                'let y = find(s,t); print(x,y); } ')
        for prefix, before in [
            ('thread_fn worker(){print(1);} ', 'thread_wait(thread_spawn(worker));'),
            ('', 'var word = 1; let ref: i64&? = &word; var view: u8[8]& = ref as! u8[8]&; print(view[0]);'),
        ]:
            with self.subTest(before=before):
                self.entry.write_text('import std; ' + prefix + body + 'fn main(){' + before + ' f("ab","a");}')
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])
        self.entry.write_text('import std; ' + body.replace("fn f(", "fn f<T>(unused:T,") +
                              'fn main(){ f(1,"ab","a"); f(true,"aba","b"); }')
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_utf8_adjacent_edits_and_comment_conservation(self):
        source = ('import std;\r\nfn f(s:const u8[:], t:const u8[:]) { print("🪿"); '
                  'let a = find(s,t); /* keep */ let b = find(s,t); let c = starts_with(s,t); print(a,b,c); }\r\n'
                  'fn main() { f("é","e"); }\r\n').encode()
        self.entry.write_bytes(source)
        rows = self.rows(self.entry, 1)
        self.assertEqual([r["rule"] for r in rows], ["duplicate-scan", "reuse-prefix"])
        self.assertEqual([r["fix"]["newText"] for r in rows], ["a", "b == 0"])
        after = edit(source, [r["fix"] for r in rows])
        self.assertEqual(after, source.replace(b"b = find(s,t)", b"b = a")
                         .replace(b"c = starts_with(s,t)", b"c = b == 0"))
        self.entry.write_bytes(after)
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_encoded_bytes(self):
        self.catalogue("encoding", [("byte-pushes", "push")] * 3)

    def test_forward_moves(self):
        path = COSTS.with_name("shifts.goose")
        before = path.read_bytes()
        rows = self.rows(path, 1)
        self.assertEqual(self.rows(path, 1, "--no-fixes"), [{k:v for k,v in r.items() if k != "fix"} for r in rows])
        self.assertEqual([r["rule"] for r in rows], ["shift-left"] * 7)
        self.assertEqual([r["evidence"]["receiver"] for r in rows], ["a", "a", "a", "s", "b.units", "s", "buf"])
        self.assertEqual([r["evidence"]["elementBytes"] for r in rows], [1, 1, 1, 1, 2, 1, 1])
        self.assertEqual([before[slice(*span(before, r["evidence"]["range"]))] for r in rows],
                         [b"1", b"3", b"2", b"2", b"1", b"1", b"2"])
        self.assertEqual(rows[5]["evidence"]["input"], "at")
        self.assertEqual(rows[5]["fix"]["newText"], "if at + 1 < s.len {\n"
                         "        let i = at + 1; s[i - 1] = s[i]; s[i..s.len - 1].move_from(s[i + 1..]);\n    }")
        self.assertEqual(rows[2]["fix"]["newText"], "if a.len > 4 {\n        a[2..a.len - 2].move_from(a[4..]);\n    }")
        self.assertEqual(rows[3]["fix"]["newText"], "if s.len > 2 {\n        s[..s.len - 2].move_from(s[2..]);\n    }")
        self.entry.write_bytes(edit(before, [r["fix"] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0), [])
        suffix, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(suffix["rule"], "offset-shift")
        self.assertNotIn("fix", suffix)

    def test_suffix_boundaries(self):
        for body in [
            "for i in k+1..a.len {a[i-1]=a[i];/* keep */}",
            "for i in k+1..a.len {a[i-1]=a[i];print(i);}",
            "for i in k+1..a.len {a[i-1]=a[i+1];}",
            "for i in k+1..a.len {a[i]=a[i-1];}",
            "for i in k+1..a.len {a[i-1]=a[i];return;}",
            "for i in k+1..a.len {a[i-1]=a[i];} print(a);",
            "let m=k; for i in m+1..a.len {a[i-1]=a[i];}",
            "for i in k+1..a.len {a[i-1]=a[i] + 1;}",
        ]:
            with self.subTest(body=body):
                self.entry.write_text("fn f(a:i64[:], k:i64){" + body + "}"
                                      "fn main(){var x:i64[>..] = [];x.resize(128,1);f(x[..],1);print(x);}")
                rows = self.rows(self.entry, 0, "--advice", "--performance-only")
                self.assertTrue(all("fix" not in r and r["severity"]=="advice" for r in rows))
        original = (b"fn f(a:u8[:], k:i64){for j in k+1..a.len {\r\n a[j-1]=a[j];\r\n} print(src_line());}"
                    b"fn main(){var x:u8[>..] = [];x.resize(128,7);f(x[..],1);print(x);}")
        self.entry.write_bytes(original)
        row, = self.rows(self.entry, 1)
        result = edit(original, [row["fix"]])
        self.assertIn(b"if k+1 < a.len {\r\n let j = k+1; a[j-1]=a[j]; a[j..a.len - 1].move_from(a[j + 1..]);\r\n}", result)
        self.entry.write_bytes(result)
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_shift_range_and_order(self):
        for body in [
            "for i in 1..a.len {a[i]=a[i-1];}",
            "for i in 1..a.len {a[i-2]=a[i];}",
            "for i in 0..a.len {a[i-1]=a[i];}",
            "for i in a.len-1 {a[i]=a[i+2];}",
            "for i in a.len-3 {a[i]=a[i+2];}",
            "for i in 1..a.len {a[i-1]=a[i];break;}",
            "for i in 1..a.len {a[i-1]=a[i]; // comment\n}",
            "for i in 1..a.len {a[i-1]=a[i];print(i);}",
            "for i in 1..a.len {a[i-1]=a[i-k];}",
            "for i in 1..a.len {a[i-1]=a[i] as! i64;}",
            "for i in k+2..a.len {a[i-1]=a[i];}",
        ]:
            with self.subTest(body=body):
                self.entry.write_text("fn f(a:i64[:], k:i64){" + body + "}"
                                      "fn main(){var x:i64[>..] = [];x.resize(128,1);f(x[..],1);print(x);}")
                self.assertEqual(self.rows(self.entry, 0, "--advice", "--performance-only"), [])

    def test_slice_rendering_veto(self):
        # The pinned generic renderer can introduce an unsafe ref cast
        # even when one isn't spelled in the application. Keep the veto.
        program = ("fn left(a:i64[:]){for i in 1..a.len {a[i-1]=a[i];} OBSERVE }"
                   "fn main(){var v:i64[>..] = []; v.resize(96, 8); left(v[..]);print(v.len);}")
        self.entry.write_text(program.replace("OBSERVE", "for value in a { print(value); }"))
        row, = self.rows(self.entry, 1)
        self.assertEqual(row["rule"], "shift-left")
        self.entry.write_text(program.replace("OBSERVE", "print(a);"))
        self.assertEqual(self.rows(self.entry, 0), [])

    def test_tail_loop_statement_context(self):
        self.entry.write_text("fn shrink(a:u8[>..]&){while a.len>2 {a.pop();}}"
                              "fn main(){var a:u8[>..] = []; a.resize(10,1);shrink(a);print(a);}")
        row, = self.rows(self.entry, 1)
        self.assertEqual(row["rule"], "bounded-truncate")
        self.assertEqual(row["fix"]["newText"], "if a.len>2 {a.resize(2);}")

    def test_descending_moves(self):
        path = COSTS.with_name("right.goose")
        rows = self.rows(path, 1)
        self.assertEqual([r["rule"] for r in rows], ["shift-right"] * 4)
        self.assertEqual([r["evidence"]["elementBytes"] for r in rows], [1, 1, 10, 8])
        self.assertEqual([r["evidence"]["receiver"] for r in rows],
                         ["codes", "a", "data.entries", "data.levels"])
        for r in rows:
            self.assertEqual(r["fix"]["range"], r["range"])
        fixed, saved, signed, local = [r["fix"]["newText"] for r in rows]
        self.assertIn("codes[1..i].move_from(codes[0..i - 1]); i = 0;", fixed)
        self.assertIn("a[start + 1..k].move_from(a[start..k - 1]); k = start;", saved)
        for text in (fixed, saved):
            self.assertTrue(text.startswith("if "))
        for text, low, high in ((signed, "low", "m"), (local, "start", "j")):
            self.assertTrue(text.startswith("while "))
            self.assertIn(f"if {low} >= 0 ", text)
            self.assertIn(f"{high} = {low}; }} else {{ {high} -= 1; }}", text)
        self.entry.write_bytes(edit(path.read_bytes(), [r["fix"] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0), [])
        src = b"fn main(){var q:u8[64]=[3;64];var i=63;\r\nwhile i>0 { // shift\r\nq[i]=q[i-1];\r\ni-=1;\r\n}print(q,i,src_line());}"
        self.entry.write_bytes(src)
        row, = self.rows(self.entry, 1)
        patched = edit(src, [row["fix"]])
        self.assertIn(b"// shift\r\nq[i]=q[i-1];\r\n", patched)
        self.assertEqual(src.count(b"\r\n"), patched.count(b"\r\n"))
        for bad in [src.replace(b"i=63", b"i=1"), src.replace(b"i>0", b"i>62"),
                    src.replace(b"i-=1", b"i-=/* keep */1"), src.replace(b"i-=1",b"i-=2"),
                    src.replace(b"i-1", b"i-2"), src.replace(b"i>0", b"i>i")]:
            with self.subTest(bad):
                self.entry.write_bytes(bad)
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

        for setup, lo in [
            ("let lo = -1; var i = 15;", "lo"),
            ("var lo = -1; var i = 15;", "lo"),
            ("let lo = 7 * 2; var i = 15;", "lo"),
            ("let lo = 12; var i = 6 + 7;", "lo"),
            ("let lo = q.len; var i = lo;", "lo"),
            ("var i = 3 - 4;", "0"),
            ("var i = 4;", "0"),
            ("var i = 11;", "0"),
            ("let lo = 4; var i = 15;", "lo"),
            ("var i = q.len - 1;", "49"),
            ("let lo = 7; var i = 11;", "lo"),
            ("var i = q.len - 1;", "57"),
            ("var i = 8 * 2;", "0"),
        ]:
            with self.subTest(setup):
                self.entry.write_bytes(src.replace(b"var i=63;", setup.encode())
                                       .replace(b"i>0", b"i>" + lo.encode()))
                self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

        # The same transfer floor applies across scalar widths.
        for eligible in [src.replace(b"i=63", b"i=32"), src.replace(b"i>0", b"i>31"),
                         src.replace(b"u8[64]", b"i64[64]").replace(b"i=63", b"i=40")]:
            with self.subTest(eligible):
                self.entry.write_bytes(eligible)
                row, = self.rows(self.entry, 1)
                self.assertEqual(row["rule"], "shift-right")
                self.assertIn(".move_from(", row["fix"]["newText"])

    def test_shift_reporting_boundaries(self):
        # The benchmark cases are ordinary command-line inputs. Check the
        # actual edit at the boundary, independently of any timing result.
        import runpy
        bench = runpy.run_path(str(COSTS.with_name("measure.py")))

        def check(sample, offered, rule='shift-right'):
            source, old, new = sample
            self.entry.write_text(source)
            rows = self.rows(self.entry, int(offered), "--advice")
            if not offered:
                self.assertEqual(rows, [])
                return
            row, = rows
            self.assertEqual(row["rule"], rule)
            fixed = edit(source.encode(), [row["fix"]])
            self.assertEqual(fixed, source.replace(old, new).encode())
            self.entry.write_bytes(fixed)
            self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

        for width in (1, 4, 5, 8, 11, 12, 31, 32, 65):
            for grow in (False, True):
                for signed in (False, True):
                    with self.subTest(width=width, grow=grow, signed=signed):
                        check(bench["known_shift"](width, grow, signed), width >= 32)
        for width in (1, 2, 8, 15, 16, 32, 63, 64, 65):
            for kind in ("range", "count", "offset"):
                with self.subTest(width=width, kind=kind):
                    check(bench["limited_shift"](width, kind), width >= 64, "shift-left")
        for words in (1, 2, 3, 4, 5, 6, 16):
            with self.subTest(words=words):
                check(bench["record_shift"](words), words <= 2)

    def test_truncate_proofs(self):
        path = COSTS.with_name("cursor.goose")
        before = path.read_bytes()
        rows = self.rows(path, 1)
        self.assertEqual(self.rows(path, 1, "--advice"), rows)
        self.assertEqual([r["rule"] for r in rows], ["bounded-truncate"])
        details = self.rows(path, 1, "--explain-skipped")
        self.assertEqual([r["rule"] for r in details], ["bounded-truncate"] * 5)
        self.assertEqual([r["evidence"]["fact"] for r in details],
                         ["nonnegative cursor with checked increments", "saved nonnegative limit",
                          "positive integer limit"] + ["nonnegative limit on this branch"] * 2)
        self.assertEqual([before[slice(*span(before, r["evidence"]["range"]))] for r in details],
                         [b"len", b"len", b"2", b">=", b"<"])
        for row, limit in zip(rows, ["2"]):
            self.assertEqual(row["range"], row["fix"]["range"])
            self.assertIn(f"a.resize({limit});", row["fix"]["newText"])
        self.entry.write_bytes(edit(before, [r["fix"] for r in rows]))
        self.assertEqual(self.rows(self.entry, 0), [])
        src = b"fn main(){var x:u8[>..] = [];x.resize(20,1);\r\nwhile x.len>3 { // why\r\n x.pop(/*discard*/); }\r\nprint(x,src_line());}"
        self.entry.write_bytes(src)
        row, = self.rows(self.entry, 1)
        self.assertEqual(edit(src, [row["fix"]]),
                         src.replace(b"while", b"if").replace(b"pop(", b"resize(3"))

    def test_cursor_invalidations(self):
        for setup in [
            "var k = n;",
            "var k = -1;",
            "var k = 0; k-=1;",
            "var k = 0; k+=n;",
            "var k = 9223372036854775807; k+=1;",
            "var k = 0; if k<=n { k+=1; }",
            "var k = 0; while k<n { k+=1; k+=1; }",
            "var k = 0; while k<n { k+=2; }",
            "var k = 0; while n>0 { k+=1; }",
            "var k = 0; if k<n || n>0 { k+=1; }",
            "var k = 0; if k<n { if n>1 { k+=1; } k+=1; }",
            "var k = 0; if k<n { k=n; }",
            "var k = 0; change(k);",
            "var k = 0; while k<a.len { if change(k) { k+=1; } }",
            "var k = n; if k<0 {print(k);}",
            "var k = n; if k<0 {return;} k-=1;",
            "var k = n; if k<0 {return;} else {k-=1;}",
            "var k = n; if n<0 {return;}",
            "var k = n; if k<0 && n>0 {return;}",
        ]:
            with self.subTest(setup=setup):
                self.entry.write_text("fn change(x:i64&)->bool{x= -1;return true;}"
                                      "fn f(n:i64){var a:u8[>..] = []; a.resize(8,3);" + setup +
                                      "while a.len>k {a.pop();} print(a);}fn main(){f(2);}")
                self.assertEqual(self.rows(self.entry, 0), [])
                self.assertTrue(all("fix" not in r for r in self.rows(self.entry, 0, "--advice")))
        self.entry.write_text("fn main(){var a:u8[>..] = []; let k=a.len;while a.len>k {a.pop();}print(a);}")
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_tail_operations(self):
        self.catalogue("tails", [("resize-tail-copy", "resize")] +
                       [("truncate-loop", "pop")] * 2 +
                       [("bounded-truncate", "while b.data.len > 1 {\n        b.data.pop();\n    }",
                         "if b.data.len > 1 {\n        b.data.resize(1);\n    }")])

    def test_new_advice_categories(self):
        cases = [
            ("bounds_checkfree",
             ["unproven-loop-index"] * 4 + ["checkfree-blocker"] * 6),
            ("layout_copies",
             ["struct-padding-hole", "struct-padding-hole",
              "variable-layout-field", "variable-layout-field",
              "large-value-param"]),
            ("scratch_stdlib",
             ["loop-scratch-buffer", "loop-regex-compile", "loop-json-parse",
              "loop-csv-parse", "loop-pool-churn", "loop-pool-churn"]),
            ("control_cost",
             ["coro-yield-live-frame", "coro-yield-live-frame",
              "loop-invariant-div", "loop-invariant-div", "loop-invariant-div",
              "signed-pow2-div", "loop-defer-unwind"]),
        ]
        for stem, expected in cases:
            with self.subTest(fixture=stem):
                path = COSTS.with_name(stem + ".goose")
                self.assertEqual(self.rows(path, 0), [])
                rows = self.rows(path, 0, "--advice")
                self.assertEqual([r["rule"] for r in rows], expected)
                self.assertTrue(all(r["severity"] == "advice" and "fix" not in r for r in rows))
                controls = COSTS.with_name(stem + "_controls.goose")
                self.assertEqual(self.rows(controls, 0, "--advice"), [])
        # Direct checkfree fn with an unproven index (even after an unrelated length check).
        self.entry.write_text(
            "checkfree fn bad(a: const i64[:], i: i64) -> i64 {\n"
            "    if a.len == 0 { return 0; }\n"
            "    return a[i];\n"
            "}\n"
            "fn main() { let a: i64[2] = [1, 2]; print(bad(a, 0)); }\n"
        )
        row, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(row["rule"], "checkfree-blocker")
        self.assertEqual(row["severity"], "advice")
        self.assertNotIn("fix", row)
        # Guard invalidated inside else branch when index is mutated.
        self.entry.write_text(
            "checkfree fn bad_else(a: const i64[:], i: i64) -> i64 {\n"
            "    var idx = i;\n"
            "    if idx < 0 || idx >= a.len { return 0; } else {\n"
            "        idx += 1;\n"
            "        return a[idx];\n"
            "    }\n"
            "}\n"
            "fn main() { let a: i64[2] = [1, 2]; print(bad_else(a, 0)); }\n"
        )
        row, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(row["rule"], "checkfree-blocker")
        # Guard on order[i] invalidated when order is mutated before the indexed read.
        self.entry.write_text(
            "fn bad_mut_order(data: const i64[:], order: i64[:]) -> i64 {\n"
            "    var total = 0;\n"
            "    for i in order.len {\n"
            "        if order[i] >= 0 && order[i] < data.len {\n"
            "            order[i] = 99;\n"
            "            total += data[order[i]];\n"
            "        }\n"
            "    }\n"
            "    return total;\n"
            "}\n"
            "fn main() {\n"
            "    let data: i64[2] = [1, 2];\n"
            "    var order: i64[2] = [0, 1];\n"
            "    print(bad_mut_order(data, order));\n"
            "}\n"
        )
        row, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(row["rule"], "unproven-loop-index")
        # Global coroutine frame resumed from main must trigger coro-yield-live-frame,
        # while one only resumed behind `if false` must stay suppressed.
        self.entry.write_text(
            "coro fn live_global(n: i64) yield i64 {\n"
            "    var big: u8[128] = [0; 128];\n"
            "    big[0] = n as! u8;\n"
            "    yield 1;\n"
            "    yield big[0];\n"
            "}\n"
            "coro fn dead_global(n: i64) yield i64 {\n"
            "    var big: u8[128] = [0; 128];\n"
            "    big[0] = n as! u8;\n"
            "    yield 1;\n"
            "    yield big[0];\n"
            "}\n"
            "var g_live = live_global { n: 5, .. };\n"
            "var g_dead = dead_global { n: 6, .. };\n"
            "fn main() {\n"
            "    let a, _ = g_live.resume();\n"
            "    let b, _ = g_live.resume();\n"
            "    if false { let c, _ = g_dead.resume(); print(c); }\n"
            "    print(a + b);\n"
            "}\n"
        )
        row, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(row["rule"], "coro-yield-live-frame")
        # Unreachable exit before free_slice must not suppress loop-pool-churn.
        self.entry.write_text(
            "import slice_pool;\n"
            "fn run(n: i64) -> i64 {\n"
            "    var sp = slice_pool<u8> {};\n"
            "    var total = 0;\n"
            "    for i in n {\n"
            "        let buf = alloc_slice(sp, 16);\n"
            "        buf[0] = i as! u8;\n"
            "        if false { continue; }\n"
            "        total += buf[0];\n"
            "        free_slice(sp, buf);\n"
            "    }\n"
            "    return total;\n"
            "}\n"
            "fn main() { print(run(4)); }\n"
        )
        row, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(row["rule"], "loop-pool-churn")
        # Modified stdlib module with the same filename must not inherit stdlib contracts.
        stdlib_dir = self.entry.parent / "custom_stdlib"
        stdlib_dir.mkdir(exist_ok=True)
        regex_lib = ROOT / "build/stdlib/regex.goose"
        for f in (ROOT / "build/stdlib").glob("*.goose"):
            dst = stdlib_dir / f.name
            if f.name == "regex.goose":
                dst.write_bytes(b"// custom regex\n" + regex_lib.read_bytes())
            else:
                dst.write_bytes(f.read_bytes())
        self.entry.write_text(
            'import regex;\n'
            'fn main() {\n'
            '    var hits = 0;\n'
            '    for i in 4 {\n'
            '        let re = regex::compile("[0-9]+");\n'
            '        if regex::matches(re, "a1") { hits += i; }\n'
            '    }\n'
            '    print(hits);\n'
            '}\n'
        )
        self.assertEqual(self.rows(self.entry, 0, "--advice", "--stdlib", stdlib_dir), [])

    def test_type_and_lifetime_gate(self):
        for src in ["fn bad() { print(unknown); }", "fn bad() -> i64& { var x = 1; return x; }"]:
            self.entry.write_text(src + "\n" + COSTS.read_text().replace("fn main() {", "fn main() { bad();"))
            rows = self.rows(self.entry, 2, "--advice")
            self.assertTrue(rows)
            self.assertEqual({r["rule"] for r in rows}, {"goose-error"})


if __name__ == "__main__":
    unittest.main()
