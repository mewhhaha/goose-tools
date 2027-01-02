"""Tests for `goose-tools regions` Wasm data-region & stack profiler/tuner."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from unittest import mock

from client import ROOT, TOOL

sys.path.insert(0, str(ROOT / "tools"))
import regions as regions_mod  # noqa: E402


def run_regions(*args, cwd=ROOT, env=None, timeout=180):
    run_env = os.environ.copy()
    if env:
        run_env.update(env)
    proc = subprocess.run(
        [str(TOOL), "regions", *[str(a) for a in args]],
        cwd=cwd,
        env=run_env,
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
        path.parent.mkdir(parents=True, exist_ok=True)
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
        self.assertEqual(p1["payload"]["sparse_peak_bytes"], 120)
        self.assertEqual(p2["payload"]["peak_bytes"], 4800)
        self.assertEqual(p2["payload"]["sparse_peak_bytes"], 4800)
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

        # Recommendations must use --compiler classic consistently and be validated.
        rec = report["recommendations"]
        self.assertTrue(rec["fixed_regions_validated"])
        self.assertTrue(rec["sparse_stacks_validated"])
        self.assertIn("--compiler", rec["fixed_regions_flags"])
        self.assertIn("classic", rec["fixed_regions_flags"])
        self.assertIn("--compiler", rec["sparse_stacks_flags"])
        self.assertIn("classic", rec["sparse_stacks_flags"])
        self.assertEqual(rec["sparse_stack_reserve"], "128K")

        # --compare-modes must cover all 4 classic modes with identical stdout+stderr hashes.
        modes = {m["mode"]: m for m in report["modes"]}
        self.assertEqual(
            set(modes.keys()),
            {"fixed-regions", "fixed-regions-tuned", "sparse-stacks", "multi-memory"},
        )
        baseline_out = report["inputs"][0]["stdout_sha256"]
        baseline_err = report["inputs"][0]["stderr_sha256"]
        for name, m in modes.items():
            self.assertEqual(m["compiler"], "goose", f"mode {name} did not use classic compiler")
            self.assertEqual(m["status"], "ok", f"mode {name} failed: {m}")
            self.assertTrue(m["output_matched"], f"mode {name} mismatched output")
            self.assertEqual(m["stdout_sha256"], [baseline_out])
            self.assertEqual(m["stderr_sha256"], [baseline_err])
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

    def test_skewed_overflow_classic_compare_and_tuned_profile_recovery(self):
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
        code, out, err = run_regions("--compare-modes", "--write-profile", prof, "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)

        self.assertTrue(report["summary"]["default_fixed_overflowed"])
        self.assertEqual(report["summary"]["measurement_mode"], "fixed-regions-expanded")

        big = report["regions"][0]
        self.assertEqual(big["label"], "big")
        self.assertEqual(big["peak_bytes"], 550000 * 8)
        self.assertEqual(big["status"], "overflowed")
        self.assertIn("overflowed", big["flags"])
        self.assertGreater(big["tuned_capacity_bytes"], big["target_bytes"])
        self.assertGreater(big["tuned_capacity_bytes"], big["capacity_bytes"] * 2)

        # In --compare-modes using consistent --compiler classic, untuned fixed-regions overflows
        # while fixed-regions-tuned, sparse-stacks, and multi-memory succeed and match output!
        modes = {m["mode"]: m for m in report["modes"]}
        self.assertEqual(modes["fixed-regions"]["compiler"], "goose")
        self.assertEqual(modes["fixed-regions"]["status"], "overflowed")
        for ok_mode in ("fixed-regions-tuned", "sparse-stacks", "multi-memory"):
            self.assertEqual(modes[ok_mode]["compiler"], "goose")
            self.assertEqual(modes[ok_mode]["status"], "ok", f"{ok_mode}: {modes[ok_mode]}")
            self.assertTrue(modes[ok_mode]["output_matched"])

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
            "--compiler classic --wasm-fixed-regions --wasm-region-profile \"$2\" -O2 -o \"$stage/out.wasm\"\n"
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

    def test_write_profile_refuses_source_and_import_aliases(self):
        dep = self.write_src(
            "helper.goose",
            """
fn double(x: i64) -> i64 { return x * 2; }
""".lstrip(),
        )
        entry = self.write_src(
            "main.goose",
            """
import helper;
var xs: i64[>..] = [];
fn main() {
    xs.push(double(21));
    print(xs[0]);
}
""".lstrip(),
        )
        entry_orig = entry.read_bytes()
        dep_orig = dep.read_bytes()

        # Symlinks and hard links aliasing entry and imported dependency.
        entry_sym = self.root / "entry_link.prof"
        entry_sym.symlink_to(entry)
        entry_hard = self.root / "entry_hard.prof"
        os.link(entry, entry_hard)

        dep_sym = self.root / "dep_link.prof"
        dep_sym.symlink_to(dep)
        dep_hard = self.root / "dep_hard.prof"
        os.link(dep, dep_hard)

        for target in (entry, entry_sym, entry_hard, dep, dep_sym, dep_hard):
            code, _, err = run_regions("--write-profile", target, entry)
            self.assertEqual(code, 2, f"expected refusal for {target}")
            self.assertIn("refusing to overwrite", err)
            self.assertEqual(entry.read_bytes(), entry_orig)
            self.assertEqual(dep.read_bytes(), dep_orig)

        # Also reject overwriting an --input file or a zero-region source file.
        scalar = self.write_src("scalar_guard.goose", "fn main() { print(1); }\n")
        scalar_orig = scalar.read_bytes()
        inp = self.root / "data.in"
        inp.write_bytes(b"keep-me")
        code_s, _, err_s = run_regions("--write-profile", scalar, scalar)
        self.assertEqual(code_s, 2)
        self.assertIn("refusing to overwrite", err_s)
        self.assertEqual(scalar.read_bytes(), scalar_orig)

        code_i, _, err_i = run_regions("--input", inp, "--write-profile", inp, scalar)
        self.assertEqual(code_i, 2)
        self.assertIn("refusing to overwrite", err_i)
        self.assertEqual(inp.read_bytes(), b"keep-me")

        # GOOSEW_COMPILER=gosling-only must not break --dump-ir dependency protection.
        code_g, _, err_g = run_regions(
            "--write-profile", dep, entry, env={"GOOSEW_COMPILER": "gosling-only"}
        )
        self.assertEqual(code_g, 2)
        self.assertIn("refusing to overwrite", err_g)
        self.assertEqual(dep.read_bytes(), dep_orig)

        # Fail closed when dependency discovery fails or returns unverifiable paths and target exists.
        # Mock get_goosew_version so this unit test never depends on a globally installed goosew on PATH.
        existing_prof = self.root / "existing.prof"
        existing_prof.write_text("keep-existing\n", encoding="utf-8")
        for bad_ir in (None, {"sources": []}, {"sources": [str(self.root / "no_such_dep.goose")]}):
            with (
                mock.patch.object(regions_mod, "get_goosew_version", return_value="mock-goosew"),
                mock.patch.object(regions_mod, "dump_ir", return_value=bad_ir),
            ):
                with self.assertRaises(RuntimeError) as ctx:
                    regions_mod.analyze_program(entry, write_profile=existing_prof)
            self.assertIn("cannot verify imported source dependencies", str(ctx.exception))
            self.assertEqual(existing_prof.read_text(encoding="utf-8"), "keep-existing\n")

    def test_sparse_stacks_sized_from_wasm64_pointer_bearing_elements(self):
        # 5,000 slices: 40,000 B in Wasm32 fixed (< 64 KiB -> would pick 128K if mis-sized),
        # but 80,000 B in Wasm64 sparse (> 64 KiB usable in 128K -> MUST pick 256K!).
        src = self.write_src(
            "slices.goose",
            """
const TAG: const u8[:] = "hello";
var items: const u8[:][>..] = [];
fn main() {
    for i in 0..5000 {
        items.push(TAG);
    }
    print(items.len);
}
""".lstrip(),
        )
        code, out, err = run_regions("--headroom", "0", "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        reg = report["regions"][0]
        self.assertEqual(reg["label"], "items")
        self.assertEqual(reg["peak_bytes"], 40000)
        self.assertEqual(reg["sparse_peak_bytes"], 80000)
        self.assertEqual(report["summary"]["max_region_peak_bytes"], 40000)
        self.assertEqual(report["summary"]["max_sparse_peak_bytes"], 80000)
        self.assertEqual(report["recommendations"]["sparse_stack_reserve"], "256K")
        self.assertTrue(report["recommendations"]["sparse_stacks_validated"])
        self.assertTrue(report["recommendations"]["fixed_regions_validated"])

    def test_guest_rss_excludes_python_parent_memory(self):
        src = self.write_src("tiny_rss.goose", "fn main() { print(7); }\n")
        code, out, err = run_regions("--compare-modes", "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        rss_meta = report["rss_measurement"]
        self.assertIn(rss_meta["backend"], ("c-wait4", "usr-bin-time", "python-fallback"))
        if rss_meta["isolated"]:
            # Native C wait4 helper (or /usr/bin/time) must keep tiny scalar guest RSS well below 5 MiB.
            for m in report["modes"]:
                self.assertEqual(m["status"], "ok")
                self.assertLess(
                    m["peak_rss_bytes"],
                    5 * 1024 * 1024,
                    f"mode {m['mode']} reported polluted RSS: {m['peak_rss_bytes']}",
                )
            self.assertLess(report["inputs"][0]["peak_rss_bytes"], 5 * 1024 * 1024)
        else:
            for m in report["modes"]:
                self.assertEqual(m["status"], "ok")
                self.assertGreater(m["peak_rss_bytes"], 0)

        # Directly verify GuestRunner native isolation (when available) while parent holds 64 MiB.
        bloat = bytearray(64 * 1024 * 1024)
        bloat[::4096] = b"x" * len(bloat[::4096])
        native_runner = regions_mod.GuestRunner(self.root)
        if native_runner.rss_isolated:
            res = native_runner.run(Path("/bin/true"), [], b"", self.root)
            self.assertEqual(res["returncode"], 0)
            self.assertLess(res["peak_rss_bytes"], 10 * 1024 * 1024)

        # Explicitly exercise the Python fallback backend without requiring native host tools.
        py_runner = regions_mod.GuestRunner(self.root, allow_c=False, allow_time=False)
        self.assertEqual(py_runner.backend, "python-fallback")
        self.assertFalse(py_runner.rss_isolated)
        py_res = py_runner.run(Path("/bin/true"), [], b"", self.root)
        self.assertEqual(py_res["returncode"], 0)
        self.assertGreater(py_res["peak_rss_bytes"], 0)
        del bloat

    def test_fixed_page_cap_and_weighted_wasm32_retry_on_skewed_127_regions(self):
        # Verify Wasm32 page upper bound matches goosew's 65535-page limit (never 65536).
        self.assertEqual(regions_mod.MAX_WASM32_PAGES, 65535)
        self.assertEqual(max(regions_mod.FIXED_MAX_PAGES_LADDER), 65535)

        # 127 global regions: region 0 pushes 4,600,000 i64s (36.8 MB > 4 GiB / 128 = 32 MiB!),
        # so equal-partition fixed regions overflow even at 65535 pages, while weighted Wasm32
        # retry seeded from Wasm64 sparse peaks succeeds and produces a validated Wasm32 profile!
        decls = ["var hot: i64[>..] = [];"] + [f"var t{i}: u8[>..] = [];" for i in range(126)]
        pushes = [f"    t{i}.push(1);" for i in range(126)]
        lens = " + ".join(["hot.len"] + [f"t{i}.len" for i in range(126)])
        body = (
            "\n".join(decls)
            + "\nfn main() {\n"
            + "    for i in 0..4600000 { hot.push(i); }\n"
            + "\n".join(pushes)
            + f"\n    print({lens});\n}}\n"
        )
        src = self.write_src("skewed_127.goose", body)
        prof = self.root / "skewed_127.prof"
        code, out, err = run_regions("--write-profile", prof, "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        s = report["summary"]
        self.assertEqual(s["region_count"], 127)
        self.assertTrue(s["default_fixed_overflowed"])
        self.assertEqual(s["measurement_mode"], "fixed-regions-weighted")
        self.assertEqual(report["regions"][0]["label"], "hot")
        self.assertEqual(report["regions"][0]["peak_bytes"], 4600000 * 8)
        self.assertEqual(report["regions"][0]["sparse_peak_bytes"], 4600000 * 8)
        rec = report["recommendations"]
        self.assertTrue(rec["fixed_regions_validated"])
        self.assertTrue(rec["sparse_stacks_validated"])
        self.assertLessEqual(rec["fixed_regions_max_pages"], 65535)
        self.assertTrue(prof.is_file())

    def test_same_named_functions_disambiguation_and_ambiguity_preservation(self):
        # Part A: Same function name AND same source line across two modules -> preserve BOTH holders.
        self.write_src(
            "mod_a.goose",
            """
fn mod_a::work(n: i64) -> i64 {
    var alpha: i64[>..] = [];
    for i in 0..n { alpha.push(i); }
    return alpha.len;
}
""".lstrip(),
        )
        self.write_src(
            "mod_b.goose",
            """
fn mod_b::work(n: i64) -> i64 {
    var beta: u8[>..] = [];
    for i in 0..n { beta.push(1); }
    return beta.len;
}
""".lstrip(),
        )
        entry_same = self.write_src(
            "same_line_main.goose",
            """
import mod_a;
import mod_b;
fn main() {
    print(mod_a::work(10) + mod_b::work(20));
}
""".lstrip(),
        )
        code, out, err = run_regions("--opt", "-O0", "--json", entry_same)
        self.assertEqual(code, 0, err)
        rep = json.loads(out)
        all_holders = [h for r in rep["regions"] for h in r["holders"]]
        holder_keys = {(h["label"], h["location"]) for h in all_holders}
        self.assertIn(("work::alpha", "mod_a.goose:2"), holder_keys)
        self.assertIn(("work::beta", "mod_b.goose:2"), holder_keys)

        # Part B: Same function name on DISTINCT lines -> disambiguate cleanly to individual owners.
        self.write_src(
            "mod_c.goose",
            """
fn mod_c::work(n: i64) -> i64 {
    var gamma: i64[>..] = [];
    for i in 0..n { gamma.push(i); }
    return gamma.len;
}
""".lstrip(),
        )
        self.write_src(
            "mod_d.goose",
            """
// padding line 1
// padding line 2
// padding line 3
fn mod_d::work(n: i64) -> i64 {
    var delta: u8[>..] = [];
    for i in 0..n { delta.push(1); }
    return delta.len;
}
""".lstrip(),
        )
        entry_diff = self.write_src(
            "diff_line_main.goose",
            """
import mod_c;
import mod_d;
fn wrap_d(n: i64) -> i64 {
    var outer: i64[>..] = [];
    outer.push(n);
    return outer.len + mod_d::work(n);
}
fn main() {
    print(mod_c::work(10) + wrap_d(20));
}
""".lstrip(),
        )
        code2, out2, err2 = run_regions("--opt", "-O0", "--json", entry_diff)
        self.assertEqual(code2, 0, err2)
        rep2 = json.loads(out2)
        # Slot 1 is ONLY reachable via wrap_d -> mod_d::work (line 5), so it must map ONLY to delta!
        slot1 = rep2["regions"][1]
        self.assertEqual(slot1["label"], "work::delta")
        self.assertEqual(slot1["location"], "mod_d.goose:5")
        self.assertEqual(len(slot1["holders"]), 1)

    def test_app_stderr_memory_limit_not_misclassified_as_capacity_overflow(self):
        # Unit checks on is_region_overflow_error, including unterminated guest stderr before abort.
        self.assertTrue(regions_mod.is_region_overflow_error(b"goose runtime error: data region exhausted (line 6)\n", 1))
        self.assertTrue(regions_mod.is_region_overflow_error(b"working...goose runtime error: data region exhausted (line 5)\n", 1))
        self.assertTrue(regions_mod.is_region_overflow_error(b"goose runtime error: data stack overflow (line 3)\n", 1))
        self.assertTrue(regions_mod.is_region_overflow_error(b"progress: 50%ResourceLimit: memory limit\n", 1))
        self.assertFalse(regions_mod.is_region_overflow_error(b"memory limit argument invalid\n", 7))
        self.assertFalse(regions_mod.is_region_overflow_error(b"memory limit argument invalid\n", 1))
        self.assertFalse(regions_mod.is_region_overflow_error(b"goose runtime error: data region exhausted\n", 7))
        self.assertFalse(regions_mod.is_region_overflow_error(b"goose runtime error: data region exhausted\n", 0))
        self.assertFalse(
            regions_mod.is_region_overflow_error(b"goose runtime error: data region exhausted\nlater app line\n", 1)
        )

        # End-to-end: guest writing unterminated stderr BEFORE overflowing a default fixed region
        # must still be recognized as capacity exhaustion and recovered cleanly!
        unterm_src = self.write_src(
            "unterm_ovf.goose",
            """
import os;
var big: i64[>..] = [];
var a: u8[>..] = [];
var b: u8[>..] = [];
var c: u8[>..] = [];
fn main() {
    write_stderr("working...");
    for i in 0..550000 { big.push(i); }
    a.push(1);
    b.push(2);
    c.push(3);
    print(big.len + a.len + b.len + c.len);
}
""".lstrip(),
        )
        code_u, out_u, err_u = run_regions("--json", unterm_src)
        self.assertEqual(code_u, 0, err_u)
        rep_u = json.loads(out_u)
        self.assertTrue(rep_u["summary"]["default_fixed_overflowed"])
        self.assertEqual(rep_u["summary"]["measurement_mode"], "fixed-regions-expanded")
        self.assertTrue(rep_u["recommendations"]["fixed_regions_validated"])

        # End-to-end: app printing "memory limit ..." and exiting 7 must fail immediately (no retry).
        src = self.write_src(
            "app_mem_err.goose",
            """
import os;
var xs: i64[>..] = [];
fn main() {
    xs.push(1);
    write_stderr("memory limit argument invalid\\n");
    exit(7);
}
""".lstrip(),
        )
        code, _, err = run_regions(src)
        self.assertEqual(code, 2)
        self.assertIn("exited 7", err)
        self.assertIn("memory limit argument invalid", err)

    def test_unmet_headroom_at_65535_page_cap_is_reported(self):
        # Asking for huge headroom (1000000%) on a 1 MiB region pushes target (~10 GiB) past
        # the 65535-page (4 GiB) Wasm32 cap. Verify headroom_satisfied=False, shortfall details,
        # and clear warning in both JSON and text output.
        src = self.write_src(
            "huge_headroom.goose",
            """
var buf: i64[>..] = [];
var tiny: u8[>..] = [];
fn main() {
    for i in 0..131072 { buf.push(i); }
    tiny.push(1);
    print(buf.len + tiny.len);
}
""".lstrip(),
        )
        code, out, err = run_regions("--headroom", "1000000", "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        rec = report["recommendations"]
        self.assertEqual(rec["fixed_regions_max_pages"], 65535)
        self.assertTrue(rec["fixed_regions_validated"])
        self.assertFalse(rec["headroom_satisfied"])
        self.assertEqual(len(rec["headroom_shortfalls"]), 1)
        sf = rec["headroom_shortfalls"][0]
        self.assertEqual(sf["label"], "buf")
        self.assertEqual(sf["peak_bytes"], 131072 * 8)
        self.assertGreater(sf["target_bytes"], sf["tuned_capacity_bytes"])
        self.assertGreater(sf["shortfall_bytes"], 0)
        self.assertTrue(any("65535-page Wasm32 cap" in w for w in report["warnings"]))

        # Verify text report also prints the unmet-headroom warning clearly.
        text_report = regions_mod.render_text_report(report)
        self.assertIn("65535-page Wasm32 cap could not satisfy requested 1e+06% headroom", text_report)

    def test_wasm32_unmeasured_mode_and_pointer_adjusted_retry(self):
        # Verify pointer-bearing IR detection on mixed pointer-bearing vs scalar regions,
        # and verify wasm32-unmeasured mode when even adjusted weighted Wasm32 retries overflow.
        src = self.write_src(
            "mixed_ptrs.goose",
            """
const TAG: const u8[:] = "x";
var ptrs: const u8[:][>..] = [];
var scalars: i64[>..] = [];
fn main() {
    for i in 0..200 {
        ptrs.push(TAG);
        scalars.push(i);
    }
    print(ptrs.len + scalars.len);
}
""".lstrip(),
        )
        # Resolve cached compilers via toolchain.sh so this test works on clean PATH=/usr/bin:/bin.
        stage = self.root / "stage_unm"
        stage.mkdir()
        resolve_cmd = (
            "set -euo pipefail\n"
            "source ./toolchain.sh\n"
            "goose_tools_compilers \"$1\" cached >&2\n"
            "printf '%s\\n%s\\n' \"$goosew_bin\" \"$wtime_bin\"\n"
        )
        r = subprocess.run(["bash", "-c", resolve_cmd, "res", str(stage)], cwd=ROOT, capture_output=True, text=True, check=True)
        goosew_bin, wtime_bin = r.stdout.strip().splitlines()

        real_measure = regions_mod.measure_instrumented
        seen_tags = []

        def fake_measure(gw, wt, s, opt, extra_flags, cases, gargs, tmpdir, tag, runner, **kw):
            seen_tags.append(tag)
            if tag.startswith("fixed_"):
                # Compile real wasm for static info, but simulate runtime exhaustion on every fixed pass.
                wb, info, runs, *rest = real_measure(gw, wt, s, opt, extra_flags, cases, gargs, tmpdir, tag, runner, **kw)
                ovf_runs = [{
                    "run": {
                        "returncode": 1,
                        "stdout": b"",
                        "stderr": b"goose runtime error: data region exhausted (line 5)\n",
                        "elapsed_ms": 1.0,
                        "cpu_ms": 0.5,
                        "peak_rss_bytes": 512 * 1024,
                    },
                    "clean_stdout": b"",
                    "stats": None,
                }]
                return (wb, info, ovf_runs, *rest) if rest else (wb, info, ovf_runs)
            return real_measure(gw, wt, s, opt, extra_flags, cases, gargs, tmpdir, tag, runner, **kw)

        with (
            mock.patch.object(regions_mod, "GOOSEW", goosew_bin),
            mock.patch.object(regions_mod, "WTIME", wtime_bin),
            mock.patch.object(regions_mod, "measure_instrumented", side_effect=fake_measure),
        ):
            report = regions_mod.analyze_program(src)

        # Must have tried BOTH raw sparse-seeded weighted retry AND wasm32_adj pointer-adjusted retry!
        self.assertTrue(any(t.startswith("fixed_weighted_raw_") for t in seen_tags), seen_tags)
        self.assertTrue(any(t.startswith("fixed_weighted_wasm32_adj_") for t in seen_tags), seen_tags)
        # Must report neutral "wasm32-unmeasured" (not falsely asserting exceeds-wasm32!).
        self.assertEqual(report["summary"]["measurement_mode"], "wasm32-unmeasured")
        self.assertFalse(report["recommendations"]["headroom_satisfied"])
        self.assertTrue(report["recommendations"]["sparse_stacks_validated"])
        self.assertIsNone(report["regions"][0]["peak_bytes"])
        self.assertEqual(report["regions"][0]["sparse_peak_bytes"], 200 * 16)
        self.assertEqual(report["regions"][1]["sparse_peak_bytes"], 200 * 8)

    def test_progressive_capacity_growth_beyond_64m_and_4096_pages(self):
        # 9,000,000 i64s = 72,000,000 B: overflows default 64M sparse stacks AND 4096-page fixed regions.
        src = self.write_src(
            "huge.goose",
            """
var big: i64[>..] = [];
var a: u8[>..] = [];
var b: u8[>..] = [];
var c: u8[>..] = [];
fn main() {
    for i in 0..9000000 {
        big.push(i);
    }
    a.push(1);
    b.push(2);
    c.push(3);
    print(big.len + a.len + b.len + c.len);
}
""".lstrip(),
        )
        code, out, err = run_regions("--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        s = report["summary"]
        self.assertTrue(s["default_fixed_overflowed"])
        self.assertEqual(s["measurement_mode"], "fixed-regions-expanded")
        self.assertEqual(s["fixed_measurement_pages"], 8192)
        self.assertEqual(s["sparse_measurement_reserve"], "256M")
        self.assertEqual(report["regions"][0]["peak_bytes"], 72000000)
        self.assertEqual(report["regions"][0]["sparse_peak_bytes"], 72000000)
        rec = report["recommendations"]
        self.assertTrue(rec["fixed_regions_validated"])
        self.assertTrue(rec["sparse_stacks_validated"])
        self.assertEqual(rec["sparse_stack_reserve"], "128M")
        self.assertGreater(rec["fixed_regions_max_pages"], 256)
        self.assertIn("--wasm-max-pages", rec["fixed_regions_flags"])

    def test_near_cap_region_not_falsely_marked_overflowed(self):
        # Region 0 (`almost`) uses 3,354,800 B (~384 B below default cap 3,355,184 B),
        # while Region 1 (`boom`) overflows at 3,600,000 B. Only `boom` may be `overflowed`.
        src = self.write_src(
            "near_plus_ovf.goose",
            """
var almost: i64[>..] = [];
var boom: i64[>..] = [];
var c: u8[>..] = [];
var d: u8[>..] = [];
fn main() {
    for i in 0..419350 {
        almost.push(i);
    }
    for i in 0..450000 {
        boom.push(i);
    }
    c.push(1);
    d.push(2);
    print(almost.len + boom.len + c.len + d.len);
}
""".lstrip(),
        )
        code, out, err = run_regions("--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        self.assertTrue(report["summary"]["default_fixed_overflowed"])
        by_label = {r["label"]: r for r in report["regions"]}
        self.assertEqual(by_label["almost"]["status"], "near-exhaustion")
        self.assertNotIn("overflowed", by_label["almost"]["flags"])
        self.assertEqual(by_label["boom"]["status"], "overflowed")
        self.assertIn("overflowed", by_label["boom"]["flags"])

    def test_dynamic_limited_arrays_attributed_in_reserved_fixture(self):
        fixture = ROOT / "tests/performance/reserved.goose"
        code, out, err = run_regions("--json", fixture)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        labels = {r["label"]: r for r in report["regions"]}
        self.assertIn("fill::a", labels)
        self.assertEqual(labels["fill::a"]["type"], "u8[..]")
        # Ensure no dynamic limited array rendered with `-1` and `fill::d` is recognized too.
        all_types = [r["type"] for r in report["regions"]] + [
            h["type"] for r in report["regions"] for h in r["holders"]
        ]
        self.assertFalse(any("-1" in t for t in all_types), f"unexpected -1 in types: {all_types}")
        all_holders = [h for r in report["regions"] for h in r["holders"]]
        d_holders = [h for h in all_holders if h["label"] == "fill::d"]
        self.assertTrue(d_holders, f"fill::d not attributed in holders: {all_holders}")
        self.assertEqual(d_holders[0]["type"], "i64[..]")

    def test_local_root_struct_one_to_one_and_genuine_slot_reuse(self):
        src = self.write_src(
            "local_root.goose",
            """
root struct Pair {
    nums: i64[>..],
    tags: u8[>..],
}
fn work(n: i64) -> i64 {
    var st: Pair = Pair { nums: [], tags: [] };
    for i in 0..n {
        st.nums.push(i * 2);
        st.tags.push((i & 255) as u8);
    }
    return st.nums.len + st.tags.len;
}
fn main() {
    print(work(250));
}
""".lstrip(),
        )
        code, out, err = run_regions("--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        self.assertEqual(len(report["regions"]), 2)
        r0, r1 = report["regions"]
        self.assertEqual(r0["label"], "work::st.nums")
        self.assertEqual(r0["type"], "i64[>..]")
        self.assertEqual(len(r0["holders"]), 1)
        self.assertEqual(r0["peak_bytes"], 250 * 8)
        self.assertEqual(r1["label"], "work::st.tags")
        self.assertEqual(r1["type"], "u8[>..]")
        self.assertEqual(len(r1["holders"]), 1)
        self.assertEqual(r1["peak_bytes"], 250)

    def test_stderr_equivalence_and_timed_repetition_validation(self):
        # Program that writes deterministic diagnostics to BOTH stdout and stderr.
        src = self.write_src(
            "both_streams.goose",
            """
import os;
var xs: i64[>..] = [];
fn main() {
    for i in 0..100 { xs.push(i); }
    write_stdout("out-ok\\n");
    write_stderr("err-ok\\n");
    flush_stdout();
}
""".lstrip(),
        )
        code, out, err = run_regions("--compare-modes", "--json", src)
        self.assertEqual(code, 0, err)
        report = json.loads(out)
        expected_out = hashlib.sha256(b"out-ok\n").hexdigest()
        expected_err = hashlib.sha256(b"err-ok\n").hexdigest()
        self.assertEqual(report["inputs"][0]["stdout_sha256"], expected_out)
        self.assertEqual(report["inputs"][0]["stderr_sha256"], expected_err)
        self.assertTrue(report["recommendations"]["fixed_regions_validated"])
        self.assertTrue(report["recommendations"]["sparse_stacks_validated"])
        for m in report["modes"]:
            self.assertEqual(m["status"], "ok")
            self.assertTrue(m["output_matched"])
            self.assertEqual(m["stdout_sha256"], [expected_out])
            self.assertEqual(m["stderr_sha256"], [expected_err])

        # Directly verify benchmark_mode catches BOTH (a) stdout drift on timed rep > 0 and
        # (b) stderr-only drift while stdout stays identical!
        class FakeRunner:
            def __init__(self, responses):
                self._responses = list(responses)
                self._idx = 0

            def run(self, *args, **kwargs):
                out_b, err_b = self._responses[self._idx]
                self._idx += 1
                return {
                    "returncode": 0,
                    "stdout": out_b,
                    "stderr": err_b,
                    "elapsed_ms": 1.0,
                    "cpu_ms": 0.5,
                    "peak_rss_bytes": 512 * 1024,
                }

        # Resolve cached compilers via toolchain.sh to call benchmark_mode directly.
        stage = self.root / "stage"
        stage.mkdir()
        resolve_cmd = (
            "set -euo pipefail\n"
            "source ./toolchain.sh\n"
            "goose_tools_compilers \"$1\" cached >&2\n"
            "printf '%s\\n%s\\n' \"$goosew_bin\" \"$wtime_bin\"\n"
        )
        r = subprocess.run(["bash", "-c", resolve_cmd, "res", str(stage)], cwd=ROOT, capture_output=True, text=True, check=True)
        goosew_bin, wtime_bin = r.stdout.strip().splitlines()

        # Case A: warmup (rep 0) matches, timed rep 2 drifts in stdout -> MUST fail output-mismatch!
        drift_runner = FakeRunner([
            (b"out-ok\n", b"err-ok\n"),
            (b"out-ok\n", b"err-ok\n"),
            (b"out-DRIFT\n", b"err-ok\n"),
            (b"out-ok\n", b"err-ok\n"),
        ])
        res_a = regions_mod.benchmark_mode(
            goosew_bin,
            wtime_bin,
            src,
            "-O2",
            "drift-stdout",
            ["--wasm-fixed-regions"],
            [b""],
            [],
            [(expected_out, expected_err)],
            stage,
            drift_runner,
        )
        self.assertEqual(res_a["status"], "output-mismatch")
        self.assertFalse(res_a["output_matched"])
        self.assertIn("rep 2", res_a["error"])

        # Case B: stdout always matches, stderr differs on timed rep 1 -> MUST fail output-mismatch!
        stderr_runner = FakeRunner([
            (b"out-ok\n", b"err-ok\n"),
            (b"out-ok\n", b"err-DRIFT\n"),
            (b"out-ok\n", b"err-ok\n"),
            (b"out-ok\n", b"err-ok\n"),
        ])
        res_b = regions_mod.benchmark_mode(
            goosew_bin,
            wtime_bin,
            src,
            "-O2",
            "drift-stderr",
            ["--wasm-fixed-regions"],
            [b""],
            [],
            [(expected_out, expected_err)],
            stage,
            stderr_runner,
        )
        self.assertEqual(res_b["status"], "output-mismatch")
        self.assertFalse(res_b["output_matched"])
        self.assertIn("stderr mismatch", res_b["error"])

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
