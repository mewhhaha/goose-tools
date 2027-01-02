"""Tests for `bin/goose-tools compile-profile`."""
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from client import ROOT, TOOL

ISLAND_LIB = """\
struct Entry {
    tag: i64,
    val: i64,
}

root struct Store {
    entries: Entry[>..],
    scratch: i64[>..],
    refs: i64[>..],
}

fn find_or_push(s: Store&, tag: i64, val: i64) -> Entry& {
    for i in 0..s.entries.len {
        if s.entries[i].tag == tag {
            s.entries[i].val += val;
            return s.entries[i];
        }
    }
    s.entries.push(Entry { tag: tag, val: val });
    return s.entries[s.entries.len - 1];
}

recursive fn sum_nested(s: Store&, idx: i64, depth: i64) -> i64 {
    if depth <= 0 || idx < 0 {
        return 0;
    }
    let e = find_or_push(s, idx, depth);
    s.scratch.push(e.val);
    var acc = e.val;
    acc += sum_nested(s, idx - 1, depth - 1);
    return acc;
}

recursive fn unrelated_work(s: Store&, n: i64, depth: i64) -> i64 {
    if depth <= 0 {
        return n;
    }
    let e = find_or_push(s, 99, n);
    s.refs.push(e.val);
    return e.val + unrelated_work(s, n - 1, depth - 1);
}
"""

ISLAND_MAIN = """\
import lib;

fn main() {
    var st = Store { entries: [], scratch: [], refs: [] };
    let a = sum_nested(st, 3, 4);
    let b = unrelated_work(st, 42, 3);
    print(a + b);
}
"""


def run_profile(*args, cwd=ROOT):
    proc = subprocess.run(
        [str(TOOL), "compile-profile", *map(str, args)],
        cwd=str(cwd),
        capture_output=True,
        text=True,
        timeout=120,
    )
    return proc.returncode, proc.stdout, proc.stderr


class CompileProfileTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="test-compile-profile-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()

    def write(self, rel, text):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)
        return p

    def test_help_and_safety_documentation(self):
        top_proc = subprocess.run([str(TOOL), "--help"], cwd=str(ROOT), capture_output=True, text=True, timeout=30)
        self.assertEqual(top_proc.returncode, 0, top_proc.stderr)
        self.assertIn("compile-profile", top_proc.stdout)

        code, out, err = run_profile("--help")
        self.assertEqual(code, 0, err)
        self.assertIn("compile-profile", out)
        self.assertIn("--cache-dir", out)
        self.assertIn("--compare-edit", out)
        self.assertIn("--explain-cache", out)
        self.assertIn("never executes", out.lower())

    def test_multifile_generics_const_expansion_and_rounds(self):
        self.write("gen.goose", """\
const ENABLE_EXTRA: bool = true;

struct Pair<T> {
    a: T,
    b: T,
}

fn mix_pair<T>(p: Pair<T>, bias: T) -> T {
    const if ENABLE_EXTRA {
        return p.a + p.b + bias;
    } else {
        return p.a + bias;
    }
}

fn unrolled_sum(x: i64) -> i64 {
    var acc = x;
    const for <v> in [1, 2, 3, 4, 5, 6] {
        acc += v;
    }
    return acc;
}
""")
        entry = self.write("main.goose", """\
import gen;

fn main() {
    let p1 = Pair<i64> { a: 1, b: 2 };
    let p2 = Pair<i32> { a: 3, b: 4 };
    let p3 = Pair<u64> { a: 5, b: 6 };
    let r1 = mix_pair(p1, 10);
    let r2 = mix_pair(p2, 20);
    let r3 = mix_pair(p3, 30);
    let u = unrolled_sum(r1 + r2 + (r3 as i64));
    print(u);
}
""")
        code, out, err = run_profile("--opt", "-O0", "--rounds", "2", "--top", "2", "--json", entry)
        self.assertEqual(code, 0, err)
        data = json.loads(out)
        self.assertEqual(data["schema"], "goose-compile-profile/v1")
        self.assertEqual(data["meta"]["opt"], "-O0")
        self.assertFalse(data["meta"]["executes_target"])
        self.assertEqual(data["timings"]["rounds"], 2)

        # Phase timings structure and sanity
        for phase in ("parse", "typecheck", "lifetime", "optimize", "backend"):
            p = data["timings"]["phases"][phase]
            self.assertGreaterEqual(p["median_ns"], 0)
            self.assertLessEqual(p["min_ns"], p["median_ns"])
            self.assertLessEqual(p["median_ns"], p["max_ns"])
        self.assertGreater(data["timings"]["total"]["median_ns"], 0)
        self.assertGreater(data["summary"]["module_bytes"], 0)
        self.assertGreater(data["summary"]["nodes"], 0)
        self.assertEqual(data["summary"]["source_files"], 2)

        # --top 2 respected
        self.assertLessEqual(len(data["ir"]["top_files"]), 2)
        self.assertLessEqual(len(data["ir"]["top_functions"]), 2)
        self.assertLessEqual(len(data["ir"]["generics"]["top_origins"]), 2)
        self.assertLessEqual(len(data["ir"]["lifetime_complexity"]["top_functions"]), 2)

        # Generic fan-out groups all 3 instantiations of mix_pair back to one origin
        origins = {g["name"]: g for g in data["ir"]["generics"]["top_origins"]}
        self.assertIn("mix_pair", origins)
        self.assertEqual(origins["mix_pair"]["instantiations"], 3)
        self.assertGreater(origins["mix_pair"]["total_instantiated_nodes"], origins["mix_pair"]["template_nodes"])
        self.assertGreater(origins["mix_pair"]["wasm_bytes"], 0)

        # Generic struct Pair<T> tracked
        gtypes = {g["name"]: g for g in data["ir"]["generics"]["generic_types"]}
        self.assertIn("Pair", gtypes)
        self.assertGreaterEqual(gtypes["Pair"]["instantiations"], 3)

        # const if / const for expansion pressure
        ce = data["ir"]["const_expansion"]
        self.assertGreaterEqual(ce["const_if_sites"], 1)
        self.assertGreaterEqual(ce["const_for_sites"], 1)
        self.assertGreater(ce["expanded_const_for_nodes"], 0)
        self.assertEqual(ce["expansion_limit"], 100_000)
        self.assertGreater(ce["expansion_pressure_pct"], 0.0)

        # Wasm function size decoding succeeded
        self.assertIsNotNone(data["wasm"])
        self.assertGreater(data["wasm"]["named_defined_functions"], 0)

        # Terminal text report renders cleanly
        tcode, tout, terr = run_profile("--opt", "-O2", "--top", "5", entry)
        self.assertEqual(tcode, 0, terr)
        self.assertIn("Phase Timings", tout)
        self.assertIn("Generic Monomorphization", tout)
        self.assertIn("mix_pair", tout)
        self.assertIn("Compile-Time Expansion", tout)
        self.assertIn("Lifetime Checker Complexity", tout)

    def test_compile_only_does_not_execute_target(self):
        # Program that traps immediately if executed (divide by zero via non-constant)
        entry = self.write("trap.goose", """\
fn denom() -> i64 { return 0; }
fn main() {
    let x = 1 / denom();
    print(x);
}
""")
        code, out, err = run_profile("--json", entry)
        self.assertEqual(code, 0, err)
        data = json.loads(out)
        self.assertFalse(data["meta"]["executes_target"])
        self.assertGreater(data["summary"]["module_bytes"], 0)

    def test_cache_dir_cold_warm_flag_and_disk_invalidation(self):
        lib = self.write("lib.goose", ISLAND_LIB)
        entry = self.write("main.goose", ISLAND_MAIN)
        cache_dir = self.root / "cache"

        # 1. Cold build into cache_dir
        c1, o1, e1 = run_profile("--cache-dir", cache_dir, "--explain-cache", "--json", entry)
        self.assertEqual(c1, 0, e1)
        d1 = json.loads(o1)
        self.assertTrue(d1["summary"]["cache_complete"])
        self.assertFalse(d1["summary"]["cache_hit"])
        self.assertEqual(d1["cache"]["before"]["manifest_keys"], [])
        self.assertEqual(len(d1["cache"]["after"]["manifest_keys"]), 1)
        self.assertEqual(len(d1["cache"]["after"]["life_cert_fps"]), 1)
        self.assertEqual(len(d1["cache"]["after"]["island_ctx_hexes"]), 1)
        self.assertTrue(any("cold build" in r.lower() for r in d1["cache"]["explanation"]["reasons"]))

        # 2. Warm no-op build against same cache_dir -> cache_hit == True!
        c2, o2, e2 = run_profile("--cache-dir", cache_dir, "--explain-cache", "--json", entry)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        self.assertTrue(d2["summary"]["cache_complete"])
        self.assertTrue(d2["summary"]["cache_hit"])
        self.assertEqual(d2["timings"]["total"]["median_ns"], 0)
        self.assertTrue(any("cache hit" in r.lower() for r in d2["cache"]["explanation"]["reasons"]))

        # 3. Changing --opt -O0 changes manifest key
        c3, o3, e3 = run_profile("--opt", "-O0", "--cache-dir", cache_dir, "--explain-cache", "--json", entry)
        self.assertEqual(c3, 0, e3)
        d3 = json.loads(o3)
        self.assertFalse(d3["summary"]["cache_hit"])
        self.assertTrue(d3["cache"]["explanation"]["manifest_key_changed"])
        self.assertTrue(any("key changed" in r.lower() for r in d3["cache"]["explanation"]["reasons"]))

        # 4. Modifying lib.goose on disk is pinpointed via exact cache_sponge_hex check
        lib.write_text(ISLAND_LIB + "\n// trailing comment\n")
        c4, o4, e4 = run_profile("--cache-dir", cache_dir, "--explain-cache", "--json", entry)
        self.assertEqual(c4, 0, e4)
        d4 = json.loads(o4)
        self.assertFalse(d4["summary"]["cache_hit"])
        self.assertTrue(d4["summary"]["life_cache_hit"])
        mm_paths = [m["path"] for m in d4["cache"]["explanation"]["disk_mismatches_before"]]
        self.assertIn(str(lib), mm_paths)

        # 5. --check-warm standalone verification
        cw, ow, ew = run_profile("--check-warm", "--json", entry)
        self.assertEqual(cw, 0, ew)
        dw = json.loads(ow)
        self.assertTrue(dw["warm_check"]["verified_warm_hit"])
        self.assertFalse(dw["warm_check"]["cold"]["cache_hit"])
        self.assertTrue(dw["warm_check"]["warm"]["cache_hit"])
        self.assertEqual(dw["warm_check"]["warm"]["total_ms"], 0.0)

    def test_compare_edit_comment_vs_body_vs_type_vs_checkfree(self):
        lib = self.write("lib.goose", ISLAND_LIB)
        entry = self.write("main.goose", ISLAND_MAIN)
        orig_lib_bytes = lib.read_bytes()

        # A. Comment-only edit -> build cache miss, lifetime certificate HIT
        comment_edit = self.write("edits/lib_comment.goose", ISLAND_LIB + "\n// comment only\n")
        c1, o1, e1 = run_profile("--compare-edit", f"{lib}={comment_edit}", "--json", entry)
        self.assertEqual(c1, 0, e1)
        d1 = json.loads(o1)
        ec1 = d1["edit_comparison"]
        self.assertTrue(ec1["warm_noop"]["cache_hit"])
        self.assertFalse(ec1["incremental_after_edit"]["cache_hit"])
        self.assertTrue(ec1["incremental_after_edit"]["life_cache_hit"])
        self.assertTrue(ec1["ir_diff"]["tokens_identical_all_files"])
        self.assertTrue(any("lifetime certificate hit" in r.lower() for r in ec1["explanation"]["reasons"]))

        # B. Body-only edit in unrelated_work -> partial lifetime island HIT, ctx unchanged
        body_text = ISLAND_LIB.replace(
            "return e.val + unrelated_work(s, n - 1, depth - 1);",
            "return e.val + 1 + unrelated_work(s, n - 1, depth - 1);",
        )
        body_edit = self.write("edits/lib_body.goose", body_text)
        c2, o2, e2 = run_profile("--compare-edit", f"{lib}={body_edit}", "--json", entry)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        ec2 = d2["edit_comparison"]
        self.assertTrue(ec2["warm_noop"]["cache_hit"])
        self.assertFalse(ec2["incremental_after_edit"]["cache_hit"])
        self.assertFalse(ec2["incremental_after_edit"]["life_cache_hit"])
        self.assertGreater(ec2["incremental_after_edit"]["life_isl_hits"], 0)
        self.assertGreater(ec2["incremental_after_edit"]["life_isl_total"], ec2["incremental_after_edit"]["life_isl_hits"])
        self.assertFalse(ec2["explanation"]["island_ctx_changed"])
        self.assertEqual(ec2["ir_diff"]["changed_types"], [])
        self.assertEqual(ec2["ir_diff"]["changed_globals"], [])
        self.assertEqual(ec2["ir_diff"]["signature_changed_functions"], [])
        self.assertEqual(ec2["ir_diff"]["body_only_changed_functions"], ["lib.goose::unrelated_work"])
        self.assertTrue(any("body-only" in r.lower() for r in ec2["explanation"]["reasons"]))

        # C. Struct / type edit -> invalidates ALL referencing islands (life_isl_hits == 0)
        type_text = ISLAND_LIB.replace("    val: i64,\n", "    val: i64,\n    extra: i64 = 0,\n")
        type_edit = self.write("edits/lib_type.goose", type_text)
        c3, o3, e3 = run_profile("--compare-edit", f"{lib}={type_edit}", "--json", entry)
        self.assertEqual(c3, 0, e3)
        d3 = json.loads(o3)
        ec3 = d3["edit_comparison"]
        self.assertFalse(ec3["incremental_after_edit"]["cache_hit"])
        self.assertEqual(ec3["incremental_after_edit"]["life_isl_hits"], 0)
        self.assertGreater(ec3["incremental_after_edit"]["life_isl_total"], 0)
        self.assertIn("lib.goose::Entry", ec3["ir_diff"]["changed_types"])
        self.assertTrue(any("type/struct/enum change" in r.lower() for r in ec3["explanation"]["reasons"]))

        # D. Global variable addition -> changes lifetime island global context (ctx_hex)
        glob_text = "var g_counter: i64 = 0;\n\n" + ISLAND_LIB
        glob_edit = self.write("edits/lib_glob.goose", glob_text)
        c4, o4, e4 = run_profile("--compare-edit", f"{lib}={glob_edit}", "--json", entry)
        self.assertEqual(c4, 0, e4)
        d4 = json.loads(o4)
        ec4 = d4["edit_comparison"]
        self.assertTrue(ec4["explanation"]["island_ctx_changed"])
        self.assertIn("lib.goose::g_counter", ec4["ir_diff"]["changed_globals"])
        self.assertTrue(any("ctx_hex" in r for r in ec4["explanation"]["reasons"]))

        # E. Program with F_CHECKFREE function -> flags checkfree in lifetime complexity & cache reasons
        cf_lib = self.write("cf/lib.goose", ISLAND_LIB + "\ncheckfree fn fast_bias(a: i64) -> i64 { return a + 5; }\n")
        cf_main = self.write("cf/main.goose", ISLAND_MAIN.replace("print(a + b);", "print(fast_bias(a + b));"))
        cf_edit = self.write("edits/cf_body.goose", cf_lib.read_text().replace("return a + 5;", "return a + 7;"))
        c5, o5, e5 = run_profile("--compare-edit", f"{cf_lib}={cf_edit}", "--json", cf_main)
        self.assertEqual(c5, 0, e5)
        d5 = json.loads(o5)
        self.assertTrue(d5["ir"]["lifetime_complexity"]["has_checked_checkfree"])
        cf_names = [f["name"] for f in d5["ir"]["lifetime_complexity"]["checked_checkfree_functions"]]
        self.assertIn("fast_bias", cf_names)
        self.assertTrue(d5["edit_comparison"]["explanation"]["has_checked_checkfree"])
        self.assertTrue(any("F_CHECKFREE" in r and "ws_life_try_fast" in r for r in d5["edit_comparison"]["explanation"]["reasons"]))

        # Original files must never be mutated by --compare-edit
        self.assertEqual(lib.read_bytes(), orig_lib_bytes)

    def test_compare_edit_signature_and_embed_file(self):
        # 1. Function signature edit in lib.goose
        lib = self.write("sig/lib.goose", ISLAND_LIB)
        entry = self.write("sig/main.goose", ISLAND_MAIN)
        sig_text = ISLAND_LIB.replace(
            "recursive fn unrelated_work(s: Store&, n: i64, depth: i64) -> i64 {",
            "recursive fn unrelated_work(s: Store&, n: i64, depth: i64, bias: i64 = 0) -> i64 {",
        )
        sig_edit = self.write("sig/lib_sig.goose", sig_text)
        c1, o1, e1 = run_profile("--compare-edit", f"{lib}={sig_edit}", "--json", entry)
        self.assertEqual(c1, 0, e1)
        d1 = json.loads(o1)
        ec1 = d1["edit_comparison"]
        self.assertFalse(ec1["incremental_after_edit"]["cache_hit"])
        self.assertIn("lib.goose::unrelated_work", ec1["ir_diff"]["signature_changed_functions"])
        self.assertTrue(any("signature/flag change" in r.lower() for r in ec1["explanation"]["reasons"]))

        # 2. embed_file change invalidates build cache and reports embedded file mismatch
        data_file = self.write("emb/data.txt", "alpha\n")
        emb_main = self.write("emb/main.goose", """\
const PAYLOAD: const u8[:] = embed_file("data.txt");
fn main() { print(PAYLOAD.len); }
""")
        data_edit = self.write("emb/data_v2.txt", "alpha-beta-gamma\n")
        c2, o2, e2 = run_profile("--compare-edit", f"{data_file}={data_edit}", "--json", emb_main)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        ec2 = d2["edit_comparison"]
        self.assertTrue(ec2["warm_noop"]["cache_hit"])
        self.assertFalse(ec2["incremental_after_edit"]["cache_hit"])
        self.assertTrue(any("data.txt" in ch for ch in ec2["dep_changes"]))
        self.assertTrue(any("data.txt" in r for r in ec2["explanation"]["reasons"]))

    def test_snapshot_before_json_and_goose(self):
        entry = self.write("snap/main.goose", """\
fn compute(x: i64) -> i64 { return x * 2; }
fn main() { print(compute(21)); }
""")
        old_copy = self.write("snap/old_main.goose", entry.read_text())

        # Save JSON snapshot before edit
        c1, o1, e1 = run_profile("--json", entry)
        self.assertEqual(c1, 0, e1)
        snap_json = self.write("snap/before.json", o1)

        # Edit entry (body-only change)
        entry.write_text("""\
fn compute(x: i64) -> i64 { return x * 3 + 1; }
fn main() { print(compute(21)); }
""")

        # 1. --snapshot-before before.json
        c2, o2, e2 = run_profile("--snapshot-before", snap_json, "--json", entry)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        sc = d2["snapshot_comparison"]
        self.assertIsNotNone(sc)
        self.assertIn("main.goose::compute", sc["ir_diff"]["body_only_changed_functions"])
        self.assertGreater(sc["totals_delta"]["nodes"], 0)

        # 2. --snapshot-before old_main.goose
        c3, o3, e3 = run_profile("--snapshot-before", old_copy, "--json", entry)
        self.assertEqual(c3, 0, e3)
        d3 = json.loads(o3)
        ec = d3["edit_comparison"]
        self.assertIsNotNone(ec)
        self.assertTrue(ec["warm_noop"]["cache_hit"])
        self.assertFalse(ec["incremental_after_edit"]["cache_hit"])
        self.assertIn("main.goose::compute", ec["ir_diff"]["body_only_changed_functions"])

    def test_check_only_and_error_handling(self):
        entry = self.write("ok.goose", "fn main() { print(1); }\n")
        c0, o0, e0 = run_profile("--check-only", "--json", entry)
        self.assertEqual(c0, 0, e0)
        d0 = json.loads(o0)
        self.assertTrue(d0["meta"]["check_only"])
        self.assertEqual(d0["summary"]["module_bytes"], 0)
        self.assertIsNone(d0["wasm"])

        # Missing file
        c, _, err = run_profile(self.root / "missing.goose")
        self.assertEqual(c, 2)
        self.assertIn("not found", err.lower())
        self.assertNotIn("Traceback", err)

        # Syntax error in source
        bad = self.write("bad.goose", "fn main( {\n")
        c, _, err = run_profile(bad)
        self.assertEqual(c, 2)
        self.assertNotIn("Traceback", err)

        # --explain-cache without --cache-dir
        c, _, err = run_profile("--explain-cache", entry)
        self.assertEqual(c, 2)
        self.assertIn("--cache-dir", err)

        # Invalid --compare-edit format
        c, _, err = run_profile("--compare-edit", "missing_equals", entry)
        self.assertEqual(c, 2)
        self.assertIn("ORIG=MODIFIED_FILE", err)

        # Untracked --compare-edit target
        other = self.write("other.goose", "fn main() {}\n")
        c, _, err = run_profile("--compare-edit", f"{other}={other}", entry)
        self.assertEqual(c, 2)
        self.assertIn("not a tracked dependency", err)

        # Mutually exclusive flags
        c, _, err = run_profile("--compare-edit", f"{entry}={entry}", "--snapshot-before", entry, entry)
        self.assertEqual(c, 2)

        # Invalid --top / --rounds
        for bad_flag in (("--top", "0"), ("--rounds", "0")):
            c, _, _ = run_profile(*bad_flag, entry)
            self.assertEqual(c, 2)


if __name__ == "__main__":
    unittest.main()
