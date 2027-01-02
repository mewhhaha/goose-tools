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

    def test_parse_patch_strip_level_detection(self):
        # Standard git a/ b/ prefixed patch -> strip 1.
        p1 = (
            b"diff --git a/sub/a.goose b/sub/a.goose\n"
            b"--- a/sub/a.goose\n"
            b"+++ b/sub/a.goose\n"
            b"@@ -1,2 +1,2 @@\n"
            b"--- fake header inside hunk\n"
            b"+++ fake header inside hunk\n"
            b" keep\n"
        )
        self.assertEqual(gate._parse_patch_paths(p1), ([Path("sub/a.goose")], 1, set()))

        # Unprefixed -p0 patch -> strip 0 (never misclassified as -p1).
        p0 = (
            b"--- sub/a.goose\n"
            b"+++ sub/a.goose\n"
            b"@@ -1 +1 @@\n"
            b"-old\n"
            b"+new\n"
        )
        self.assertEqual(gate._parse_patch_paths(p0), ([Path("sub/a.goose")], 0, set()))

        # Unprefixed -p0 patch inside a directory literally named "a/".
        p0_dir_a = (
            b"--- a/helper.goose\n"
            b"+++ a/helper.goose\n"
            b"@@ -1 +1 @@\n"
            b"-old\n"
            b"+new\n"
        )
        self.assertEqual(gate._parse_patch_paths(p0_dir_a), ([Path("a/helper.goose")], 0, set()))

        # Git binary patch with spaces in filename (no ---/+++ headers).
        bin_spaces = (
            b"diff --git a/assets/my seed.bin b/assets/my seed.bin\n"
            b"index 1111111..2222222 100644\n"
            b"GIT binary patch\n"
            b"literal 2\n"
            b"JcmZQz00031000^Q\n\n"
            b"literal 0\n"
            b"HcmV?d00001\n"
        )
        self.assertEqual(gate._parse_patch_paths(bin_spaces), ([Path("assets/my seed.bin")], 1, set()))

        # Git binary deletion with spaces records deleted path.
        bin_del = (
            b"diff --git a/assets/old seed.bin b/assets/old seed.bin\n"
            b"deleted file mode 100644\n"
            b"index 1111111..0000000\n"
            b"GIT binary patch\n"
            b"literal 0\n"
            b"HcmV?d00001\n\n"
            b"literal 2\n"
            b"JcmZQz00031000^Q\n"
        )
        self.assertEqual(
            gate._parse_patch_paths(bin_del),
            ([Path("assets/old seed.bin")], 1, {"assets/old seed.bin"}),
        )

        # Git binary rename with spaces uses rename from/to headers.
        bin_rename = (
            b"diff --git a/assets/old name.bin b/assets/new name.bin\n"
            b"similarity index 100%\n"
            b"rename from assets/old name.bin\n"
            b"rename to assets/new name.bin\n"
        )
        self.assertEqual(
            gate._parse_patch_paths(bin_rename),
            ([Path("assets/old name.bin"), Path("assets/new name.bin")], 1, {"assets/old name.bin"}),
        )

        # Git --no-prefix binary patch with spaces.
        bin_noprefix = (
            b"diff --git assets/my seed.bin assets/my seed.bin\n"
            b"index 1111111..2222222 100644\n"
            b"GIT binary patch\n"
            b"literal 2\n"
            b"JcmZQz00031000^Q\n"
        )
        self.assertEqual(gate._parse_patch_paths(bin_noprefix), ([Path("assets/my seed.bin")], 0, set()))

        # Regression for P1 #1: --no-prefix binary deletion of a/seed.bin and addition of b/seed.bin
        # MUST keep strip level 0 (never misclassified as -p1).
        bin_noprefix_del_a = (
            b"diff --git a/seed.bin a/seed.bin\n"
            b"deleted file mode 100644\n"
            b"index 1111111..0000000\n"
            b"GIT binary patch\n"
            b"literal 0\n"
            b"HcmV?d00001\n\n"
            b"literal 2\n"
            b"JcmZQz00031000^Q\n"
        )
        self.assertEqual(
            gate._parse_patch_paths(bin_noprefix_del_a),
            ([Path("a/seed.bin")], 0, {"a/seed.bin"}),
        )

        bin_noprefix_add_b = (
            b"diff --git b/seed.bin b/seed.bin\n"
            b"new file mode 100644\n"
            b"index 0000000..2222222\n"
            b"GIT binary patch\n"
            b"literal 2\n"
            b"JcmZQz00031000^Q\n\n"
            b"literal 0\n"
            b"HcmV?d00001\n"
        )
        self.assertEqual(
            gate._parse_patch_paths(bin_noprefix_add_b),
            ([Path("b/seed.bin")], 0, set()),
        )

        # Mixed a/b-prefixed and unprefixed headers must be rejected.
        mixed = (
            b"--- a/one.goose\n"
            b"+++ b/one.goose\n"
            b"@@ -1 +1 @@\n"
            b"-x\n"
            b"+y\n"
            b"--- two.goose\n"
            b"+++ two.goose\n"
            b"@@ -1 +1 @@\n"
            b"-x\n"
            b"+y\n"
        )
        with self.assertRaisesRegex(ValueError, "mixes"):
            gate._parse_patch_paths(mixed)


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

    def test_compare_git_ignores_working_tree_ignored_sources(self):
        # Regression for P1 #1: an ignored working-tree std.goose must never leak into
        # archived Git revisions (with --head-ref or against working tree).
        repo = self.root / "ignored_repo"
        (repo / "src").mkdir(parents=True)
        git(repo, "init", "-q")
        (repo / ".gitignore").write_text("src/std.goose\n")
        entry = repo / "src/main.goose"
        v1 = """\
import std;
fn main() {
    var a: u8[>..] = [];
    a.resize(512, 9);
    a[17] = 2;
    var total = 0;
    for it in 2500 {
        a[it % 512] = ((it % 7) + 2) as! u8;
        total += min(a) as i64;
    }
    print(total);
}
"""
        v2 = """\
import std;
fn main() {
    var a: u8[>..] = [];
    a.resize(512, 9);
    a[17] = 2;
    var total = 0;
    for it in 2500 {
        a[it % 512] = ((it % 7) + 2) as! u8;
        let m = min(a);
        total += (m as i64) + 0;
    }
    print(total);
}
"""
        entry.write_text(v1)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v1")
        git(repo, "tag", "v1")

        entry.write_text(v2)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v2")
        git(repo, "tag", "v2")

        # Baseline digest with clean working tree.
        clean = run_vg(
            "src/main.goose", "--compare-git", "v1", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((clean.returncode, clean.stderr), (0, ""), clean.stderr)
        clean_sha = json.loads(clean.stdout)["stdout_sha256"]

        # Drop an ignored src/std.goose that hijacks min() to return 99.
        (repo / "src/std.goose").write_text("fn min(s: const u8[:]) -> u8 { return 99; }\n")

        # Pure ref-to-ref comparison must completely ignore the working tree's src/std.goose.
        with_ignored = run_vg(
            "src/main.goose", "--compare-git", "v1", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((with_ignored.returncode, with_ignored.stderr), (0, ""), with_ignored.stderr)
        self.assertEqual(json.loads(with_ignored.stdout)["stdout_sha256"], clean_sha)

        # Working-tree comparison must also never copy ignored src/std.goose into archived v1 or staged tree.
        wt = run_vg(
            "src/main.goose", "--compare-git", "v1",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((wt.returncode, wt.stderr), (0, ""), wt.stderr)
        self.assertEqual(json.loads(wt.stdout)["stdout_sha256"], clean_sha)

    def test_compare_file_project_dir_preserves_after_imports(self):
        # Regression for P1 #2: --compare-file with --project-dir must compile before/main.goose
        # against before/helper.goose and after/main.goose against after/helper.goose.
        proj = self.root / "two_variants"
        (proj / "before").mkdir(parents=True)
        (proj / "after").mkdir(parents=True)
        entry_src = "import helper;\nfn main() { print(compute(2500)); }\n"
        (proj / "before/main.goose").write_text(entry_src)
        (proj / "after/main.goose").write_text(entry_src)
        (proj / "before/helper.goose").write_text("""\
fn compute(n: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    return total;
}
""")
        (proj / "after/helper.goose").write_text("""\
fn compute(n: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 5 + 1) % 251;
        var acc = 0;
        for i in 512 { acc += a[i]; }
        total += acc;
    }
    return total;
}
""")
        res = run_vg(
            "--compare-file", str(proj / "before/main.goose"), str(proj / "after/main.goose"),
            "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        # Entry bytes are identical, so distinct Wasm/ELF proves after/helper.goose was imported!
        self.assertEqual(rep["before_sha256"], rep["after_sha256"])
        self.assertEqual(rep["checks"][0]["identical"], [])

        # Confirm changing after/helper.goose output triggers an exit-2 output mismatch.
        (proj / "after/helper.goose").write_text(
            (proj / "after/helper.goose").read_text().replace("return total;", "return total + 1;")
        )
        bad = run_vg(
            "--compare-file", str(proj / "before/main.goose"), str(proj / "after/main.goose"),
            "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((bad.returncode, bad.stdout), (2, ""))
        self.assertIn("identical, nonempty stdout", bad.stderr)

    def test_patch_unprefixed_strip_level_does_not_hit_root_file(self):
        # Regression for P1 #3: an unprefixed (-p0) patch targeting sub/a.goose must NOT
        # try -p1 first and mistakenly strip "sub/" to patch a root-level a.goose.
        proj = self.root / "p0_collision"
        (proj / "sub").mkdir(parents=True)
        shared_v1 = """\
fn compute(n: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    return total;
}
"""
        shared_v2 = shared_v1.replace(
            "for i in 512 { total += a[i]; }",
            "var acc = 0;\n        for i in 512 { acc += a[i]; }\n        total += acc;",
        )
        # Put identical content at BOTH root a.goose and sub/a.goose.
        (proj / "a.goose").write_text(shared_v1)
        (proj / "sub/a.goose").write_text(shared_v1)
        entry = proj / "main.goose"
        entry.write_text("import sub.a;\nfn main() { print(compute(2500)); }\n")

        # Unprefixed -p0 patch targeting sub/a.goose specifically.
        p0_patch = self.root / "sub_only.diff"
        p0_patch.write_text(
            "--- sub/a.goose\n"
            "+++ sub/a.goose\n"
            "@@ -5,3 +5,5 @@\n"
            "         a[it % 512] = (it * 5 + 1) % 251;\n"
            "-        for i in 512 { total += a[i]; }\n"
            "+        var acc = 0;\n"
            "+        for i in 512 { acc += a[i]; }\n"
            "+        total += acc;\n"
            "     }\n"
        )
        res = run_vg(
            str(entry), "--patch", str(p0_patch), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["patched_files"], ["sub/a.goose"])
        self.assertEqual(rep["checks"][0]["identical"], [])
        self.assertEqual((proj / "a.goose").read_text(), shared_v1)
        self.assertEqual((proj / "sub/a.goose").read_text(), shared_v1)

    def test_patch_stages_newly_introduced_embed_file_asset(self):
        # Regression for P2 #4: a patch that introduces embed_file("assets/seed.txt")
        # must stage the existing project asset into tree_b without mutating project_dir.
        proj = self.root / "embed_patch"
        (proj / "assets").mkdir(parents=True)
        (proj / "assets/seed.txt").write_bytes(b"12345")
        entry = proj / "main.goose"
        v1 = """\
fn main() {
    var a: i64[>..] = [];
    a.resize(512, 5);
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        v2 = """\
const SEED: const u8[:] = embed_file("assets/seed.txt");
fn main() {
    var a: i64[>..] = [];
    a.resize(512, SEED.len);
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        entry.write_text(v1)
        p_file = self.root / "add_embed.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            git(t, "init", "-q")
            (t / "main.goose").write_text(v1)
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "v1")
            (t / "main.goose").write_text(v2)
            p_file.write_text(git(t, "diff").stdout)

        res = run_vg(
            str(entry), "--patch", str(p_file), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["patched_files"], ["main.goose"])
        self.assertEqual(rep["checks"][0]["identical"], [])
        self.assertEqual(entry.read_text(), v1)

        # Patch referencing an asset escaping project_dir must be rejected explicitly.
        outside = self.root / "secret.txt"
        outside.write_bytes(b"12345")
        v_bad = v2.replace("assets/seed.txt", "../secret.txt")
        bad_patch = self.root / "escape_embed.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            git(t, "init", "-q")
            (t / "main.goose").write_text(v1)
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "v1")
            (t / "main.goose").write_text(v_bad)
            bad_patch.write_text(git(t, "diff").stdout)

        bad_res = run_vg(
            str(entry), "--patch", str(bad_patch), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((bad_res.returncode, bad_res.stdout), (2, ""))
        self.assertIn("escapes project root", bad_res.stderr)

    def test_compare_git_preserves_safe_symlinks_and_rejects_escaping_symlinks(self):
        # Regression for P2 #5: safe in-tree relative symlinks are preserved in archives
        # and working trees, while escaping symlinks fail explicitly instead of being skipped.
        repo = self.root / "sym_repo"
        (repo / "src").mkdir(parents=True)
        (repo / "vendor").mkdir(parents=True)
        git(repo, "init", "-q")

        vendor_helper = repo / "vendor/helper.goose"
        h_v1 = """\
fn compute(n: i64) -> i64 {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in n {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    return total;
}
"""
        h_v2 = h_v1.replace(
            "for i in 512 { total += a[i]; }",
            "var acc = 0;\n        for i in 512 { acc += a[i]; }\n        total += acc;",
        )
        vendor_helper.write_text(h_v1)
        os.symlink("../vendor/helper.goose", repo / "src/helper.goose")
        (repo / "src/main.goose").write_text("import helper;\nfn main() { print(compute(2500)); }\n")
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v1")
        git(repo, "tag", "v1")

        vendor_helper.write_text(h_v2)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v2")
        git(repo, "tag", "v2")

        # Both ref-to-ref and working-tree comparisons preserve the safe in-tree symlink.
        res_ref = run_vg(
            "src/main.goose", "--compare-git", "v1", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res_ref.returncode, res_ref.stderr), (0, ""), res_ref.stderr)
        self.assertEqual(json.loads(res_ref.stdout)["checks"][0]["identical"], [])

        res_wt = run_vg(
            "src/main.goose", "--compare-git", "v1",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res_wt.returncode, res_wt.stderr), (0, ""), res_wt.stderr)
        self.assertEqual(json.loads(res_wt.stdout)["checks"][0]["identical"], [])

        # An escaping symlink tracked in Git (or working tree) must fail explicitly with exit 2.
        outside = self.root / "outside_std.goose"
        outside.write_text("fn compute(n: i64) -> i64 { return 0; }\n")
        (repo / "src/helper.goose").unlink()
        os.symlink("../../outside_std.goose", repo / "src/helper.goose")

        bad_wt = run_vg(
            "src/main.goose", "--compare-git", "v1",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((bad_wt.returncode, bad_wt.stdout), (2, ""))
        self.assertIn("unsafe symlink", bad_wt.stderr)

        git(repo, "add", "src/helper.goose")
        git(repo, "commit", "-q", "-m", "escaping")
        git(repo, "tag", "bad")
        bad_ref = run_vg(
            "src/main.goose", "--compare-git", "v1", "--head-ref", "bad",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((bad_ref.returncode, bad_ref.stdout), (2, ""))
        self.assertIn("unsafe symlink", bad_ref.stderr)

    def test_compare_git_head_ref_without_checked_out_entry(self):
        # Regression for P2 #6: --compare-git BASE --head-ref HEAD must work even when
        # the entry file (and its directory) no longer exist in the current checkout.
        repo = self.root / "removed_entry_repo"
        (repo / "legacy").mkdir(parents=True)
        git(repo, "init", "-q")
        target = repo / "legacy/bench.goose"
        target.write_text(BENCH_A)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v1")
        git(repo, "tag", "v1")

        target.write_text(BENCH_B)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v2")
        git(repo, "tag", "v2")

        git(repo, "rm", "-rq", "legacy")
        git(repo, "commit", "-q", "-m", "remove legacy")
        self.assertFalse(target.exists())
        self.assertFalse((repo / "legacy").exists())

        # From inside the repo, without legacy/bench.goose checked out.
        res = run_vg(
            "legacy/bench.goose", "--compare-git", "v1", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["file"], "legacy/bench.goose")
        self.assertEqual(rep["checks"][0]["identical"], [])

        # Also from outside the repo using --project-dir.
        res_ext = run_vg(
            "legacy/bench.goose", "--compare-git", "v1", "--head-ref", "v2",
            "--project-dir", str(repo),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res_ext.returncode, res_ext.stderr), (0, ""), res_ext.stderr)
        self.assertEqual(json.loads(res_ext.stdout)["stdout_sha256"], rep["stdout_sha256"])

    def test_lint_mode_uses_constant_argv0(self):
        # Regression for P2 #7: default lint mode must pass the same constant argv[0]
        # to original.elf and variant-*.elf (both with and without --args).
        bench = self.root / "lint_argv0.goose"
        bench.write_text("""\
import os;

fn copy_once(data: u8[256], k: i64) -> i64 {
    var a: u8[..256] = [];
    for i in data.len {
        a.push(data[i]);
    }
    return (a[k % 256] as i64) + a.len;
}

fn main() {
    let argv = args();
    var data: u8[256] = [42; 256];
    var total = 0;
    for it in 2048 {
        data[it % 256] = (it % 251) as! u8;
        total += copy_once(data, it);
    }
    print(argv[0], argv.len, total);
}
""")
        # Without --args: previously original.elf vs variant-01.elf printed different argv[0]
        # and failed with exit 2 output mismatch.
        res_plain = run_vg(
            bench.name, "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res_plain.returncode, res_plain.stderr), (0, ""), res_plain.stderr)
        rep_plain = json.loads(res_plain.stdout)
        self.assertEqual(rep_plain["mode"], "lint")
        self.assertEqual(len(rep_plain["edits"]), 1)

        # With --args: argv[0] stays identical and guest args are forwarded after --.
        res_args = run_vg(
            bench.name, "--args", "--tag hello", "--profiles", "-O2",
            "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res_args.returncode, res_args.stderr), (0, ""), res_args.stderr)
        rep_args = json.loads(res_args.stdout)
        self.assertEqual(rep_args["args"], ["--tag", "hello"])
        self.assertNotEqual(rep_args["stdout_sha256"], rep_plain["stdout_sha256"])

    def test_patch_preserves_asset_deletion(self):
        # Regression for P1 #1: if a patch deletes an embedded asset, _stage_referenced_assets
        # must NEVER resurrect it from project_root.
        proj = self.root / "del_asset_proj"
        (proj / "assets").mkdir(parents=True)
        (proj / "assets/seed.txt").write_bytes(b"12345")
        entry = proj / "main.goose"
        src = """\
const SEED: const u8[:] = embed_file("assets/seed.txt");
fn main() {
    var a: i64[>..] = [];
    a.resize(512, SEED.len);
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        entry.write_text(src)
        del_patch = self.root / "delete_asset.diff"
        del_patch.write_text(
            "diff --git a/assets/seed.txt b/assets/seed.txt\n"
            "deleted file mode 100644\n"
            "--- a/assets/seed.txt\n"
            "+++ /dev/null\n"
            "@@ -1 +0,0 @@\n"
            "-12345\n"
            "\\ No newline at end of file\n"
        )
        res = run_vg(
            str(entry), "--patch", str(del_patch), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        # Compilation of tree_b MUST fail because assets/seed.txt was deleted by the patch.
        self.assertEqual((res.returncode, res.stdout), (2, ""))
        self.assertIn("cannot open embedded file", res.stderr)
        # Original file on disk stays untouched.
        self.assertTrue((proj / "assets/seed.txt").is_file())

    def test_compare_git_head_ref_ignores_checkout_entry_symlink(self):
        # Regression for P1 #2: when --head-ref is given, a symlink at the checked-out entry
        # filename (main.goose -> other.goose or -> outside) must NOT redirect the archived path.
        repo = self.root / "sym_entry_repo"
        repo.mkdir()
        git(repo, "init", "-q")
        main_p = repo / "main.goose"
        other_p = repo / "other.goose"
        main_p.write_text(BENCH_A)
        other_p.write_text(BENCH_A.replace("print(work(2500));", "print(work(2500) + 99);"))
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v1")
        git(repo, "tag", "v1")

        main_p.write_text(BENCH_B)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v2")
        git(repo, "tag", "v2")

        clean = run_vg(
            "main.goose", "--compare-git", "v1", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((clean.returncode, clean.stderr), (0, ""), clean.stderr)
        expected_sha = json.loads(clean.stdout)["stdout_sha256"]

        # Replace checked-out main.goose with a symlink to other.goose (which prints a different value).
        main_p.unlink()
        os.symlink("other.goose", main_p)
        sym_res = run_vg(
            "main.goose", "--compare-git", "v1", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((sym_res.returncode, sym_res.stderr), (0, ""), sym_res.stderr)
        sym_rep = json.loads(sym_res.stdout)
        self.assertEqual(sym_rep["file"], "main.goose")
        self.assertEqual(sym_rep["stdout_sha256"], expected_sha)
        self.assertEqual(sym_rep["checks"][0]["identical"], [])

        # Even a symlink pointing outside the repo must still compare archived main.goose!
        outside = self.root / "outside_target.goose"
        outside.write_text("fn main() { print(1); }\n")
        main_p.unlink()
        os.symlink(str(outside), main_p)
        ext_sym = run_vg(
            str(main_p), "--compare-git", "v1", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((ext_sym.returncode, ext_sym.stderr), (0, ""), ext_sym.stderr)
        ext_rep = json.loads(ext_sym.stdout)
        self.assertEqual(ext_rep["file"], "main.goose")
        self.assertEqual(ext_rep["stdout_sha256"], expected_sha)

    def test_compare_file_external_after_preserves_project_dir_import_context(self):
        # Regression for P2 #3: when before is inside --project-dir (src/main.goose) and
        # after is outside --project-dir, stage after at src/main.goose so sibling imports resolve.
        proj = self.root / "ext_replace_proj"
        (proj / "src").mkdir(parents=True)
        (proj / "src/helper.goose").write_text("""\
fn step(x: i64) -> i64 { return (x * 5 + 1) % 251; }
""")
        before_file = proj / "src/main.goose"
        before_file.write_text("""\
import helper;
fn main() {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in 2500 {
        a[it % 512] = step(it);
        for i in 512 { total += a[i]; }
    }
    print(total);
}
""")
        # Place replacement OUTSIDE proj!
        ext_dir = self.root / "external_candidates"
        ext_dir.mkdir()
        after_file = ext_dir / "candidate.goose"
        after_file.write_text("""\
import helper;
fn main() {
    var a: i64[>..] = [];
    a.resize(512, 3);
    var total = 0;
    for it in 2500 {
        a[it % 512] = step(it);
        var acc = 0;
        for i in 512 { acc += a[i]; }
        total += acc;
    }
    print(total);
}
""")
        res = run_vg(
            "--compare-file", str(before_file), str(after_file),
            "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["checks"][0]["identical"], [])

    def test_patch_embedded_asset_scan_ignores_unrelated_goose_files(self):
        # Regression for P2 #4: unrelated .goose files with escaping embed_file() literals
        # must NOT break --patch on a benchmark that does not import them.
        proj = self.root / "unrelated_scan_proj"
        (proj / "src").mkdir(parents=True)
        (proj / "unused").mkdir(parents=True)
        (proj / "unused/other.goose").write_text(
            'const ESCAPE: const u8[:] = embed_file("../../nonexistent_outside.txt");\n'
            'fn main() { print(ESCAPE.len); }\n'
        )
        entry = proj / "src/main.goose"
        entry.write_text(BENCH_A)
        p_file = self.root / "bench_opt.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            (t / "src").mkdir()
            git(t, "init", "-q")
            (t / "src/main.goose").write_text(BENCH_A)
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "v1")
            (t / "src/main.goose").write_text(BENCH_B)
            p_file.write_text(git(t, "diff").stdout)

        res = run_vg(
            str(entry), "--patch", str(p_file), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        self.assertEqual(json.loads(res.stdout)["checks"][0]["identical"], [])

    def test_patch_and_working_tree_handle_embed_file_expressions(self):
        # Regression for P2 #5: parenthesized expressions, trailing commas, and chained const
        # aliases in embed_file(...) must be staged in --patch AND in --compare-git working tree.
        proj = self.root / "expr_embed_proj"
        (proj / "assets").mkdir(parents=True)
        (proj / "assets/seed.txt").write_bytes(b"12345")
        entry = proj / "main.goose"
        v1 = """\
fn main() {
    var a: i64[>..] = [];
    a.resize(512, 5);
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        v2 = """\
const A = "assets/seed.txt";
const B = (A);
const S1: const u8[:] = embed_file(("assets/seed.txt"));
const S2: const u8[:] = embed_file("assets/seed.txt",);
const S3: const u8[:] = embed_file((B),);
fn main() {
    var a: i64[>..] = [];
    a.resize(512, (S1.len + S2.len + S3.len) / 3);
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        entry.write_text(v1)
        p_file = self.root / "expr_embed.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            git(t, "init", "-q")
            (t / "main.goose").write_text(v1)
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "v1")
            (t / "main.goose").write_text(v2)
            p_file.write_text(git(t, "diff").stdout)

        res = run_vg(
            str(entry), "--patch", str(p_file), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        self.assertEqual(json.loads(res.stdout)["checks"][0]["identical"], [])

        # Also test --compare-git working tree where assets/seed.txt is git-ignored.
        repo = self.root / "expr_git_repo"
        (repo / "assets").mkdir(parents=True)
        git(repo, "init", "-q")
        (repo / ".gitignore").write_text("assets/seed.txt\n")
        (repo / "main.goose").write_text(v1)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "base")
        git(repo, "tag", "base")
        (repo / "assets/seed.txt").write_bytes(b"12345")
        (repo / "main.goose").write_text(v2)

        res_git = run_vg(
            "main.goose", "--compare-git", "base",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res_git.returncode, res_git.stderr), (0, ""), res_git.stderr)
        self.assertEqual(json.loads(res_git.stdout)["checks"][0]["identical"], [])

    def test_patch_applies_git_binary_patch_with_spaces(self):
        # Regression for P2 #6: real `git diff --binary` modifying a binary file whose path
        # contains spaces must be parsed, staged, and applied cleanly.
        proj = self.root / "bin_space_proj"
        (proj / "assets").mkdir(parents=True)
        bin_asset = proj / "assets/my seed.bin"
        bin_v1 = bytes([0, 1, 2, 3, 5])
        bin_v2 = bytes([0, 1, 2, 3, 4, 5])
        bin_asset.write_bytes(bin_v1)
        src_v1 = """\
const DATA: const u8[:] = embed_file("assets/my seed.bin");
fn main() {
    var a: i64[>..] = [];
    a.resize(512, DATA[4] as i64);
    var total = 0;
    for it in 2500 {
        a[it % 512] = ((it * 5 + 1) + (DATA[it % DATA.len] as i64)) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        src_v2 = """\
const DATA: const u8[:] = embed_file("assets/my seed.bin");
fn main() {
    var a: i64[>..] = [];
    a.resize(512, DATA[5] as i64);
    var total = 0;
    for it in 2500 {
        let idx = if it % 5 == 4 { 5 } else { it % 5 };
        a[it % 512] = ((it * 5 + 1) + (DATA[idx] as i64)) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        entry = proj / "main.goose"
        entry.write_text(src_v1)

        p_file = self.root / "bin_space.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            (t / "assets").mkdir()
            git(t, "init", "-q")
            (t / "assets/my seed.bin").write_bytes(bin_v1)
            (t / "main.goose").write_text(src_v1)
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "v1")
            (t / "assets/my seed.bin").write_bytes(bin_v2)
            (t / "main.goose").write_text(src_v2)
            p_file.write_text(git(t, "diff", "--binary").stdout)

        res = run_vg(
            str(entry), "--patch", str(p_file), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["patched_files"], ["assets/my seed.bin", "main.goose"])
        self.assertEqual(rep["checks"][0]["identical"], [])
        self.assertEqual(bin_asset.read_bytes(), bin_v1)

    def test_compare_git_stages_ignored_target_of_referenced_asset_symlink(self):
        # Regression for P2 #7: a tracked asset symlink `assets/ref.txt -> seed.txt` whose
        # target is git-ignored must stage `assets/seed.txt` for working-tree comparisons,
        # while still refusing ignored `.goose` symlink targets when allow_source=False.
        repo = self.root / "asset_sym_repo"
        (repo / "assets").mkdir(parents=True)
        git(repo, "init", "-q")
        (repo / ".gitignore").write_text("assets/seed.txt\nsrc/std.goose\n")
        v1 = """\
fn main() {
    var a: i64[>..] = [];
    a.resize(512, 5);
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        v2 = """\
const SEED: const u8[:] = embed_file("assets/ref.txt");
fn main() {
    var a: i64[>..] = [];
    a.resize(512, SEED.len);
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        os.symlink("seed.txt", repo / "assets/ref.txt")
        (repo / "main.goose").write_text(v1)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "base")
        git(repo, "tag", "base")

        # Create the git-ignored target assets/seed.txt and update main.goose in working tree.
        (repo / "assets/seed.txt").write_bytes(b"12345")
        (repo / "main.goose").write_text(v2)

        res = run_vg(
            "main.goose", "--compare-git", "base",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        self.assertEqual(json.loads(res.stdout)["checks"][0]["identical"], [])

        # Unit check: allow_source=False must NOT stage an ignored `.goose` symlink target.
        with tempfile.TemporaryDirectory() as tmp:
            stage_root = Path(tmp) / "stage"
            (stage_root / "assets").mkdir(parents=True)
            (repo / "src").mkdir(exist_ok=True)
            (repo / "src/std.goose").write_text("fn bogus() {}\n")
            os.symlink("../src/std.goose", stage_root / "assets/src_link.txt")
            staged = {}
            gate._ensure_asset_and_symlink_targets(
                repo, stage_root, Path("assets/src_link.txt"),
                allow_source=False, deleted_paths=set(), staged_sources=staged,
            )
            self.assertFalse((stage_root / "src/std.goose").exists())
            self.assertEqual(staged, {})

    def test_patch_noprefix_binary_deletion_preserves_p0_strip_level(self):
        # Regression for P1 #1 (end-to-end): --no-prefix binary deletion of a/seed.bin must use -p0
        # so it deletes a/seed.bin (and fails compilation when main embeds a/seed.bin) rather than
        # stripping a/ and deleting root seed.bin.
        proj = self.root / "noprefix_bin_del"
        (proj / "a").mkdir(parents=True)
        payload = bytes([0, 1, 2, 3, 4])
        (proj / "seed.bin").write_bytes(payload)
        (proj / "a/seed.bin").write_bytes(payload)
        entry = proj / "main.goose"
        entry.write_text("""\
const DATA: const u8[:] = embed_file("a/seed.bin");
fn main() {
    var a: i64[>..] = [];
    a.resize(512, DATA.len);
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
""")
        p_file = self.root / "del_a_seed.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            (t / "a").mkdir()
            git(t, "init", "-q")
            (t / "a/seed.bin").write_bytes(payload)
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "v1")
            (t / "a/seed.bin").unlink()
            p_file.write_text(git(t, "diff", "--binary", "--no-prefix").stdout)

        res = run_vg(
            str(entry), "--patch", str(p_file), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stdout), (2, ""))
        self.assertIn("cannot open embedded file", res.stderr)
        self.assertTrue((proj / "a/seed.bin").is_file())
        self.assertTrue((proj / "seed.bin").is_file())

    def test_patch_follows_relative_dot_and_local_from_imports(self):
        # Regression for P2 #2 & #3: _reachable_goose_files and --patch must follow
        # `import .helper;` (relative to importing file) AND `import util from "./dept";`
        # (including transitive package-root imports inside ./dept).
        proj = self.root / "imports_pkg_proj"
        (proj / "sub").mkdir(parents=True)
        (proj / "dept/inner").mkdir(parents=True)
        (proj / "sub/rel_seed.txt").write_bytes(bytes([3, 3, 3]))
        (proj / "dept/inner/pkg_seed.txt").write_bytes(bytes([2, 2]))

        (proj / "sub/helper.goose").write_text("fn rel_val(k: i64) -> i64 { return 3 + (k - k); }\n")
        (proj / "sub/mod.goose").write_text("import .helper;\nfn get_rel(k: i64) -> i64 { return rel_val(k); }\n")
        (proj / "dept/inner/leaf.goose").write_text("fn pkg_val(k: i64) -> i64 { return 2 + (k - k); }\n")
        (proj / "dept/util.goose").write_text("import inner.leaf;\nfn get_pkg(k: i64) -> i64 { return pkg_val(k); }\n")
        entry = proj / "main.goose"
        entry.write_text("""\
import sub.mod;
import util from "./dept";

fn main() {
    var a: i64[>..] = [];
    a.resize(512, 5);
    var total = 0;
    for it in 2500 {
        a[it % 512] = ((it * 5 + 1) + get_rel(it) + get_pkg(it)) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
""")
        # Patch BOTH sub/helper.goose (via `import .helper`) and dept/inner/leaf.goose
        # (via `import util from "./dept"` -> `import inner.leaf`) to introduce embed_file assets.
        helper_v2 = (
            'const R: const u8[:] = embed_file("rel_seed.txt");\n'
            'fn rel_val(k: i64) -> i64 { return R[k % R.len] as i64; }\n'
        )
        leaf_v2 = (
            'const P: const u8[:] = embed_file("pkg_seed.txt");\n'
            'fn pkg_val(k: i64) -> i64 { return P[k % P.len] as i64; }\n'
        )
        p_file = self.root / "rel_and_pkg_embed.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            (t / "sub").mkdir()
            (t / "dept/inner").mkdir(parents=True)
            git(t, "init", "-q")
            (t / "sub/helper.goose").write_text((proj / "sub/helper.goose").read_text())
            (t / "dept/inner/leaf.goose").write_text((proj / "dept/inner/leaf.goose").read_text())
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "v1")
            (t / "sub/helper.goose").write_text(helper_v2)
            (t / "dept/inner/leaf.goose").write_text(leaf_v2)
            p_file.write_text(git(t, "diff").stdout)

        res = run_vg(
            str(entry), "--patch", str(p_file), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["patched_files"], ["dept/inner/leaf.goose", "sub/helper.goose"])
        self.assertEqual(rep["checks"][0]["identical"], [])

    def test_scan_handles_local_const_shadowing_and_const_type_annotations(self):
        # Regression for P2 #4 & #5:
        # - Function-local `const NAME = "../unrelated.txt";` must NOT overwrite module-level NAME.
        # - `const`-qualified type annotations (`x: const u8[:]`, `-> const u8[:]`) must NOT skip embed_file().
        proj = self.root / "const_scope_proj"
        (proj / "assets").mkdir(parents=True)
        (proj / "assets/seed.txt").write_bytes(b"12345")
        entry = proj / "main.goose"
        v1 = """\
fn check_slice(x: const u8[:]) -> i64 {
    return x.len;
}
fn main() {
    var a: i64[>..] = [];
    a.resize(512, check_slice("12345"));
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total);
}
"""
        v2 = """\
const NAME = "assets/seed.txt";
fn unrelated() -> i64 {
    const NAME = "../unrelated.txt";
    return NAME.len;
}
const DATA: const u8[:] = embed_file(NAME);
fn check_slice(x: const u8[:]) -> i64 {
    let raw = embed_file("assets/seed.txt");
    return (raw.len + x.len) / 2;
}
fn main() {
    var a: i64[>..] = [];
    a.resize(512, check_slice(DATA));
    var total = 0;
    for it in 2500 {
        a[it % 512] = (it * 5 + 1) % 251;
        for i in 512 { total += a[i]; }
    }
    print(total + unrelated() - unrelated());
}
"""
        entry.write_text(v1)
        p_file = self.root / "const_scope.diff"
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            git(t, "init", "-q")
            (t / "main.goose").write_text(v1)
            git(t, "add", ".")
            git(t, "commit", "-q", "-m", "v1")
            (t / "main.goose").write_text(v2)
            p_file.write_text(git(t, "diff").stdout)

        # Unit check on _scan_embedded_assets directly.
        with tempfile.TemporaryDirectory() as tmp:
            scan_root = Path(tmp)
            (scan_root / "main.goose").write_text(v2)
            found = gate._scan_embedded_assets(scan_root, Path("main.goose"))
            self.assertEqual(found, [(Path("main.goose"), "assets/seed.txt"),
                                     (Path("main.goose"), "assets/seed.txt")])

        # End-to-end --patch must stage assets/seed.txt and NOT error on "../unrelated.txt".
        res = run_vg(
            str(entry), "--patch", str(p_file), "--project-dir", str(proj),
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        self.assertEqual(json.loads(res.stdout)["checks"][0]["identical"], [])

    def test_compare_git_excludes_resolved_source_symlink_targets_from_assets(self):
        # Regression for P2 #6: a tracked symlink `src/helper.goose -> hidden.txt` where `hidden.txt`
        # is Git-ignored Goose source must NOT be copied back as a supplemental embedded asset.
        stage = self.root / "tc_probe"
        stage.mkdir()
        real_goosew = subprocess.check_output(
            ["bash", "-c", f'source "{ROOT}/toolchain.sh"; goose_tools_compilers "{stage}" cached >&2; printf "%s" "$goosew_bin"'],
            cwd=ROOT, text=True,
        ).strip()

        repo = self.root / "source_sym_target_repo"
        (repo / "src").mkdir(parents=True)
        git(repo, "init", "-q")
        (repo / ".gitignore").write_text("src/hidden.txt\n")
        (repo / "src/helper.goose").write_text("fn answer() -> i64 { return 42; }\n")
        (repo / "src/main.goose").write_text("import helper;\nfn main() { print(answer()); }\n")
        git(repo, "add", ".gitignore", "src/helper.goose", "src/main.goose")
        git(repo, "commit", "-q", "-m", "base")
        git(repo, "tag", "base")

        # Replace src/helper.goose in the working tree with a symlink to ignored src/hidden.txt.
        (repo / "src/helper.goose").unlink()
        (repo / "src/hidden.txt").write_text("fn answer() -> i64 { return 42; }\n")
        os.symlink("hidden.txt", repo / "src/helper.goose")

        # Unit check with real goosew: include_sources=True sees src/hidden.txt,
        # while include_sources=False excludes it completely.
        with tempfile.TemporaryDirectory() as tmp:
            all_deps, _ = gate._probe_check_deps(
                repo / "src/main.goose", Path(tmp), goosew=real_goosew, include_sources=True,
            )
            self.assertIn((repo / "src/hidden.txt").resolve(), all_deps)
            assets_only, _ = gate._probe_check_deps(
                repo / "src/main.goose", Path(tmp), goosew=real_goosew, include_sources=False,
            )
            self.assertEqual(assets_only, [])

        # End-to-end --compare-git base (working tree): base compiles cleanly, while working-tree
        # tree_b must NOT copy ignored src/hidden.txt, failing compilation of tree_b with exit 2.
        res = run_vg(
            "src/main.goose", "--compare-git", "base",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=repo,
        )
        self.assertEqual((res.returncode, res.stdout), (2, ""))

    def test_compare_git_head_ref_resolves_relative_repo_symlink_alias(self):
        # Regression for P2 #7: a relative repository alias `link/main.goose` (where `link -> repo`)
        # with `--compare-git v1 --head-ref v2` must resolve `link` to find `git_root` while keeping
        # `main.goose` independent of a checked-out symlink `repo/main.goose -> other.goose`.
        repo = self.root / "aliased_repo"
        repo.mkdir()
        git(repo, "init", "-q")
        (repo / "main.goose").write_text(BENCH_A)
        (repo / "other.goose").write_text(BENCH_A.replace("print(work(2500));", "print(work(2500) + 77);"))
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v1")
        git(repo, "tag", "v1")

        (repo / "main.goose").write_text(BENCH_B)
        git(repo, "add", ".")
        git(repo, "commit", "-q", "-m", "v2")
        git(repo, "tag", "v2")

        # Replace checked-out main.goose with a symlink to other.goose AND create outer relative alias `link -> aliased_repo`.
        (repo / "main.goose").unlink()
        os.symlink("other.goose", repo / "main.goose")
        alias = self.root / "repo_alias"
        os.symlink("aliased_repo", alias)

        res = run_vg(
            "repo_alias/main.goose", "--compare-git", "v1", "--head-ref", "v2",
            "--profiles", "-O2", "--allow-regression-report", "--json",
            cwd=self.root,
        )
        self.assertEqual((res.returncode, res.stderr), (0, ""), res.stderr)
        rep = json.loads(res.stdout)
        self.assertEqual(rep["file"], "main.goose")
        self.assertEqual(rep["checks"][0]["identical"], [])


if __name__ == "__main__":
    unittest.main()
