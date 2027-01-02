"""Tests for generalized bin/goose-tools verify-gain A/B verification."""
import contextlib
import io
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

from client import ROOT, TOOL

sys.path.insert(0, str(ROOT))
from bench import verify_gain as gate  # noqa: E402


BENCH_A = """\
fn work(n: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 7 + 1) % 251;
        for i in 512 {
            total += a[i];
        }
    }
    return total;
}

fn main() {
    print(work(2500));
}
"""

BENCH_B = """\
fn work(n: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 7 + 1) % 251;
        var acc = 0;
        for i in 512 {
            acc += a[i];
        }
        total += acc;
    }
    return total;
}

fn main() {
    print(work(2500));
}
"""


def run_vg(*args, cwd, env=None):
    run_env = dict(os.environ if env is None else env, GOOSEW_DAEMON="0")
    return subprocess.run(
        [TOOL, "verify-gain", *args],
        cwd=cwd, env=run_env, capture_output=True, text=True, timeout=180,
    )


def git(cwd, *args):
    env = dict(
        os.environ,
        GIT_AUTHOR_NAME="Test",
        GIT_AUTHOR_EMAIL="test@example.com",
        GIT_COMMITTER_NAME="Test",
        GIT_COMMITTER_EMAIL="test@example.com",
    )
    return subprocess.run(
        ["git", *args], cwd=cwd, env=env, capture_output=True, text=True, check=True, timeout=30,
    )


class VerifyGainCLIValidation(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name).resolve()
        self.bench = self.root / "bench.goose"
        self.bench.write_text("fn main() { print(42); }\n")
        self.other = self.root / "other.goose"
        self.other.write_text("fn main() { print(42); }\n")
        self.patch = self.root / "change.diff"
        self.patch.write_text("--- a/bench.goose\n+++ b/bench.goose\n@@ -1 +1 @@\n-fn main() { print(42); }\n+fn main() { print(43); }\n")
        self.no_tools_env = dict(os.environ, GOOSEW="/no-compiler", WTIME_AOT="/no-runtime")

    def assert_cli_error(self, args, fragment):
        p = run_vg(*args, cwd=self.root, env=self.no_tools_env)
        self.assertEqual((p.returncode, p.stdout), (2, ""), p.stderr)
        self.assertIn(fragment, p.stderr)

    def test_help_keeps_executes_and_lists_new_modes(self):
        p = run_vg("--help", cwd=self.root)
        self.assertEqual((p.returncode, p.stderr), (0, ""))
        self.assertIn("EXECUTES", p.stdout)
        for flag in (
            "--compare-file", "--patch", "--compare-git", "--head-ref",
            "--compare-flags", "--compare-goosew", "--profiles", "--args",
            "--project-dir", "--allow-regression-report",
        ):
            self.assertIn(flag, p.stdout)

    def test_parse_profiles(self):
        self.assertEqual(gate.parse_profiles("-O0,-O2"), ("-O0", "-O2"))
        self.assertEqual(gate.parse_profiles("-O2"), ("-O2",))
        self.assertEqual(gate.parse_profiles("-O0, -O1, -O2"), ("-O0", "-O1", "-O2"))
        for bad in ("", " ", "-O3", "O2", "-O0,", "-O2,-O2", "-O0,-O3"):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    gate.parse_profiles(bad)

    def test_parse_goosew_flags(self):
        self.assertEqual(gate.parse_goosew_flags(""), ())
        self.assertEqual(gate.parse_goosew_flags("   "), ())
        self.assertEqual(gate.parse_goosew_flags("--wasm-word-views"), ("--wasm-word-views",))
        self.assertEqual(
            gate.parse_goosew_flags("--wasm-sparse-stacks --wasm-stack-reserve 256M --wasm-word-views"),
            ("--wasm-sparse-stacks", "--wasm-stack-reserve", "256M", "--wasm-word-views"),
        )
        self.assertEqual(
            gate.parse_goosew_flags("--wasm-fixed-regions"),
            ("--wasm-fixed-regions",),
        )
        self.assertEqual(
            gate.parse_goosew_flags("--unsafe-no-index-checks"),
            ("--unsafe-no-index-checks",),
        )
        self.assertEqual(
            gate.parse_goosew_flags("--compiler classic"),
            ("--compiler", "classic"),
        )
        for bad in (
            "-o /tmp/out.wasm",
            "-o/tmp/out.wasm",
            "--output=/tmp/out.wasm",
            "--target native",
            "-O0",
            "-O2",
            "--run",
            "--runner wasmtime",
            "--watch",
            "--check",
            "--parse",
            "--tokens",
            "--dump",
            "--daemon",
            "--daemon-stop",
            "--cache-dir /tmp/c",
            "--wasm-deps /tmp/d",
            "--wasm-stats /tmp/s",
            "--emit-runtime /tmp/r.c",
            "--header /tmp/h.h",
            "--shared",
            "--standalone",
            "--stdlib /tmp/std",
            "--",
            "other.goose",
            "--wasm-word-views extra.goose",
            "--wasm-stack-reserve 256M extra.goose",
            "'unclosed quote",
        ):
            with self.subTest(bad=bad):
                with self.assertRaises(ValueError):
                    gate.parse_goosew_flags(bad)

    def test_cli_mode_validation_and_incompatibilities(self):
        self.assert_cli_error([], "trusted .goose")
        self.assert_cli_error([self.bench.name, "--compare-file", self.bench.name, self.other.name],
                              "do not pass a positional")
        self.assert_cli_error(["--compare-file", self.bench.name, self.other.name, "--diff"],
                              "--diff is only supported")
        self.assert_cli_error([self.bench.name, "--patch", self.patch.name, "--diff"],
                              "--diff is only supported")
        self.assert_cli_error([self.bench.name, "--compare-git", "HEAD", "--diff"],
                              "--diff is only supported")
        self.assert_cli_error([self.bench.name, "--compare-flags", "", "--unsafe-no-index-checks", "--diff"],
                              "--diff is only supported")
        self.assert_cli_error([self.bench.name, "--compare-goosew", "/bin/true", "/bin/true", "--diff"],
                              "--diff is only supported")
        self.assert_cli_error([self.bench.name, "--diff", "--allow-regression-report"],
                              "cannot be combined with --diff")
        self.assert_cli_error([self.bench.name, "--head-ref", "HEAD"], "--head-ref requires --compare-git")
        self.assert_cli_error([self.bench.name, "--project-dir", str(self.root)],
                              "--project-dir is only supported")
        self.assert_cli_error([self.bench.name, "--patch", self.patch.name, "--compare-flags", "", "--wasm-outline"],
                              "not allowed")
        self.assert_cli_error([self.bench.name, "--profiles", "-O3"], "unsupported profile")
        self.assert_cli_error([self.bench.name, "--profiles", "-O2,-O2"], "duplicate profile")
        self.assert_cli_error([self.bench.name, "--args", "'unclosed"], "invalid --args")
        self.assert_cli_error([self.bench.name, "--compare-flags", "", "-o /tmp/evil.wasm"], "disallowed goosew flag")
        self.assert_cli_error([self.bench.name, "--compare-flags", "", "--run"], "disallowed goosew flag")
        self.assert_cli_error([self.bench.name, "--compare-flags", "", "--watch"], "disallowed goosew flag")
        self.assert_cli_error([self.bench.name, "--compare-flags", "", ""], "distinct flag sets")
        self.assert_cli_error([self.bench.name, "--compare-goosew", "/no/such/goosew", "/no/such/goosew2"],
                              "not found")
        self.assert_cli_error([self.bench.name, "--compare-git=--output=/tmp/x"],
                              "invalid git ref")
        self.assert_cli_error([self.bench.name, "--compare-git", "--output=/tmp/x"],
                              "expected one argument")
        self.assert_cli_error([self.bench.name, "--compare-git", "HEAD", "--head-ref=--exec=bad"],
                              "invalid git ref")
        self.assert_cli_error([self.bench.name, "--compare-git", "HEAD"],
                              "not inside a git repository")

    def test_patch_rejects_empty_and_path_traversal(self):
        empty = self.root / "empty.diff"
        empty.write_text("   \n")
        self.assert_cli_error([self.bench.name, "--patch", empty.name], "patch file is empty")

        traversal = self.root / "evil.diff"
        traversal.write_text("--- a/../escape.goose\n+++ b/../escape.goose\n@@ -0,0 +1 @@\n+x\n")
        self.assert_cli_error([self.bench.name, "--patch", traversal.name], "unsafe path in patch")

        absolute = self.root / "abs.diff"
        absolute.write_text("--- /etc/passwd\n+++ /etc/passwd\n@@ -1 +1 @@\n-a\n+b\n")
        self.assert_cli_error([self.bench.name, "--patch", absolute.name], "unsafe path in patch")


class VerifyGainDeterministicGate(unittest.TestCase):
    """Verify exact gate decisions, identical-artifact veto, and mutation guards without host noise."""

    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name).resolve()

    @staticmethod
    def _fake_build(work_root, rel_entry, profile, out_dir, name, *,
                    flags=(), goosew=None, reference=None):
        entry = work_root / rel_entry
        key = (
            entry.read_bytes()
            + b"|tree=" + gate.tree_digest(work_root).encode()
            + b"|flags=" + " ".join(flags).encode()
            + b"|goosew=" + str(goosew or "default").encode()
            + b"|prof=" + profile.encode()
        )
        elf = out_dir / f"{name}.elf"
        elf.write_bytes(key)
        return gate.Build(elf, gate.digest(b"wasm:" + key), gate.digest(b"elf:" + key))

    def test_compare_file_pass_fail_and_allow_regression_report(self):
        a = self.root / "a.goose"
        b = self.root / "b.goose"
        a.write_text("fn main() { print(1); }\n")
        b.write_text("fn main() { print(1 + 0); }\n")

        def fast_sample(pair, rounds, *, program, wanted):
            rows = [(100.0, 88.0)] * rounds
            return dict(
                rounds=rounds,
                cpu=gate.measure.paired_stats(rows),
                **gate.measure.paired_stats(rows),
            ), (b"1\n", b"")

        def slow_sample(pair, rounds, *, program, wanted):
            rows = [(100.0, 108.0)] * rounds
            return dict(
                rounds=rounds,
                cpu=gate.measure.paired_stats(rows),
                **gate.measure.paired_stats(rows),
            ), (b"1\n", b"")

        with patch.object(gate, "build_entry", side_effect=self._fake_build), \
                patch.object(gate, "_probe_wasm_deps", return_value=([], None)), \
                patch.object(gate.measure, "collect", side_effect=fast_sample):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = gate.main(["--compare-file", str(a), str(b), "--profiles", "-O2"])
            self.assertEqual(rc, 0)
            self.assertIn("passed", buf.getvalue())
            self.assertIn("median 100.0->88.0 ms (-12.0%)", buf.getvalue())

        with patch.object(gate, "build_entry", side_effect=self._fake_build), \
                patch.object(gate, "_probe_wasm_deps", return_value=([], None)), \
                patch.object(gate.measure, "collect", side_effect=slow_sample):
            buf1, buf2 = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(buf1):
                self.assertEqual(gate.main(["--compare-file", str(a), str(b), "--profiles", "-O2"]), 1)
            with contextlib.redirect_stdout(buf2):
                self.assertEqual(
                    gate.main(["--compare-file", str(a), str(b), "--profiles", "-O2", "--allow-regression-report"]),
                    0,
                )
            self.assertIn("gain unconfirmed", buf1.getvalue())
            self.assertIn("gain unconfirmed", buf2.getvalue())

    def test_compare_modes_reject_identical_builds_even_with_fast_samples(self):
        bench = self.root / "bench.goose"
        bench.write_text("fn main() { print(1); }\n")

        def same_build(work_root, rel_entry, profile, out_dir, name, *,
                       flags=(), goosew=None, reference=None):
            elf = out_dir / f"{name}.elf"
            elf.write_bytes(b"same")
            return gate.Build(elf, gate.digest(b"same-wasm"), gate.digest(b"same-elf"))

        def fast_sample(pair, rounds, *, program, wanted):
            rows = [(100.0, 50.0)] * rounds
            return dict(
                rounds=rounds,
                cpu=gate.measure.paired_stats(rows),
                **gate.measure.paired_stats(rows),
            ), (b"1\n", b"")

        with patch.object(gate, "build_entry", side_effect=same_build), \
                patch.object(gate, "_probe_wasm_deps", return_value=([], None)), \
                patch.object(gate.measure, "collect", side_effect=fast_sample):
            report = gate.check_compare_flags(bench, "", "--wasm-outline", 32, profiles=("-O2",))
        self.assertFalse(report["passed"])
        self.assertEqual(report["checks"][0]["identical"], ["wasm", "elf"])
        self.assertTrue(all(g["passed"] for g in report["checks"][0]["groups"]))

    def test_source_mutation_during_measurement_is_rejected(self):
        a = self.root / "a.goose"
        b = self.root / "b.goose"
        a.write_text("fn main() { print(1); }\n")
        b.write_text("fn main() { print(1 + 0); }\n")

        def mutating_sample(pair, rounds, *, program, wanted):
            b.write_text("fn main() { print(2); }\n")
            rows = [(100.0, 88.0)] * rounds
            return dict(
                rounds=rounds,
                cpu=gate.measure.paired_stats(rows),
                **gate.measure.paired_stats(rows),
            ), (b"1\n", b"")

        with patch.object(gate, "build_entry", side_effect=self._fake_build), \
                patch.object(gate, "_probe_wasm_deps", return_value=([], None)), \
                patch.object(gate.measure, "collect", side_effect=mutating_sample):
            with self.assertRaisesRegex(ValueError, "changed during measurement"):
                gate.check_compare_file(a, b, 32, profiles=("-O2",))


class VerifyGainEndToEnd(unittest.TestCase):
    """Real compilation and execution tests via bin/goose-tools verify-gain."""

    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name).resolve()

    def _assert_valid_report(self, report, *, expected_mode, expected_profiles, expected_checks):
        self.assertEqual(report["mode"], expected_mode)
        self.assertEqual(report["profiles"], expected_profiles)
        self.assertEqual(len(report["checks"]), expected_checks)
        for check in report["checks"]:
            self.assertEqual(len(check["groups"]), 4)
            self.assertEqual(check["exit_code"], 0)
            self.assertEqual(len(check["stdout_sha256"]), 64)
            for kind in ("wasm", "elf"):
                self.assertEqual(len(check["before_" + kind]), 64)
                self.assertEqual(len(check["after_" + kind]), 64)
            for group in check["groups"]:
                self.assertEqual(len(group["median_ms"]), 2)
                self.assertEqual(len(group["p90_ms"]), 2)
                self.assertEqual(len(group["halves"]), 2)
                self.assertEqual(sum(h["pairs"] for h in group["halves"]), group["pairs"])

    def test_compare_file_json_text_and_identical(self):
        a = self.root / "before.goose"
        b = self.root / "after.goose"
        a.write_text(BENCH_A)
        b.write_text(BENCH_B)
        before_bytes, after_bytes = a.read_bytes(), b.read_bytes()

        p = run_vg("--compare-file", a.name, b.name, "--profiles", "-O2", "--json", cwd=self.root)
        self.assertIn(p.returncode, (0, 1), p.stderr)
        self.assertEqual(p.stderr, "")
        report = json.loads(p.stdout)
        self._assert_valid_report(report, expected_mode="compare-file",
                                  expected_profiles=["-O2"], expected_checks=1)
        self.assertEqual(report["passed"], p.returncode == 0)
        self.assertEqual(report["checks"][0]["identical"], [])
        self.assertEqual(report["before_sha256"], gate.digest(before_bytes))
        self.assertEqual(report["after_sha256"], gate.digest(after_bytes))
        self.assertEqual(a.read_bytes(), before_bytes)
        self.assertEqual(b.read_bytes(), after_bytes)

        # Text output includes profiles, output digest, medians, p90, and split halves.
        text_run = run_vg("--compare-file", a.name, b.name, "--profiles", "-O2",
                          "--allow-regression-report", cwd=self.root)
        self.assertEqual((text_run.returncode, text_run.stderr), (0, ""))
        self.assertIn("mode: compare-file", text_run.stdout)
        self.assertIn("profiles: -O2", text_run.stdout)
        self.assertIn("output verified (exit 0): stdout sha256=", text_run.stdout)
        self.assertIn("elapsed original-first:", text_run.stdout)
        self.assertIn("cpu edited-first:", text_run.stdout)
        self.assertIn("halves [h1=", text_run.stdout)

        # Identical source files must be rejected as identical compiled output.
        c = self.root / "copy.goose"
        c.write_bytes(before_bytes)
        ident = run_vg("--compare-file", a.name, c.name, "--profiles", "-O2", "--json", cwd=self.root)
        self.assertEqual((ident.returncode, ident.stderr), (1, ""))
        ident_report = json.loads(ident.stdout)
        self.assertFalse(ident_report["passed"])
        self.assertEqual(ident_report["checks"][0]["identical"], ["wasm", "elf"])

    def test_patch_multifile_imports_and_embed_file(self):
        proj = self.root / "proj"
        (proj / "src/sub").mkdir(parents=True)
        (proj / "src/data.txt").write_text("seed-123")
        helper = proj / "src/sub/calc.goose"
        helper_v1 = """\
fn compute(n: i64, seed: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, seed);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 5 + seed) % 251;
        for i in 512 {
            total += a[i];
        }
    }
    return total;
}
"""
        helper_v2 = """\
fn compute(n: i64, seed: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, seed);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 5 + seed) % 251;
        var acc = 0;
        for i in 512 {
            acc += a[i];
        }
        total += acc;
    }
    return total;
}
"""
        helper.write_text(helper_v1)
        entry = proj / "src/main.goose"
        entry.write_text("""\
import os;
import sub.calc;

const TAG: const u8[:] = embed_file("data.txt");

fn main() {
    var buf: u8[>..] = [];
    assert(read_stdin(buf, 1) && buf.len == 1);
    let seed = (buf[0] as i64) + TAG.len;
    print(compute(2500, seed));
}
""")
        # Create a standard git unified diff (-p1) modifying ONLY src/sub/calc.goose.
        p_file = self.root / "opt.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            (t / "src/sub").mkdir(parents=True)
            git(t, "init", "-q")
            (t / "src/sub/calc.goose").write_text(helper_v1)
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "init")
            (t / "src/sub/calc.goose").write_text(helper_v2)
            p_file.write_text(git(t, "diff").stdout)

        case_a = self.root / "in_a.bin"
        case_b = self.root / "in_b.bin"
        case_a.write_bytes(b"A")
        case_b.write_bytes(b"B")

        res = run_vg(
            str(entry), "--patch", str(p_file), "--project-dir", str(proj),
            "--input", str(case_a), "--input", str(case_b),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        report = json.loads(res.stdout)
        self._assert_valid_report(report, expected_mode="patch",
                                  expected_profiles=["-O2"], expected_checks=2)
        self.assertEqual(report["patched_files"], ["src/sub/calc.goose"])
        self.assertEqual(len(report["inputs"]), 2)
        self.assertEqual(len({i["stdout_sha256"] for i in report["inputs"]}), 2)
        self.assertEqual([c["input"] for c in report["checks"]], [0, 1])
        self.assertTrue(all(c["identical"] == [] for c in report["checks"]))
        # Original project files must remain completely untouched.
        self.assertEqual(helper.read_text(), helper_v1)

        # Also test a -p0 unified diff relative to entry's directory without --project-dir.
        p0_file = self.root / "opt_p0.diff"
        p0_text = p_file.read_text().replace("a/src/", "").replace("b/src/", "")
        p0_text = "\n".join(line for line in p0_text.splitlines() if not line.startswith("diff --git ")) + "\n"
        p0_file.write_text(p0_text)
        res_p0 = run_vg(
            str(entry), "--patch", str(p0_file),
            "--input", str(case_a),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res_p0.returncode, res_p0.stderr), (0, ""), res_p0.stderr)
        rep_p0 = json.loads(res_p0.stdout)
        self.assertEqual(rep_p0["patched_files"], ["sub/calc.goose"])
        self.assertEqual(rep_p0["inputs"][0]["stdout_sha256"], report["inputs"][0]["stdout_sha256"])
        self.assertEqual(helper.read_text(), helper_v1)

    def test_compare_git_working_tree_and_head_ref(self):
        repo = self.root / "repo"
        (repo / "src/sub").mkdir(parents=True)
        git(repo, "init", "-q")
        helper = repo / "src/sub/calc.goose"
        entry = repo / "src/main.goose"
        entry.write_text("""\
import sub.calc;
fn main() {
    print(compute(2500));
}
""")
        v1 = """\
fn compute(n: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 3 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    return total;
}
"""
        v2 = """\
fn compute(n: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 3 + 1) % 251;
        var acc = 0;
        for i in 512 { acc += a[i]; }
        total += acc;
    }
    return total;
}
"""
        helper.write_text(v1)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v1")
        git(repo, "tag", "base")

        helper.write_text(v2)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v2")
        git(repo, "tag", "v2")

        # 1) Compare base against current working tree (uncommitted edit with same output).
        v3_same = v2.replace("acc += a[i];", "acc = acc + a[i];")
        helper.write_text(v3_same)
        status_before = git(repo, "status", "--porcelain").stdout

        res_wt = run_vg(
            "src/main.goose", "--compare-git", "base",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res_wt.returncode, res_wt.stderr), (0, ""), res_wt.stderr)
        rep_wt = json.loads(res_wt.stdout)
        self._assert_valid_report(rep_wt, expected_mode="compare-git",
                                  expected_profiles=["-O2"], expected_checks=1)
        self.assertEqual(rep_wt["base_ref"], "base")
        self.assertEqual(rep_wt["head_ref"], "working-tree")
        self.assertIsNone(rep_wt["head_commit"])
        self.assertEqual(len(rep_wt["base_commit"]), 40)
        self.assertEqual(rep_wt["checks"][0]["identical"], [])
        self.assertEqual(git(repo, "status", "--porcelain").stdout, status_before)

        # 2) Break working tree output, then verify --head-ref v2 strictly uses git archive of v2
        #    while comparing against the dirty working tree fails with exit 2 output mismatch!
        helper.write_text(v2.replace("return total;", "return total + 1;"))
        res_head = run_vg(
            "src/main.goose", "--compare-git", "base", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res_head.returncode, res_head.stderr), (0, ""), res_head.stderr)
        rep_head = json.loads(res_head.stdout)
        self.assertEqual(rep_head["head_ref"], "v2")
        self.assertEqual(len(rep_head["head_commit"]), 40)
        self.assertNotEqual(rep_head["base_commit"], rep_head["head_commit"])
        self.assertEqual(rep_head["stdout_sha256"], rep_wt["stdout_sha256"])

        res_bad = run_vg(
            "src/main.goose", "--compare-git", "base",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res_bad.returncode, res_bad.stdout), (2, ""))
        self.assertIn("identical, nonempty stdout", res_bad.stderr)

    def test_compare_flags_profiles_and_identical_flag_veto(self):
        bench = self.root / "flags_bench.goose"
        bench.write_text(BENCH_A)

        # -O2 only with "" vs "--unsafe-no-index-checks"
        res = run_vg(
            bench.name, "--compare-flags", "", "--unsafe-no-index-checks",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self._assert_valid_report(rep, expected_mode="compare-flags",
                                  expected_profiles=["-O2"], expected_checks=1)
        self.assertEqual(rep["flags_before"], [])
        self.assertEqual(rep["flags_after"], ["--unsafe-no-index-checks"])
        self.assertEqual(rep["checks"][0]["identical"], [])

        # Both -O0 and -O2 with "--wasm-fixed-regions" vs "--wasm-sparse-stacks"
        res_both = run_vg(
            bench.name, "--compare-flags", "--wasm-fixed-regions", "--wasm-sparse-stacks",
            "--profiles", "-O0,-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res_both.returncode, res_both.stderr), (0, ""), res_both.stderr)
        rep_both = json.loads(res_both.stdout)
        self._assert_valid_report(rep_both, expected_mode="compare-flags",
                                  expected_profiles=["-O0", "-O2"], expected_checks=2)
        self.assertEqual([c["profile"] for c in rep_both["checks"]], ["-O0", "-O2"])
        self.assertTrue(all(c["identical"] == [] for c in rep_both["checks"]))
        self.assertEqual(rep_both["checks"][0]["stdout_sha256"], rep_both["checks"][1]["stdout_sha256"])

        # Default already uses fixed regions -> identical compiled output fails the gate.
        res_same = run_vg(
            bench.name, "--compare-flags", "", "--wasm-fixed-regions",
            "--profiles", "-O2", "--json",
            cwd=self.root,
        )
        self.assertEqual((res_same.returncode, res_same.stderr), (1, ""))
        rep_same = json.loads(res_same.stdout)
        self.assertFalse(rep_same["passed"])
        self.assertEqual(rep_same["checks"][0]["identical"], ["wasm", "elf"])

    def test_compare_goosew_end_to_end(self):
        # Resolve the cached pinned goosew binary and wrap it as two distinct compilers.
        stage = self.root / "toolchain"
        stage.mkdir()
        real_goosew = subprocess.check_output(
            ["bash", "-c", f'source "{ROOT}/toolchain.sh"; goose_tools_compilers "{stage}" cached >&2; printf "%s" "$goosew_bin"'],
            cwd=ROOT, text=True,
        ).strip()
        self.assertTrue(Path(real_goosew).is_file())

        wrap_a = self.root / "goosew-old"
        wrap_b = self.root / "goosew-new"
        wrap_a.write_text(
            "#!/usr/bin/env bash\n"
            'if [[ "${1-}" == "--version" ]]; then echo "goosew-test-old 1.0"; exit 0; fi\n'
            f'exec "{real_goosew}" "$@"\n'
        )
        wrap_b.write_text(
            "#!/usr/bin/env bash\n"
            'if [[ "${1-}" == "--version" ]]; then echo "goosew-test-new 2.0"; exit 0; fi\n'
            f'exec "{real_goosew}" --unsafe-no-index-checks "$@"\n'
        )
        for w in (wrap_a, wrap_b):
            w.chmod(w.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)

        # Include `import std;` to also exercise stdlib filtering through wrapper scripts.
        bench = self.root / "upgrade.goose"
        bench.write_text("import std;\n" + BENCH_A)

        res = run_vg(
            bench.name, "--compare-goosew", str(wrap_a), str(wrap_b),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self._assert_valid_report(rep, expected_mode="compare-goosew",
                                  expected_profiles=["-O2"], expected_checks=1)
        self.assertEqual(rep["goosew_before"]["version"], "goosew-test-old 1.0")
        self.assertEqual(rep["goosew_after"]["version"], "goosew-test-new 2.0")
        self.assertNotEqual(rep["goosew_before"]["sha256"], rep["goosew_after"]["sha256"])
        self.assertEqual(rep["checks"][0]["identical"], [])

    def test_args_forwarding_and_output_mismatch_rejection(self):
        # Program reads guest args (including a --flag) AND argv[0] AND stdin.
        # Identical argv[0] ("benchmark") ensures both sides agree even when observing args()[0].
        src_a = """\
import os;
import std;

fn main() {
    let argv = args();
    assert(argv.len == 3 && argv[1] == "--mul");
    let mul = (argv[2][0] - '0') as i64;
    var buf: u8[>..] = [];
    assert(read_stdin(buf, 1) && buf.len == 1);
    var a: i64[>..] = [];
    a.resize(512, (buf[0] as i64) * mul);
    var total = argv[0].len;
    for it in 2500 {
        a[it % 512] = (it * 5 + mul) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        src_b = src_a.replace("for i in 512 { total += a[i]; }",
                              "var acc = 0; for i in 512 { acc += a[i]; } total += acc;")
        a = self.root / "args_a.goose"
        b = self.root / "args_b.goose"
        a.write_text(src_a)
        b.write_text(src_b)
        inp = self.root / "seed.bin"
        inp.write_bytes(b"X")

        res = run_vg(
            "--compare-file", a.name, b.name,
            "--args", "--mul 3", "--input", inp.name,
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["args"], ["--mul", "3"])
        self.assertEqual(len(rep["inputs"]), 1)
        self.assertEqual(rep["checks"][0]["identical"], [])

        # Output mismatch MUST exit 2 even with --allow-regression-report.
        bad_out = self.root / "bad_out.goose"
        bad_out.write_text(src_b.replace("print(total);", "print(total + 1);"))
        p_out = run_vg(
            "--compare-file", a.name, bad_out.name,
            "--args", "--mul 3", "--input", inp.name,
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((p_out.returncode, p_out.stdout), (2, ""))
        self.assertIn("identical, nonempty stdout", p_out.stderr)

        # Non-empty stderr MUST exit 2 even with --allow-regression-report.
        bad_err = self.root / "bad_err.goose"
        bad_err.write_text(src_b.replace("print(total);", 'write_stderr("warn\\n"); print(total);'))
        p_err = run_vg(
            "--compare-file", a.name, bad_err.name,
            "--args", "--mul 3", "--input", inp.name,
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((p_err.returncode, p_err.stdout), (2, ""))
        self.assertIn("identical, nonempty stdout", p_err.stderr)

        # Non-zero exit status MUST exit 2 even with --allow-regression-report.
        bad_rc = self.root / "bad_rc.goose"
        bad_rc.write_text(src_b.replace("print(total);", "print(total); exit(1);"))
        p_rc = run_vg(
            "--compare-file", a.name, bad_rc.name,
            "--args", "--mul 3", "--input", inp.name,
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((p_rc.returncode, p_rc.stdout), (2, ""))
        self.assertIn("exited 1", p_rc.stderr)

    def test_backward_compatible_default_lint_mode(self):
        bench = self.root / "copies.goose"
        source = (ROOT / "tests/performance/benchmarks/copies.goose").read_bytes()
        bench.write_bytes(source.replace(b"32768", b"1024"))
        inp = self.root / "busy.bin"
        inp.write_bytes(b"x")

        res = run_vg(
            bench.name, "--input", inp.name, "--profiles", "-O2",
            "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["mode"], "lint")
        self.assertEqual(rep["profiles"], ["-O2"])
        self.assertEqual(rep["contexts"], "all")
        self.assertEqual(len(rep["edits"]), 2)
        self.assertEqual(len(rep["checks"]), 5)
        self.assertEqual(bench.read_bytes(), source.replace(b"32768", b"1024"))


if __name__ == "__main__":
    unittest.main()
