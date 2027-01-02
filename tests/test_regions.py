"""Tests for `goose-tools regions` Wasm data-region & stack profiler/tuner."""
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import unittest

from client import ROOT, TOOL


def run_regions(*args, cwd=ROOT, timeout=180):
    proc = subprocess.run(
        [str(TOOL), "regions", *[str(a) for a in args]],
        cwd=cwd,
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    return proc.returncode, proc.stdout, proc.stderr


class Regions(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="goose-test-regions-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def write_src(self, name, content):
        path = self.root / name
        path.write_text(content, encoding="utf-8")
        return path

    def test_help_states_execution_safety(self):
        code, out, err = run_regions("--help")
        self.assertEqual((code, err), (0, ""))
        self.assertIn("EXECUTES", out)
        self.assertIn("--compare-modes", out)
        self.assertIn("--write-profile", out)
        self.assertIn("--headroom", out)
        self.assertIn("--json", out)
        self.assertIn("lint", out.lower())

    def test_single_region_scales_with_input_and_aggregates_max(self):
        src = self.write_src(
            "single.goose",
            """
import os;
var payload: u8[>..] = [];
fn main() {
    read_stdin(payload);
    var checksum: i64 = 0;
    for i in 0..payload.len {
        checksum += payload[i] as i64;
    }
    print(payload.len, checksum);
}
""".lstrip(),
        )
        small_in = self.root / "small.bin"
        large_in = self.root / "large.bin"
        small_in.write_bytes(b"A" * 120)
        large_in.write_bytes(b"B" * 4800)

        code1, out1, err1 = run_regions("--input", small_in, "--json", src)
        self.assertEqual(code1, 0, err1)
        r1 = json.loads(out1)

        code2, out2, err2 = run_regions("--input", large_in, "--json", src)
        self.assertEqual(code2, 0, err2)
        r2 = json.loads(out2)

        p1 = {r["label"]: r for r in r1["regions"]}
        p2 = {r["label"]: r for r in r2["regions"]}
        self.assertIn("payload", p1)
        self.assertEqual(p1["payload"]["type"], "u8[>..]")
        self.assertEqual(p1["payload"]["peak_bytes"], 120)
        self.assertEqual(p2["payload"]["peak_bytes"], 4800)
        self.assertGreater(p2["payload"]["peak_bytes"], p1["payload"]["peak_bytes"])

        # Repeating --input must aggregate the per-region maximum across inputs.
        code3, out3, err3 = run_regions("--input", small_in, "--input", large_in, "--json", src)
        self.assertEqual(code3, 0, err3)
        r3 = json.loads(out3)
        p3 = {r["label"]: r for r in r3["regions"]}
        self.assertEqual(len(r3["inputs"]), 2)
        self.assertEqual(p3["payload"]["peak_bytes"], 4800)
        self.assertTrue(r3["recommendations"]["fixed_regions_validated"])
        self.assertTrue(r3["recommendations"]["sparse_stacks_validated"])

    def test_multi_region_attribution_headroom_and_compare_modes(self):
        src = self.write_src(
            "multi.goose",
            """
struct Record {
    id: i64,
    score: f64,
}

root struct Store {
    nums: i64[>..],
    tags: u8[>..],
}

var st: Store = Store { nums: [], tags: [] };
var recs: Record[>..] = [];
var unused_buf: u8[>..] = [];

fn work(n: i64) -> i64 {
    var local_buf: i64[>..] = [];
    for i in 0..n {
        st.nums.push(i * 3);
        local_buf.push(i + 1);
    }
    for i in 0..(n * 2) {
        st.tags.push((65 + (i % 26)) as u8);
    }
    for i in 0..(n / 5) {
        recs.push(Record { id: i, score: i * 1.5 });
    }
    var total: i64 = 0;
    for i in 0..local_buf.len {
        total += local_buf[i] + st.nums[i];
    }
    return total + st.tags.len + recs.len + unused_buf.len;
}

fn main() {
    print(work(4000));
}
""".lstrip(),
        )
        prof_path = self.root / "multi.prof"
        code, out, err = run_regions(
            "--headroom", "50",
            "--compare-modes",
            "--write-profile", prof_path,
            "--json",
            src,
        )
        self.assertEqual(code, 0, err)
        report = json.loads(out)

        self.assertEqual(report["opt"], "-O2")
        self.assertEqual(report["headroom_pct"], 50.0)
        summary = report["summary"]
        self.assertEqual(summary["region_count"], 5)
        self.assertEqual(summary["global_regions"], 4)
        self.assertEqual(summary["stack_regions"], 1)
        self.assertEqual(summary["measurement_mode"], "fixed-regions")

        by_label = {r["label"]: r for r in report["regions"]}
        self.assertEqual(by_label["st.nums"]["peak_bytes"], 4000 * 8)
        self.assertEqual(by_label["st.nums"]["type"], "i64[>..]")
        self.assertEqual(by_label["st.nums"]["kind"], "global")
        self.assertEqual(by_label["st.nums"]["target_bytes"], int(4000 * 8 * 1.5))

        self.assertEqual(by_label["st.tags"]["peak_bytes"], 8000)
        self.assertEqual(by_label["st.tags"]["type"], "u8[>..]")

        self.assertEqual(by_label["recs"]["peak_bytes"], 800 * 16)
        self.assertEqual(by_label["recs"]["type"], "Record[>..]")

        self.assertEqual(by_label["unused_buf"]["peak_bytes"], 0)
        self.assertEqual(by_label["unused_buf"]["status"], "unused")
        self.assertIn("unused", by_label["unused_buf"]["flags"])

        # Local stack array returns to 0 live bytes at exit while retaining peak high-water.
        self.assertIn("work::local_buf", by_label)
        self.assertEqual(by_label["work::local_buf"]["kind"], "stack")
        self.assertEqual(by_label["work::local_buf"]["peak_bytes"], 4000 * 8)
        self.assertEqual(by_label["work::local_buf"]["live_bytes_at_exit"], 0)

        # Underutilized/oversized warnings must be emitted.
        self.assertTrue(any("underutilized" in w for w in report["warnings"]))

        # Written profile must exist and contain valid <id> <weight> pairs for all regions.
        self.assertTrue(prof_path.is_file())
        prof_lines = [ln.strip() for ln in prof_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
        self.assertEqual(len(prof_lines), 5)
        for i, ln in enumerate(prof_lines):
            parts = ln.split()
            self.assertEqual(len(parts), 2)
            self.assertEqual(int(parts[0]), i)
            self.assertGreaterEqual(int(parts[1]), 0)

        # Recommendations must be validated.
        rec = report["recommendations"]
        self.assertTrue(rec["fixed_regions_validated"])
        self.assertTrue(rec["sparse_stacks_validated"])
        self.assertEqual(rec["sparse_stack_reserve"], "128K")

        # --compare-modes must cover all 4 modes with identical stdout hashes.
        modes = {m["mode"]: m for m in report["modes"]}
        self.assertEqual(
            set(modes.keys()),
            {"fixed-regions", "fixed-regions-tuned", "sparse-stacks", "multi-memory"},
        )
        baseline_hash = report["inputs"][0]["stdout_sha256"]
        for name, m in modes.items():
            self.assertEqual(m["status"], "ok", f"mode {name} failed: {m}")
            self.assertTrue(m["output_matched"], f"mode {name} mismatched output")
            self.assertEqual(m["stdout_sha256"], [baseline_hash])
            self.assertGreater(m["wasm_bytes"], 0)
            self.assertGreater(m["elf_bytes"], 0)
            self.assertGreater(m["peak_rss_bytes"], 0)
            self.assertGreaterEqual(m["elapsed_ms"], 0.0)
            self.assertGreaterEqual(m["cpu_ms"], 0.0)
        self.assertGreater(modes["multi-memory"]["memory_count"], 1)

        # Human-readable report format check.
        code_txt, out_txt, err_txt = run_regions("--compare-modes", src)
        self.assertEqual(code_txt, 0, err_txt)
        self.assertIn("Regions profile:", out_txt)
        self.assertIn("st.nums", out_txt)
        self.assertIn("work::local_buf", out_txt)
        self.assertIn("Recommendations:", out_txt)
        self.assertIn("fixed-regions-tuned", out_txt)
        self.assertIn("multi-memory", out_txt)

    def test_skewed_overflow_and_tuned_profile_recovery(self):
        # 550,000 * 8 = 4.4 MiB exceeds default equal fixed capacity (~3.2 MiB for 4 regions)
        # but fits comfortably inside the tuned 16 MiB fixed-regions profile (~8 MiB for region 0).
        src = self.write_src(
            "skewed.goose",
            """
var big: i64[>..] = [];
var tiny_a: u8[>..] = [];
var tiny_b: u8[>..] = [];
var tiny_c: u8[>..] = [];

fn main() {
    for i in 0..550000 {
        big.push(i);
    }
    tiny_a.push(1);
    tiny_b.push(2);
    tiny_c.push(3);
    print(big.len + tiny_a.len + tiny_b.len + tiny_c.len);
}
""".lstrip(),
        )
        prof = self.root / "skewed.prof"
        code, out, err = run_regions("--write-profile", prof, "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)

        self.assertTrue(report["summary"]["default_fixed_overflowed"])
        self.assertIn(report["summary"]["measurement_mode"], ("fixed-regions-expanded", "sparse-stacks"))

        big = report["regions"][0]
        self.assertEqual(big["label"], "big")
        self.assertEqual(big["peak_bytes"], 550000 * 8)
        self.assertEqual(big["status"], "overflowed")
        self.assertIn("overflowed", big["flags"])
        self.assertGreater(big["tuned_capacity_bytes"], big["target_bytes"])
        self.assertGreater(big["tuned_capacity_bytes"], big["capacity_bytes"] * 2)

        rec = report["recommendations"]
        self.assertTrue(rec["fixed_regions_validated"])
        self.assertTrue(rec["sparse_stacks_validated"])
        self.assertEqual(rec["sparse_stack_reserve"], "8M")
        self.assertTrue(prof.is_file())

        # Independently compile and run the written profile directly with cached goosew + wtime-aot.
        verify_script = (
            "set -euo pipefail\n"
            "stage=$(mktemp -d)\n"
            "trap 'rm -rf -- \"$stage\"' EXIT\n"
            "source ./toolchain.sh\n"
            "goose_tools_compilers \"$stage\" cached >&2\n"
            "\"$goosew_bin\" \"$1\" --target wasm-direct --wasm-bundled-host "
            "--wasm-fixed-regions --wasm-region-profile \"$2\" -O2 -o \"$stage/out.wasm\"\n"
            "\"$wtime_bin\" \"$stage/out.wasm\" --backend x64 -o \"$stage/out.elf\"\n"
            "\"$stage/out.elf\"\n"
        )
        proc = subprocess.run(
            ["bash", "-c", verify_script, "verify", str(src), str(prof)],
            cwd=ROOT,
            capture_output=True,
            timeout=120,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr.decode("utf-8", "replace"))
        self.assertEqual(proc.stdout.decode("utf-8").strip(), "550003")
        self.assertEqual(
            hashlib.sha256(proc.stdout).hexdigest(),
            report["inputs"][0]["stdout_sha256"],
        )

    def test_near_exhaustion_flag(self):
        # 360,000 * 8 = 2.88 MiB out of ~3.2 MiB default fixed capacity (~86%) -> near-exhaustion!
        src = self.write_src(
            "near_full.goose",
            """
var hot: i64[>..] = [];
var a: u8[>..] = [];
var b: u8[>..] = [];
var c: u8[>..] = [];

fn main() {
    for i in 0..360000 {
        hot.push(i);
    }
    a.push(1);
    b.push(2);
    c.push(3);
    print(hot.len);
}
""".lstrip(),
        )
        code, out, err = run_regions("--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        self.assertFalse(report["summary"]["default_fixed_overflowed"])
        hot = report["regions"][0]
        self.assertEqual(hot["label"], "hot")
        self.assertEqual(hot["status"], "near-exhaustion")
        self.assertIn("near-exhaustion", hot["flags"])
        self.assertGreaterEqual(hot["utilization_pct"], 80.0)
        self.assertTrue(any("near exhaustion" in w for w in report["warnings"]))

    def test_args_early_exit_and_o0_profile(self):
        src = self.write_src(
            "args_exit.goose",
            """
import os;
var sink: u8[>..] = [];
fn main() {
    let a = args();
    for i in 0..a.len {
        sink.append(a[i]);
    }
    print(a.len, sink.len);
    exit(0);
}
""".lstrip(),
        )
        code, out, err = run_regions("--opt", "-O0", "--args", "--flag alpha beta", "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        self.assertEqual(report["opt"], "-O0")
        self.assertEqual(report["args"], ["--flag", "alpha", "beta"])
        by_label = {r["label"]: r for r in report["regions"]}
        self.assertIn("sink", by_label)
        self.assertGreater(by_label["sink"]["peak_bytes"], len("--flagalphabeta"))
        self.assertTrue(report["recommendations"]["fixed_regions_validated"])
        self.assertTrue(report["recommendations"]["sparse_stacks_validated"])

    def test_zero_region_scalar_program(self):
        src = self.write_src(
            "scalar.goose",
            """
fn main() {
    var acc: i64 = 0;
    for i in 0..100 {
        acc += i;
    }
    print(acc);
}
""".lstrip(),
        )
        prof = self.root / "scalar.prof"
        code, out, err = run_regions("--compare-modes", "--write-profile", prof, "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        self.assertEqual(report["summary"]["region_count"], 0)
        self.assertEqual(report["summary"]["measurement_mode"], "none")
        self.assertTrue(report["recommendations"]["sparse_stacks_validated"])
        modes = {m["mode"]: m for m in report["modes"]}
        self.assertEqual(set(modes.keys()), {"fixed-regions", "sparse-stacks", "multi-memory"})
        for m in modes.values():
            self.assertEqual(m["status"], "ok")
            self.assertTrue(m["output_matched"])
        self.assertEqual(prof.read_text(encoding="utf-8"), "")

    def test_error_handling(self):
        # Missing file.
        code, _, err = run_regions(self.root / "missing.goose")
        self.assertEqual(code, 2)
        self.assertTrue(err.strip())

        # Non-.goose file.
        txt = self.root / "not_goose.txt"
        txt.write_text("hello", encoding="utf-8")
        code, _, _ = run_regions(txt)
        self.assertEqual(code, 2)

        # Negative headroom.
        valid = self.write_src("ok.goose", "fn main() { print(1); }\n")
        code, _, _ = run_regions("--headroom", "-5", valid)
        self.assertEqual(code, 2)

        # Invalid --opt.
        code, _, _ = run_regions("--opt", "-O3", valid)
        self.assertEqual(code, 2)

        # Missing --input file.
        code, _, _ = run_regions("--input", self.root / "no_input.bin", valid)
        self.assertEqual(code, 2)

        # Compile error in Goose source.
        broken = self.write_src("broken.goose", "fn main() { unknown_ident(); }\n")
        code, _, err = run_regions(broken)
        self.assertEqual(code, 2)
        self.assertIn("goosew failed", err)

        # Runtime non-zero exit code.
        fail_rt = self.write_src("fail_rt.goose", "import os;\nfn main() { exit(7); }\n")
        code, _, err = run_regions(fail_rt)
        self.assertEqual(code, 2)
        self.assertIn("exited 7", err)


if __name__ == "__main__":
    unittest.main()
