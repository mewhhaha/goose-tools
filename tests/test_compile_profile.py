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

    def write_bytes(self, rel, data):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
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
        low = out.lower()
        self.assertIn("never executes", low)
        self.assertIn("embed_file", low)
        self.assertIn("trusted", low)
        self.assertNotIn("safe on untrusted", low)

        readme = (ROOT / "README.md").read_text().lower()
        self.assertNotIn("safe on untrusted", readme)
        self.assertIn("isolated environment", readme)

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

        # const if / const for expansion pressure (6 iterations * 4 cloned nodes = 24 exact)
        ce = data["ir"]["const_expansion"]
        self.assertGreaterEqual(ce["const_if_sites"], 1)
        self.assertGreaterEqual(ce["const_for_sites"], 1)
        self.assertEqual(ce["expanded_const_for_nodes"], 24)
        self.assertEqual(ce["expansion_limit"], 100_000)
        self.assertAlmostEqual(ce["expansion_pressure_pct"], 0.024, places=3)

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
        self.assertTrue(any("type/struct/enum/alias change" in r.lower() for r in ec3["explanation"]["reasons"]))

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
        # Item 10: non-source embed_file edit must NOT be labeled "comments/whitespace only"
        self.assertTrue(ec2["incremental_after_edit"]["life_cache_hit"])
        self.assertTrue(any("non-source" in r.lower() for r in ec2["explanation"]["reasons"]))
        self.assertFalse(any("comments/whitespace only" in r.lower() for r in ec2["explanation"]["reasons"]))

    def test_compare_edit_rejects_unisolated_absolute_path(self):
        # Item 2: absolute embed_file path bypasses scratch copy -> must error clearly
        abs_data = self.write("abs_proj/data.txt", "before\n")
        entry = self.write("abs_proj/main.goose", f"""\
const PAYLOAD: const u8[:] = embed_file("{abs_data}");
fn main() {{ print(PAYLOAD.len); }}
""")
        mod_data = self.write("abs_proj/data_v2.txt", "after-longer\n")
        code, _, err = run_profile("--compare-edit", f"{abs_data}={mod_data}", "--json", entry)
        self.assertEqual(code, 2)
        self.assertIn("outside the scratch workspace", err.lower())
        self.assertNotIn("Traceback", err)

    def test_compare_edit_and_snapshot_stage_added_and_removed_imports(self):
        # Item 3: stage union of dependencies from BOTH before and after versions
        self.write("stage_proj/msg.txt", "hello")
        self.write("stage_proj/helper.goose", """\
const MSG: const u8[:] = embed_file("msg.txt");
fn helper_len() -> i64 { return MSG.len; }
""")
        self.write("stage_proj/legacy.goose", """\
fn legacy_val() -> i64 { return 7; }
""")
        entry = self.write("stage_proj/main.goose", """\
fn main() { print(1); }
""")
        entry_v2 = self.write("stage_edits/main_v2.goose", """\
import helper;
fn main() { print(helper_len()); }
""")
        # A. --compare-edit introduces a new local `import helper;` (which uses relative embed_file)
        c1, o1, e1 = run_profile("--compare-edit", f"{entry}={entry_v2}", "--json", entry)
        self.assertEqual(c1, 0, e1)
        d1 = json.loads(o1)
        ec1 = d1["edit_comparison"]
        self.assertTrue(ec1["warm_noop"]["cache_hit"])
        self.assertFalse(ec1["incremental_after_edit"]["cache_hit"])
        self.assertTrue(any("helper.goose" in ch for ch in ec1["dep_changes"]))

        # B. --snapshot-before FILE.goose where old imported legacy.goose and new imports helper.goose
        old_snap = self.write("stage_edits/old_main.goose", """\
import legacy;
fn main() { print(legacy_val()); }
""")
        entry.write_text("import helper;\nfn main() { print(helper_len()); }\n")
        c2, o2, e2 = run_profile("--snapshot-before", old_snap, "--json", entry)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        ec2 = d2["edit_comparison"]
        self.assertTrue(any("removed dependency legacy.goose" in ch for ch in ec2["dep_changes"]))
        self.assertTrue(any("added dependency helper.goose" in ch for ch in ec2["dep_changes"]))

    def test_warm_cache_hit_preserves_wasm_attribution(self):
        # Item 4: warm cache hits omit stats.json function_names -> recover from .wasm name/code sections
        self.write("warm_wasm/gen.goose", """\
fn double_it<T>(x: T) -> T { return x + x; }
""")
        entry = self.write("warm_wasm/main.goose", """\
import gen;
fn main() { print(double_it(10 as i64) + (double_it(3 as i32) as i64)); }
""")
        cache_dir = self.root / "warm_wasm_cache"
        c1, o1, e1 = run_profile("--opt", "-O0", "--cache-dir", cache_dir, "--json", entry)
        self.assertEqual(c1, 0, e1)
        d1 = json.loads(o1)
        self.assertFalse(d1["summary"]["cache_hit"])

        c2, o2, e2 = run_profile("--opt", "-O0", "--cache-dir", cache_dir, "--json", entry)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        self.assertTrue(d2["summary"]["cache_hit"])
        # File, function, and generic Wasm attribution must be preserved on warm cache hit
        warm_files = {f["display_path"]: f for f in d2["ir"]["top_files"]}
        self.assertGreater(warm_files["gen.goose"]["wasm_bytes"], 0)
        self.assertGreater(warm_files["gen.goose"]["emitted_functions"], 0)
        self.assertGreater(warm_files["main.goose"]["wasm_bytes"], 0)
        self.assertGreater(len(d2["ir"]["top_wasm_functions"]), 0)
        warm_gens = {g["name"]: g for g in d2["ir"]["generics"]["top_origins"]}
        self.assertGreater(warm_gens["double_it"]["wasm_bytes"], 0)

    def test_cache_dir_multi_round_consistency(self):
        # Item 5: --cache-dir DIR --rounds N must keep timings consistent with summary.cache_hit
        entry = self.write("rounds_cache/main.goose", "fn work(x: i64) -> i64 { return x * 3 + 1; }\nfn main() { print(work(7)); }\n")
        cache_dir = self.root / "rounds_cache_dir"

        # Cold --cache-dir + --rounds 2 -> cached pass is a miss, timing rounds are labeled uncached
        c1, o1, e1 = run_profile("--cache-dir", cache_dir, "--rounds", "2", "--json", entry)
        self.assertEqual(c1, 0, e1)
        d1 = json.loads(o1)
        self.assertEqual(d1["timings"]["rounds"], 2)
        self.assertEqual(d1["timings"]["mode"], "uncached")
        self.assertFalse(d1["summary"]["cache_hit"])
        self.assertGreater(d1["timings"]["total"]["median_ns"], 0)
        self.assertTrue(d1["cache"]["run"]["cache_complete"])
        self.assertFalse(d1["cache"]["run"]["cache_hit"])

        # Warm --cache-dir + --rounds 2 -> all rounds hit the warm cache consistently (0 ms)
        c2, o2, e2 = run_profile("--cache-dir", cache_dir, "--rounds", "2", "--json", entry)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        self.assertEqual(d2["timings"]["rounds"], 2)
        self.assertEqual(d2["timings"]["mode"], "cached")
        self.assertTrue(d2["summary"]["cache_hit"])
        self.assertEqual(d2["timings"]["total"]["median_ns"], 0)
        self.assertTrue(d2["cache"]["run"]["cache_hit"])

    def test_shared_cache_dir_ignores_unrelated_project_manifests(self):
        # Item 6: shared --cache-dir must restrict invalidation attribution to the current entry's manifest
        proj_a = self.write("shared/a/main.goose", "fn main() { print(1); }\n")
        proj_b = self.write("shared/b/main.goose", "fn main() { print(2); }\n")
        proj_c = self.write("shared/c/main.goose", "fn main() { print(3); }\n")
        shared_cache = self.root / "shared_cache"

        for p in (proj_a, proj_b):
            c, _, e = run_profile("--cache-dir", shared_cache, "--json", p)
            self.assertEqual(c, 0, e)

        # Modify Project A on disk (unrelated to B and C)
        proj_a.write_text("fn main() { print(100); }\n")

        # 1. Warm build of Project B must hit and must NOT report Project A in mismatches
        cb, ob, eb = run_profile("--cache-dir", shared_cache, "--explain-cache", "--json", proj_b)
        self.assertEqual(cb, 0, eb)
        db = json.loads(ob)
        self.assertTrue(db["summary"]["cache_hit"])
        self.assertEqual(db["cache"]["explanation"]["disk_mismatches_before"], [])

        # 2. Cold build of Project C in the shared cache must say cold build, NOT manifest key changed or Project A
        cc, oc, ec = run_profile("--cache-dir", shared_cache, "--explain-cache", "--json", proj_c)
        self.assertEqual(cc, 0, ec)
        dc = json.loads(oc)
        self.assertFalse(dc["summary"]["cache_hit"])
        self.assertFalse(dc["cache"]["explanation"]["manifest_key_changed"])
        self.assertEqual(dc["cache"]["explanation"]["disk_mismatches_before"], [])
        self.assertTrue(any("cold build" in r.lower() for r in dc["cache"]["explanation"]["reasons"]))
        self.assertFalse(any(str(proj_a) in r for r in dc["cache"]["explanation"]["reasons"]))

        # 3. Modify Project B and rebuild B -> blames ONLY B, never A
        proj_b.write_text("fn main() { print(200); }\n")
        cb2, ob2, eb2 = run_profile("--cache-dir", shared_cache, "--explain-cache", "--json", proj_b)
        self.assertEqual(cb2, 0, eb2)
        db2 = json.loads(ob2)
        mm_paths = [m["path"] for m in db2["cache"]["explanation"]["disk_mismatches_before"]]
        self.assertEqual(mm_paths, [str(proj_b)])

    def test_overloaded_functions_alias_and_global_initializer_diffs(self):
        # Items 7, 8, 9: overloads distinguished, N_ALIAS targets tracked, global initializers tracked separately
        base_src = """\
type Alias = i64;
var g_val: i64 = 10;

fn twice(x: i64) -> i64 { return x * 2; }
fn twice(x: i32) -> i32 { return x * 2; }

fn main() {
    let a: Alias = g_val;
    print(twice(a) + (twice(3 as i32) as i64));
}
"""
        entry = self.write("struct_diff/main.goose", base_src)

        # Item 7a: body-only edit on twice(i64) only
        ov1 = self.write("struct_diff/ov1.goose", base_src.replace(
            "fn twice(x: i64) -> i64 { return x * 2; }",
            "fn twice(x: i64) -> i64 { return x * 2 + 1; }",
        ))
        c1, o1, e1 = run_profile("--compare-edit", f"{entry}={ov1}", "--json", entry)
        self.assertEqual(c1, 0, e1)
        d1 = json.loads(o1)["edit_comparison"]["ir_diff"]
        self.assertEqual(d1["body_only_changed_functions"], ["main.goose::twice(i64)"])
        self.assertEqual(d1["signature_changed_functions"], [])

        # Item 7b: body-only edit on twice(i32) only
        ov2 = self.write("struct_diff/ov2.goose", base_src.replace(
            "fn twice(x: i32) -> i32 { return x * 2; }",
            "fn twice(x: i32) -> i32 { return x * 2 + 1; }",
        ))
        c2, o2, e2 = run_profile("--compare-edit", f"{entry}={ov2}", "--json", entry)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)["edit_comparison"]["ir_diff"]
        self.assertEqual(d2["body_only_changed_functions"], ["main.goose::twice(i32)"])

        # Item 8: N_ALIAS target change `type Alias = i64` -> `type Alias = i32`
        alias_mod = self.write("struct_diff/alias_mod.goose", base_src.replace(
            "type Alias = i64;", "type Alias = i32;"
        ).replace("let a: Alias = g_val;", "let a: Alias = g_val as i32;"))
        c3, o3, e3 = run_profile("--compare-edit", f"{entry}={alias_mod}", "--json", entry)
        self.assertEqual(c3, 0, e3)
        ec3 = json.loads(o3)["edit_comparison"]
        self.assertIn("main.goose::Alias", ec3["ir_diff"]["changed_types"])
        self.assertTrue(any("alias" in r.lower() for r in ec3["explanation"]["reasons"]))

        # Item 9 + Review #2: Global initializer change `var g_val: i64 = 10;` -> `var g_val: i64 = 11;`
        init_mod = self.write("struct_diff/init_mod.goose", base_src.replace(
            "var g_val: i64 = 10;", "var g_val: i64 = 11;"
        ))
        c4, o4, e4 = run_profile("--compare-edit", f"{entry}={init_mod}", "--json", entry)
        self.assertEqual(c4, 0, e4)
        ec4 = json.loads(o4)["edit_comparison"]
        self.assertEqual(ec4["ir_diff"]["changed_globals"], [])
        self.assertEqual(ec4["ir_diff"]["changed_global_initializers"], ["main.goose::g_val"])
        self.assertTrue(any("global initializer" in r.lower() for r in ec4["explanation"]["reasons"]))
        if ec4["incremental_after_edit"]["life_cache_hit"]:
            # Never claim lifetime certificate invalidation when life_cache_hit is True
            self.assertFalse(any("invalidated lifetime certificate" in r.lower() for r in ec4["explanation"]["reasons"]))
            self.assertTrue(any("reused" in r.lower() for r in ec4["explanation"]["reasons"]))

        # Review #7: Rename parameter `x` -> `y` on BOTH overloads simultaneously -> both signature_changed, not added/removed
        both_ren = self.write("struct_diff/both_ren.goose", base_src.replace(
            "fn twice(x: i64) -> i64 { return x * 2; }",
            "fn twice(y: i64) -> i64 { return y * 2; }",
        ).replace(
            "fn twice(x: i32) -> i32 { return x * 2; }",
            "fn twice(y: i32) -> i32 { return y * 2; }",
        ))
        c5, o5, e5 = run_profile("--compare-edit", f"{entry}={both_ren}", "--json", entry)
        self.assertEqual(c5, 0, e5)
        d5 = json.loads(o5)["edit_comparison"]["ir_diff"]
        self.assertEqual(d5["signature_changed_functions"], ["main.goose::twice(i32)", "main.goose::twice(i64)"])
        self.assertEqual(d5["added_functions"], [])
        self.assertEqual(d5["removed_functions"], [])

    def test_const_for_expansion_budget_exact_and_nested(self):
        # Item 11 + Review #1: match goosew's exact check_clone expansion budget for single, nested, and const-if
        single = self.write("exp/single.goose", """\
fn unrolled(x: i64) -> i64 {
    var acc = x;
    const for <v> in [1, 2, 3, 4] {
        acc += v;
    }
    return acc;
}
fn main() { print(unrolled(0)); }
""")
        # Exact limit 16 passes, limit 15 fails in goosew
        c_ok, o_ok, e_ok = run_profile("--expansion-node-limit", "16", "--json", single)
        self.assertEqual(c_ok, 0, e_ok)
        d_ok = json.loads(o_ok)
        self.assertEqual(d_ok["ir"]["const_expansion"]["expanded_const_for_nodes"], 16)
        self.assertAlmostEqual(d_ok["ir"]["const_expansion"]["expansion_pressure_pct"], 100.0, places=2)

        c_fail, _, _ = run_profile("--expansion-node-limit", "15", "--json", single)
        self.assertEqual(c_fail, 2)

        # Nested const for: outer charges 2*11=22 (including inner const_for clones),
        # inner charges 2*6 + 2*6 = 24 -> exact total = 46 (46 passes, 45 fails in goosew!)
        nested = self.write("exp/nested.goose", """\
fn nested_cf(x: i64) -> i64 {
    var acc = x;
    const for <a> in [1, 2] {
        const for <b> in [10, 20] {
            acc += a + b;
        }
    }
    return acc;
}
fn main() { print(nested_cf(0)); }
""")
        cn, on, en = run_profile("--expansion-node-limit", "46", "--json", nested)
        self.assertEqual(cn, 0, en)
        dn = json.loads(on)
        self.assertEqual(dn["ir"]["const_expansion"]["expanded_const_for_nodes"], 46)
        self.assertAlmostEqual(dn["ir"]["const_expansion"]["expansion_pressure_pct"], 100.0, places=2)
        cn_fail, _, _ = run_profile("--expansion-node-limit", "45", "--json", nested)
        self.assertEqual(cn_fail, 2)

        # const for containing const if: check_clone clones full template body (3 * 13 = 39 exact)
        cf_if = self.write("exp/cf_if.goose", """\
fn f(x: i64) -> i64 {
    var acc = x;
    const for <v> in [1, 2, 3] {
        const if v > 1 { acc += v; } else { acc += 100; }
    }
    return acc;
}
fn main() { print(f(0)); }
""")
        ci_ok, oi_ok, ei_ok = run_profile("--expansion-node-limit", "39", "--json", cf_if)
        self.assertEqual(ci_ok, 0, ei_ok)
        self.assertEqual(json.loads(oi_ok)["ir"]["const_expansion"]["expanded_const_for_nodes"], 39)
        ci_fail, _, _ = run_profile("--expansion-node-limit", "38", "--json", cf_if)
        self.assertEqual(ci_fail, 2)

    def test_corrupted_cache_blob_detected_and_explained(self):
        # Item 12: truncated or SHA-256-mismatched cached b_*.bin blob must be flagged in explanation
        entry = self.write("blob_corrupt/main.goose", "fn main() { print(42); }\n")
        cache_dir = self.root / "blob_corrupt_cache"

        c1, _, e1 = run_profile("--cache-dir", cache_dir, "--json", entry)
        self.assertEqual(c1, 0, e1)
        blobs = list(cache_dir.glob("b_*.bin"))
        self.assertEqual(len(blobs), 1)
        orig_blob = blobs[0].read_bytes()

        # Case A: same length, flipped byte (SHA-256 mismatch)
        flipped = bytearray(orig_blob)
        flipped[-1] ^= 0xFF
        blobs[0].write_bytes(bytes(flipped))
        c2, o2, e2 = run_profile("--cache-dir", cache_dir, "--explain-cache", "--json", entry)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        self.assertFalse(d2["summary"]["cache_hit"])
        mm2 = d2["cache"]["explanation"]["disk_mismatches_before"]
        self.assertTrue(any(m["kind"] == "corrupt_blob" and "sha-256" in m["detail"].lower() for m in mm2))
        self.assertTrue(any("blob corrupted" in r.lower() for r in d2["cache"]["explanation"]["reasons"]))

        # Case B: truncated blob (length mismatch)
        blobs[0].write_bytes(orig_blob[:10])
        c3, o3, e3 = run_profile("--cache-dir", cache_dir, "--explain-cache", "--json", entry)
        self.assertEqual(c3, 0, e3)
        d3 = json.loads(o3)
        self.assertFalse(d3["summary"]["cache_hit"])
        mm3 = d3["cache"]["explanation"]["disk_mismatches_before"]
        self.assertTrue(any(m["kind"] == "corrupt_blob" and "length mismatch" in m["detail"].lower() for m in mm3))

    def test_embedded_binary_dependency_exact_byte_size(self):
        # Item 13: raw binary embed_file with non-UTF-8 bytes must report exact on-disk byte length
        raw_bytes = b"\x80\xff\x00\xfe\x81\x82\x01\x02\x03\xfe\xff"
        self.assertEqual(len(raw_bytes), 11)
        self.write_bytes("bin_dep/raw.bin", raw_bytes)
        entry = self.write("bin_dep/main.goose", """\
const RAW: const u8[:] = embed_file("raw.bin");
fn main() { print(RAW.len); }
""")
        code, out, err = run_profile("--json", entry)
        self.assertEqual(code, 0, err)
        data = json.loads(out)
        emb_deps = [d for d in data["deps"] if d["kind"] == "embed_file"]
        self.assertEqual(len(emb_deps), 1)
        self.assertEqual(emb_deps[0]["bytes"], 11)

    def test_compare_edit_overlay_discovers_dotted_multi_import_and_const_embed(self):
        # Review #4 & #5: compiler-assisted overlay resolves `import .a; import b;` on one line
        # and `const PATH: const u8[:] = "raw.txt"; embed_file(PATH)` cleanly.
        self.write("ov_proj/a.goose", "fn from_a() -> i64 { return 10; }\n")
        self.write("ov_proj/b.goose", "fn from_b() -> i64 { return 20; }\n")
        self.write("ov_proj/raw.txt", "hello-const-embed\n")
        entry = self.write("ov_proj/main.goose", "fn main() { print(1); }\n")
        edited = self.write("ov_edits/main_v2.goose", """\
import .a; import b;
const PATH: const u8[:] = "raw.txt";
const RAW: const u8[:] = embed_file(PATH);
fn main() { print(from_a() + from_b() + RAW.len); }
""")
        code, out, err = run_profile("--compare-edit", f"{entry}={edited}", "--json", entry)
        self.assertEqual(code, 0, err)
        ec = json.loads(out)["edit_comparison"]
        self.assertTrue(ec["warm_noop"]["cache_hit"])
        self.assertFalse(ec["incremental_after_edit"]["cache_hit"])
        joined = "\n".join(ec["dep_changes"])
        self.assertIn("a.goose", joined)
        self.assertIn("b.goose", joined)
        self.assertIn("raw.txt", joined)

    def test_array_kind_change_detected_in_body_digest(self):
        # Review #6: changing `i64[>..]` to `i64[>..<]` must show up in body_only_changed_functions
        entry = self.write("arr_kind/main.goose", """\
fn build() -> i64 {
    var xs: i64[>..] = [];
    xs.push(1);
    return xs.len;
}
fn main() { print(build()); }
""")
        edited = self.write("arr_kind/main_v2.goose", """\
fn build() -> i64 {
    var xs: i64[>..<] = [];
    xs.push(1);
    return xs.len;
}
fn main() { print(build()); }
""")
        code, out, err = run_profile("--compare-edit", f"{entry}={edited}", "--json", entry)
        self.assertEqual(code, 0, err)
        ir_diff = json.loads(out)["edit_comparison"]["ir_diff"]
        self.assertEqual(ir_diff["body_only_changed_functions"], ["main.goose::build"])

    def test_snapshot_before_incompatible_structural_version(self):
        # Review #3: decline structural IR diff when saved JSON snapshot has missing or older structural_version
        entry = self.write("sver/main.goose", "fn work(x: i64) -> i64 { return x + 1; }\nfn main() { print(work(5)); }\n")
        c1, o1, e1 = run_profile("--json", entry)
        self.assertEqual(c1, 0, e1)
        snap = json.loads(o1)
        self.assertEqual(snap["ir_structural"]["structural_version"], 2)

        # Compatible version -> structural_compatible == True and ir_diff populated
        snap_ok = self.write("sver/ok.json", json.dumps(snap))
        c_ok, o_ok, e_ok = run_profile("--snapshot-before", snap_ok, "--json", entry)
        self.assertEqual(c_ok, 0, e_ok)
        sc_ok = json.loads(o_ok)["snapshot_comparison"]
        self.assertTrue(sc_ok["structural_compatible"])
        self.assertIsNotNone(sc_ok["ir_diff"])

        # Missing structural_version (v1 format) -> structural_compatible == False and ir_diff is None
        del snap["ir_structural"]["structural_version"]
        snap_old = self.write("sver/v1.json", json.dumps(snap))
        c_old, o_old, e_old = run_profile("--snapshot-before", snap_old, "--json", entry)
        self.assertEqual(c_old, 0, e_old)
        sc_old = json.loads(o_old)["snapshot_comparison"]
        self.assertFalse(sc_old["structural_compatible"])
        self.assertIsNone(sc_old["ir_diff"])
        self.assertTrue(any("structural_version" in r for r in sc_old["reasons"]))

    def test_warm_cache_hit_wasm_overload_disambiguation_and_ambiguity(self):
        # Review #8: disambiguate overloads by Wasm signature on warm cache hits,
        # and leave ambiguous same-name/same-Wasm-signature overloads explicitly unattributed.
        # Case A: distinct Wasm signatures `(i64)->i64` (inlined at -O2) vs `(i32)->i32` (recursive, kept at -O2)
        self.write("ov_wasm/a.goose", """\
fn calc(x: i64) -> i64 { return x + 1; }
""")
        self.write("ov_wasm/b.goose", """\
recursive fn calc(x: i32) -> i32 {
    if x <= 0 { return 1; }
    return x + calc(x - 1);
}
""")
        entry_a = self.write("ov_wasm/main.goose", """\
import a;
import b;
fn main() { print(calc(5 as i64) + (calc(4 as i32) as i64)); }
""")
        cache_a = self.root / "ov_wasm_cache_a"
        c1, _, e1 = run_profile("--opt", "-O2", "--cache-dir", cache_a, "--json", entry_a)
        self.assertEqual(c1, 0, e1)
        c2, o2, e2 = run_profile("--opt", "-O2", "--cache-dir", cache_a, "--json", entry_a)
        self.assertEqual(c2, 0, e2)
        d2 = json.loads(o2)
        self.assertTrue(d2["summary"]["cache_hit"])
        files_a = {f["display_path"]: f for f in d2["ir"]["top_files"]}
        self.assertEqual(files_a["a.goose"]["wasm_bytes"], 0)
        self.assertGreater(files_a["b.goose"]["wasm_bytes"], 0)
        self.assertEqual(d2["ir"]["unattributed_wasm_functions"], [])

        # Case B: same Wasm signature `(i32)->i32` across i32 & u32 overloads, -O2 inlines one -> ambiguous!
        self.write("ov_amb/a.goose", """\
fn same_abi(x: u32) -> u32 { return x + 1; }
""")
        self.write("ov_amb/b.goose", """\
recursive fn same_abi(x: i32) -> i32 {
    if x <= 0 { return 1; }
    return x + same_abi(x - 1);
}
""")
        entry_b = self.write("ov_amb/main.goose", """\
import a;
import b;
fn main() { print((same_abi(5 as u32) as i64) + (same_abi(4 as i32) as i64)); }
""")
        cache_b = self.root / "ov_wasm_cache_b"
        cb1, _, eb1 = run_profile("--opt", "-O2", "--cache-dir", cache_b, "--json", entry_b)
        self.assertEqual(cb1, 0, eb1)
        cb2, ob2, eb2 = run_profile("--opt", "-O2", "--cache-dir", cache_b, "--json", entry_b)
        self.assertEqual(cb2, 0, eb2)
        db2 = json.loads(ob2)
        self.assertTrue(db2["summary"]["cache_hit"])
        files_b = {f["display_path"]: f for f in db2["ir"]["top_files"]}
        # Neither a.goose nor b.goose may be silently guessed for the ambiguous overload
        self.assertEqual(files_b["a.goose"]["wasm_bytes"], 0)
        self.assertEqual(files_b["b.goose"]["wasm_bytes"], 0)
        unattr = db2["ir"]["unattributed_wasm_functions"]
        self.assertTrue(any(u["name"] == "same_abi" and u["reason"] == "ambiguous_overload" for u in unattr))
        self.assertGreaterEqual(db2["wasm"]["unattributed_functions"], 1)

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
