"""Tests for tools/wasm_decode.py, `goose-tools inspect`, and `goose-tools bloat`."""

import json
import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "bin/goose-tools"
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

from tools import analyze as az
from tools import wasm_decode as wd


def _uleb(val: int) -> bytes:
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        if val:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def _sleb(val: int) -> bytes:
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        if (val == 0 and (b & 0x40) == 0) or (val == -1 and (b & 0x40) != 0):
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


def _section(sec_id: int, payload: bytes) -> bytes:
    return bytes([sec_id]) + _uleb(len(payload)) + payload


def _str(s: str) -> bytes:
    raw = s.encode("utf-8")
    return _uleb(len(raw)) + raw


def run_tool(*args, cwd=ROOT, env=None):
    proc = subprocess.run(
        [str(TOOL), *args],
        cwd=str(cwd),
        env=env,
        capture_output=True,
        text=True,
        timeout=180,
    )
    return proc.returncode, proc.stdout, proc.stderr


DEMO_SOURCE = """\
import os;
import std;

const PAYLOAD: const u8[:] = embed_file("payload.bin");

inline fn bump(x: i64) -> i64 {
    return x + 1;
}

fn scale_sum<T>(xs: const T[:], factor: T) -> T {
    var acc: T = 0;
    for x in xs {
        acc += x * factor;
    }
    return acc;
}

fn unrolled() -> i64 {
    var total: i64 = 0;
    const for <N> in [1, 2, 3, 4] {
        total += bump(N);
    }
    return total;
}

fn heavy_work(n: i64) -> i64 {
    var acc: i64 = 0;
    for i in 0..n {
        acc += (i * 3) ^ (i >> 1);
    }
    return acc;
}

fn main() {
    let a: i64[3] = [1, 2, 3];
    let b: i32[3] = [4, 5, 6];
    let c: f64[2] = [1.5, 2.5];
    let total = scale_sum(a[..], 2) + scale_sum(b[..], 3) + (scale_sum(c[..], 4.0) as i64) + unrolled() + heavy_work(25);
    var out: u8[>..] = [];
    format_int(out, total);
    write_stdout(out);
    write_stdout(PAYLOAD);
    flush_stdout();
}
"""

DIFF_AFTER_SOURCE = """\
import os;
import std;

const PAYLOAD: const u8[:] = embed_file("payload.bin");

inline fn bump(x: i64) -> i64 {
    return x + 1;
}

fn scale_sum<T>(xs: const T[:], factor: T) -> T {
    var acc: T = 0;
    for x in xs {
        acc += x * factor;
    }
    return acc;
}

fn unrolled() -> i64 {
    var total: i64 = 0;
    const for <N> in [1, 2, 3, 4] {
        total += bump(N);
    }
    return total;
}

fn heavy_work(n: i64) -> i64 {
    var acc: i64 = 0;
    for i in 0..n {
        acc += (i * 7 + 5) ^ (i >> 2);
    }
    return acc;
}

fn main() {
    let a: i64[3] = [1, 2, 3];
    let b: i32[3] = [4, 5, 6];
    let c: f64[2] = [1.5, 2.5];
    let total = scale_sum(a[..], 2) + scale_sum(b[..], 3) + (scale_sum(c[..], 4.0) as i64) + unrolled() + heavy_work(25);
    var out: u8[>..] = [];
    format_int(out, total);
    write_stdout(out);
    write_stdout(PAYLOAD);
    flush_stdout();
}
"""


class WasmDecodeUnitTest(unittest.TestCase):
    def test_leb128_roundtrip(self):
        for v in (0, 1, 127, 128, 16384, (1 << 32) - 1, (1 << 63) - 1):
            enc = _uleb(v)
            dec, pos = wd.read_uleb(enc, 0)
            self.assertEqual((dec, pos), (v, len(enc)))
        for v in (0, 1, -1, 63, -64, 64, -65, 100000, -100000, -(1 << 62)):
            enc = _sleb(v)
            dec, pos = wd.read_sleb(enc, 0)
            self.assertEqual((dec, pos), (v, len(enc)))

    def test_invalid_magic_and_version(self):
        with self.assertRaises(wd.WasmDecodeError):
            wd.decode_module(b"notwasm!")
        with self.assertRaises(wd.WasmDecodeError):
            wd.decode_module(b"\x00asm" + struct.pack("<I", 2))

    def test_synthetic_module_with_imports_names_simd_bulk_mem64_data(self):
        # Type 0: (i32) -> (i32), Type 1: () -> ()
        type_sec = _section(
            1,
            _uleb(2)
            + bytes([0x60, 1, 0x7F, 1, 0x7F])
            + bytes([0x60, 0, 0]),
        )
        # 1 imported function (wasm_index = 0)
        import_sec = _section(
            2,
            _uleb(1) + _str("env") + _str("host_log") + bytes([0x00]) + _uleb(1),
        )
        # 1 defined function (def_index = 0, wasm_index = 1), type 0
        func_sec = _section(3, _uleb(1) + _uleb(0))
        # Memory64 (flags=5: has_max | memory64, min=1, max=4) + multi-memory bank 1
        mem_sec = _section(
            5,
            _uleb(2)
            + bytes([0x05]) + _uleb(1) + _uleb(4)
            + bytes([0x01]) + _uleb(1) + _uleb(2),
        )
        export_sec = _section(7, _uleb(1) + _str("compute") + bytes([0x00]) + _uleb(1))
        # Code body with locals, loop, br_if, call import, multi-memory load, sign-ext, bulk memory, SIMD
        code_stream = bytearray()
        code_stream += bytes([0x03, 0x40])  # loop (void)
        code_stream += bytes([0x10]) + _uleb(0)  # call 0 (env::host_log)
        code_stream += bytes([0x20, 0x00])  # local.get 0
        code_stream += bytes([0x0D, 0x00])  # br_if 0
        code_stream += bytes([0x0B])  # end loop
        # multi-memory i32.load memidx=1 offset=16 align=4 (align_raw = 0x40 | 2)
        code_stream += bytes([0x20, 0x00, 0x28, 0x42, 0x01, 0x10])
        # i32.extend8_s
        code_stream += bytes([0xC0])
        # memory.copy dst=0 src=1
        code_stream += bytes([0x20, 0x00, 0x20, 0x00, 0x41, 0x04, 0xFC, 0x0A, 0x00, 0x01])
        # SIMD: v128.const (16 bytes), i32x4.extract_lane 0, i32.add
        code_stream += bytes([0xFD, 0x0C]) + bytes(range(16))
        code_stream += bytes([0xFD, 0x1B, 0x00])
        code_stream += bytes([0x6A])  # i32.add
        code_stream += bytes([0x0B])  # end func

        body = _uleb(1) + _uleb(2) + bytes([0x7E]) + bytes(code_stream)  # 2 x i64 locals
        code_sec = _section(10, _uleb(1) + _uleb(len(body)) + body)

        # Data section: segment 0 active mem 0 offset 1024; segment 1 passive
        seg0 = bytes([0x00, 0x41]) + _sleb(1024) + bytes([0x0B]) + _uleb(5) + b"HELLO"
        seg1 = bytes([0x01]) + _uleb(4) + b"PASS"
        data_sec = _section(11, _uleb(2) + seg0 + seg1)

        # Custom name section: subsection 1 maps wasm_index 1 -> "my_compute"
        sub1 = _uleb(1) + _uleb(1) + _str("my_compute")
        name_sec = _section(0, _str("name") + bytes([1]) + _uleb(len(sub1)) + sub1)

        wasm = b"\x00asm\x01\x00\x00\x00" + type_sec + import_sec + func_sec + mem_sec + export_sec + code_sec + data_sec + name_sec
        mod = wd.decode_module(wasm)

        self.assertEqual(mod.total_bytes, len(wasm))
        self.assertEqual(mod.import_func_count, 1)
        self.assertEqual(len(mod.functions), 1)
        self.assertEqual(len(mod.memories), 2)
        self.assertTrue(mod.memories[0]["memory64"])

        fn = mod.functions[0]
        self.assertEqual(fn.def_index, 0)
        self.assertEqual(fn.wasm_index, 1)
        self.assertEqual(fn.name, "my_compute")
        self.assertEqual(fn.params, ("i32",))
        self.assertEqual(fn.results, ("i32",))
        self.assertEqual(fn.local_count, 2)

        insns = wd.decode_instructions(fn.code_bytes, mod.all_func_names(), mod.types)
        mnemonics = [i.mnemonic for i in insns]
        self.assertIn("loop", mnemonics)
        self.assertIn("br_if", mnemonics)
        self.assertIn("i32.load", mnemonics)
        self.assertIn("i32.extend8_s", mnemonics)
        self.assertIn("memory.copy", mnemonics)
        self.assertIn("v128.const", mnemonics)
        self.assertIn("i32x4.extract_lane", mnemonics)
        # Check multi-memory load operand formatting (natural align=4 omitted for i32.load)
        load_insn = next(i for i in insns if i.mnemonic == "i32.load")
        self.assertEqual(load_insn.operands, "1 offset=16")
        # Check call resolves imported function name
        call_insn = next(i for i in insns if i.mnemonic == "call")
        self.assertEqual(call_insn.call_target, 0)
        self.assertIn("$env::host_log", call_insn.operands)

        st = wd.instruction_stats(insns)
        self.assertEqual(st["histogram"]["loops"], 1)
        self.assertEqual(st["histogram"]["branches"], 1)
        self.assertEqual(st["histogram"]["calls"], 1)
        self.assertEqual(st["histogram"]["simd"], 2)
        self.assertEqual(st["callees"], [0])

        disasm = wd.format_function_disasm(mod, fn)
        self.assertIn("(func $my_compute (;wasm#1;) (param i32) (result i32)", disasm)
        self.assertIn("call $env::host_log (;0;)", disasm)

        self.assertEqual(len(mod.data_segments), 2)
        self.assertEqual((mod.data_segments[0].mode, mod.data_segments[0].offset, mod.data_segments[0].data), ("active", 1024, b"HELLO"))
        self.assertEqual((mod.data_segments[1].mode, mod.data_segments[1].offset, mod.data_segments[1].data), ("passive", None, b"PASS"))

    def test_memarg_one_byte_alignment_preserved(self):
        # Verify align_log2=0 prints align=1 on wider ops and is omitted only at natural width.
        code = bytearray()
        code += bytes([0x28, 0x00, 0x00])        # i32.load align_log2=0 (1 B != 4 B) -> align=1
        code += bytes([0x28, 0x02, 0x00])        # i32.load align_log2=2 (4 B == natural) -> omitted
        code += bytes([0x2D, 0x00, 0x00])        # i32.load8_u align_log2=0 (1 B == natural) -> omitted
        code += bytes([0x29, 0x00, 0x08])        # i64.load align_log2=0 offset=8 -> offset=8 align=1
        code += bytes([0xFD, 0x00, 0x00, 0x00])  # v128.load align_log2=0 -> align=1
        code += bytes([0xFD, 0x00, 0x04, 0x00])  # v128.load align_log2=4 (16 B == natural) -> omitted
        code += bytes([0x0B])
        insns = wd.decode_instructions(bytes(code))
        self.assertEqual(insns[0].text, "i32.load align=1")
        self.assertEqual(insns[1].text, "i32.load")
        self.assertEqual(insns[2].text, "i32.load8_u")
        self.assertEqual(insns[3].text, "i64.load offset=8 align=1")
        self.assertEqual(insns[4].text, "v128.load align=1")
        self.assertEqual(insns[5].text, "v128.load")


class InspectAndBloatCLITest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._tmp = tempfile.TemporaryDirectory(prefix="goose-test-ib-")
        cls.dir = Path(cls._tmp.name).resolve()
        cls.payload_bytes = b"GOOSE_EMBED_TEST_PAYLOAD_" + (b"Z" * 600)
        (cls.dir / "payload.bin").write_bytes(cls.payload_bytes)
        cls.demo = cls.dir / "demo.goose"
        cls.demo.write_text(DEMO_SOURCE, encoding="utf-8")
        cls.demo_after = cls.dir / "demo_after.goose"
        cls.demo_after.write_text(DIFF_AFTER_SOURCE, encoding="utf-8")

    @classmethod
    def tearDownClass(cls):
        cls._tmp.cleanup()

    def test_inspect_default_and_json_alignment(self):
        # Run with a relative path from the fixture directory to verify $PWD preservation.
        code, out, err = run_tool("inspect", "demo.goose", cwd=self.dir)
        self.assertEqual((code, err), (0, ""), out)
        self.assertIn("Inspect: demo.goose (-O2)", out)
        self.assertIn("scale_sum<i64>", out)
        self.assertIn("scale_sum<i32>", out)
        self.assertIn("scale_sum<f64>", out)
        self.assertIn("unrolled", out)
        self.assertIn("const-for x4", out)

        code, jout, jerr = run_tool("inspect", "--json", str(self.demo))
        self.assertEqual((code, jerr), (0, ""), jout)
        data = json.loads(jout)
        summary = data["summary"]
        self.assertGreater(summary["total_wasm_bytes"], 0)
        self.assertGreater(summary["total_x64_bytes"], 0)
        self.assertGreater(summary["total_elf_bytes"], summary["total_x64_bytes"])
        self.assertGreater(summary["import_func_count"], 0)

        funcs = data["functions"]
        # Verify Wasm defined function indices start right after import_func_count and are contiguous.
        imp_cnt = summary["import_func_count"]
        wasm_indices = [f["wasm_index"] for f in funcs]
        self.assertEqual(wasm_indices, list(range(imp_cnt, imp_cnt + len(funcs))))

        # Verify generic monomorphization origin chains and concrete type args.
        scales = [f for f in funcs if f["name"] == "scale_sum"]
        self.assertEqual(len(scales), 3)
        self.assertEqual(
            {f["display_name"] for f in scales},
            {"scale_sum<i64>", "scale_sum<i32>", "scale_sum<f64>"},
        )
        for sf in scales:
            self.assertTrue(sf["is_specialization"])
            self.assertEqual(sf["origin"]["name"], "scale_sum")
            self.assertEqual(sf["origin"]["line"], 10)
            self.assertGreater(sf["wasm_bytes"], 0)
            self.assertGreater(sf["wasm_insns"], 0)

        # Verify compiled functions have valid x64 addresses and sizes.
        main_fn = next(f for f in funcs if f["name"] == "main")
        self.assertEqual(main_fn["x64_status"], "compiled")
        self.assertGreater(main_fn["x64_bytes"], 0)
        self.assertTrue(main_fn["x64_addr"].startswith("0x"))

        # Verify const-for and inline expansion tracking.
        unr = next(f for f in funcs if f["name"] == "unrolled")
        self.assertEqual(unr["expansions"]["const_for_count"], 1)
        self.assertEqual(unr["expansions"]["const_for_iterations"], 4)
        self.assertEqual(len(unr["expansions"]["inline_calls"]), 4)

    def test_inspect_ir_wasm_asm_and_fn_filters(self):
        code, out, err = run_tool(
            "inspect", "--ir", "--wasm", "--asm", "--fn", "scale_sum<i64>", "--fn", "main", str(self.demo)
        )
        self.assertEqual((code, err), (0, ""), out)
        self.assertIn("=== scale_sum<i64>", out)
        self.assertIn("--- Goose IR ---", out)
        self.assertIn("--- Wasm Bytecode ---", out)
        self.assertIn("(func $scale_sum<i64>", out)
        self.assertIn("i64.mul", out)
        self.assertIn("=== main", out)
        self.assertIn("--- AOT x64 Machine Code ---", out)
        self.assertIn("0x", out)
        # Should not include unfiltered functions like format_uint in detailed headers
        self.assertNotIn("=== format_uint", out)

        # Inlined-away `inline fn bump` should still be inspectable via --fn bump
        code, bout, berr = run_tool("inspect", "--ir", "--wasm", "--fn", "bump", str(self.demo))
        self.assertEqual((code, berr), (0, ""), bout)
        self.assertIn("=== bump", bout)
        self.assertIn("inlined away in Wasm", bout)
        self.assertIn("inline fn bump", bout)

    def test_inspect_diff_opt_and_diff_other_file(self):
        # 1. --diff-opt (default gosling)
        code, out, err = run_tool("inspect", "--diff-opt", "--json", "--fn", "heavy_work", str(self.demo))
        self.assertEqual((code, err), (0, ""), out)
        payload = json.loads(out)
        self.assertEqual(payload["mode"], "diff-opt")
        self.assertEqual(payload["before"]["opt"], "-O0")
        self.assertEqual(payload["after"]["opt"], "-O2")
        self.assertIn("wasm_bytes_delta", payload["delta"])
        self.assertIn("x64_bytes_delta", payload["delta"])

        # 2. --diff-opt with classic compiler where -O0 vs -O2 differs substantially
        code, cout, cerr = run_tool(
            "inspect",
            "--diff-opt",
            "--wasm",
            "--asm",
            "--fn",
            "heavy_work",
            "--goosew-flag",
            "--compiler",
            "--goosew-flag",
            "classic",
            str(self.demo),
        )
        self.assertEqual((code, cerr), (0, ""), cout)
        self.assertIn("Diff:", cout)
        self.assertIn("heavy_work", cout)
        self.assertIn("--- Wasm diff ---", cout)

        # 3. --diff OTHER.goose comparing two versions
        code, dout, derr = run_tool(
            "inspect", "--diff", str(self.demo_after), "--ir", "--wasm", "--fn", "heavy_work", str(self.demo)
        )
        self.assertEqual((code, derr), (0, ""), dout)
        self.assertIn("heavy_work", dout)
        self.assertIn("changed", dout)
        self.assertIn("--- Wasm diff ---", dout)
        self.assertIn("-  ", dout)
        self.assertIn("+  ", dout)

        code, djout, djerr = run_tool(
            "inspect", "--diff", str(self.demo_after), "--json", "--fn", "heavy_work", str(self.demo)
        )
        self.assertEqual((code, djerr), (0, ""), djout)
        dj = json.loads(djout)
        self.assertEqual(dj["mode"], "diff")
        hw = next(f for f in dj["functions"] if f["name"] == "heavy_work")
        self.assertEqual(hw["status"], "changed")
        self.assertTrue(hw["wasm_diff"])

    def test_bloat_group_by_modes_and_wasm_only(self):
        # 1. --group-by fn
        code, out, err = run_tool("bloat", "--group-by", "fn", "--top", "15", str(self.demo))
        self.assertEqual((code, err), (0, ""), out)
        self.assertIn("Bloat:", out)
        self.assertIn("AOT x64 code:", out)
        self.assertIn("scale_sum<i64>", out)

        # 2. --group-by file (stdlib vs user)
        code, fout, ferr = run_tool("bloat", "--group-by", "file", "--json", str(self.demo))
        self.assertEqual((code, ferr), (0, ""), fout)
        fdata = json.loads(fout)
        self.assertEqual(fdata["group_by"], "file")
        cat_names = {c["category"] for c in fdata["categories"]}
        self.assertTrue({"user", "stdlib", "runtime"}.issubset(cat_names))
        file_cats = {r["file_category"] for r in fdata["rows"]}
        self.assertIn("user", file_cats)
        self.assertIn("stdlib", file_cats)

        # 3. --group-by origin (generic monomorphization grouping)
        code, oout, oerr = run_tool("bloat", "--group-by", "origin", "--json", str(self.demo))
        self.assertEqual((code, oerr), (0, ""), oout)
        odata = json.loads(oout)
        self.assertEqual(odata["group_by"], "origin")
        scale_origin = next(r for r in odata["rows"] if r["origin_name"] == "scale_sum")
        self.assertTrue(scale_origin["is_generic"])
        self.assertEqual(scale_origin["specializations"], 3)
        self.assertEqual(scale_origin["functions"], 3)
        self.assertEqual(
            set(scale_origin["instances"]),
            {"scale_sum<i64>", "scale_sum<i32>", "scale_sum<f64>"},
        )
        # Non-generic functions must report 0 specializations and 1 function.
        main_origin = next(r for r in odata["rows"] if r["origin_name"] == "main")
        self.assertFalse(main_origin["is_generic"])
        self.assertEqual(main_origin["specializations"], 0)
        self.assertEqual(main_origin["functions"], 1)
        # Verify combined wasm bytes equals sum of individual specializations from --group-by fn
        code, fn_jout, fn_jerr = run_tool("bloat", "--group-by", "fn", "--top", "0", "--json", str(self.demo))
        self.assertEqual((code, fn_jerr), (0, ""), fn_jout)
        fn_rows = json.loads(fn_jout)["rows"]
        sum_scale_wasm = sum(r["wasm_bytes"] for r in fn_rows if r["name"] == "scale_sum")
        self.assertEqual(scale_origin["wasm_bytes"], sum_scale_wasm)
        self.assertGreaterEqual(odata["expansions"]["const_for_iterations"], 4)
        self.assertGreaterEqual(odata["expansions"]["inline_call_sites"], 4)

        # 4. --group-by section (embed_file attribution + ELF layout)
        code, sout, serr = run_tool("bloat", "--group-by", "section", "--json", str(self.demo))
        self.assertEqual((code, serr), (0, ""), sout)
        sdata = json.loads(sout)
        sec_names = {s["name"] for s in sdata["sections"]["wasm_sections"]}
        self.assertTrue({"code", "data", "custom:name"}.issubset(sec_names))
        embed_rows = [d for d in sdata["sections"]["data_segments"] if d["kind"] == "embed_file"]
        self.assertEqual(len(embed_rows), 1)
        self.assertEqual(embed_rows[0]["binding"], "PAYLOAD")
        self.assertEqual(embed_rows[0]["path"], "payload.bin")
        self.assertEqual(embed_rows[0]["bytes"], len(self.payload_bytes))
        self.assertIsNotNone(sdata["sections"]["elf"])
        self.assertGreater(sdata["sections"]["elf"]["total_bytes"], 0)

        # 5. --wasm-only skips wtime-aot
        code, wout, werr = run_tool("bloat", "--wasm-only", "--group-by", "section", "--json", str(self.demo))
        self.assertEqual((code, werr), (0, ""), wout)
        wdata = json.loads(wout)
        self.assertTrue(wdata["wasm_only"])
        self.assertEqual(wdata["summary"]["total_x64_bytes"], 0)
        self.assertEqual(wdata["summary"]["total_elf_bytes"], 0)
        self.assertIsNone(wdata["sections"]["elf"])

        # Text output check for --opt -O0
        code, t0out, t0err = run_tool("bloat", "--opt", "-O0", "--wasm-only", str(self.demo))
        self.assertEqual((code, t0err), (0, ""), t0out)
        self.assertIn("(-O0) [wasm-only]", t0out)

    def test_help_and_error_handling(self):
        # --help exits 0 for main, inspect, and bloat
        for args, needle in (
            (["--help"], "goose-tools inspect"),
            (["--help"], "goose-tools bloat"),
            (["inspect", "--help"], "--diff-opt"),
            (["bloat", "--help"], "--group-by"),
        ):
            code, out, err = run_tool(*args)
            self.assertEqual((code, err), (0, ""), out)
            self.assertIn(needle, out)

        # Missing entry file
        for sub in ("inspect", "bloat"):
            code, _out, err = run_tool(sub, str(self.dir / "does_not_exist.goose"))
            self.assertEqual(code, 2)
            self.assertIn("not found", err)

        # Bad syntax in .goose file
        broken = self.dir / "broken.goose"
        broken.write_text("fn main( { let x = ; }\n", encoding="utf-8")
        for sub in ("inspect", "bloat"):
            code, _out, err = run_tool(sub, str(broken))
            self.assertEqual(code, 2)
            self.assertTrue(err.strip())

        # Unknown flag
        for sub in ("inspect", "bloat"):
            code, _out, err = run_tool(sub, "--no-such-flag", str(self.demo))
            self.assertEqual(code, 2)
            self.assertIn("unrecognized arguments", err)

        # Conflicting diff flags and invalid --top
        code, _out, err = run_tool("inspect", "--diff-opt", "--diff", str(self.demo_after), str(self.demo))
        self.assertEqual(code, 2)
        self.assertIn("cannot be combined", err)

        code, _out, err = run_tool("bloat", "--top", "-5", str(self.demo))
        self.assertEqual(code, 2)
        self.assertIn("--top must be >= 0", err)

    def test_x64_sizes_invariant_and_unmeasured_insns(self):
        # Verify x64 totals and per-function sizes do not change with --asm or --fn,
        # and unmeasured x64_insns is null rather than 0.
        code1, j1, e1 = run_tool("inspect", "--json", str(self.demo))
        self.assertEqual((code1, e1), (0, ""), j1)
        d1 = json.loads(j1)

        code2, j2, e2 = run_tool("inspect", "--asm", "--json", str(self.demo))
        self.assertEqual((code2, e2), (0, ""), j2)
        d2 = json.loads(j2)

        code3, j3, e3 = run_tool("inspect", "--fn", "main", "--json", str(self.demo))
        self.assertEqual((code3, e3), (0, ""), j3)
        d3 = json.loads(j3)

        code4, j4, e4 = run_tool("bloat", "--group-by", "fn", "--top", "0", "--json", str(self.demo))
        self.assertEqual((code4, e4), (0, ""), j4)
        d4 = json.loads(j4)

        self.assertEqual(d1["summary"]["total_x64_bytes"], d2["summary"]["total_x64_bytes"])
        self.assertEqual(d1["summary"]["total_x64_bytes"], d3["summary"]["total_x64_bytes"])
        self.assertEqual(d1["summary"]["total_x64_bytes"], d4["summary"]["total_x64_bytes"])

        m1 = next(f for f in d1["functions"] if f["name"] == "main")
        m2 = next(f for f in d2["functions"] if f["name"] == "main")
        m3 = next(f for f in d3["functions"] if f["name"] == "main")
        m4 = next(f for f in d4["rows"] if f["name"] == "main")
        self.assertEqual(m1["x64_bytes"], m2["x64_bytes"])
        self.assertEqual(m1["x64_bytes"], m3["x64_bytes"])
        self.assertEqual(m1["x64_bytes"], m4["x64_bytes"])

        # Unmeasured compiled function reports null; measured reports positive int; inlined reports 0.
        self.assertIsNone(m1["x64_insns"])
        self.assertIsInstance(m2["x64_insns"], int)
        self.assertGreater(m2["x64_insns"], 0)
        self.assertEqual(m2["x64_insns"], m3["x64_insns"])
        inlined_fn = next(f for f in d1["functions"] if f["x64_status"] == "inlined")
        self.assertEqual(inlined_fn["x64_insns"], 0)

    def test_inlined_generic_specializations_distinct_in_classic(self):
        # classic -O2 inlines all scale_sum specializations; each must bind to its own IR node.
        code, jout, err = run_tool(
            "inspect",
            "--ir",
            "--json",
            "--fn",
            "scale_sum",
            "--goosew-flag",
            "--compiler",
            "--goosew-flag",
            "classic",
            str(self.demo),
        )
        self.assertEqual((code, err), (0, ""), jout)
        data = json.loads(jout)
        scales = [f for f in data["functions"] if f["name"] == "scale_sum"]
        self.assertEqual(len(scales), 3)
        self.assertEqual(
            {f["display_name"] for f in scales},
            {"scale_sum<i64>", "scale_sum<i32>", "scale_sum<f64>"},
        )
        # Filtering by one concrete specialization must match only that specialization.
        code2, j2, err2 = run_tool(
            "inspect",
            "--ir",
            "--json",
            "--fn",
            "scale_sum<i32>",
            "--goosew-flag",
            "--compiler",
            "--goosew-flag",
            "classic",
            str(self.demo),
        )
        self.assertEqual((code2, err2), (0, ""), j2)
        d2 = json.loads(j2)
        self.assertEqual([f["display_name"] for f in d2["functions"]], ["scale_sum<i32>"])
        self.assertIn("scale_sum<i32>", d2["functions"][0]["ir"])

    def test_diff_reordered_overloads_and_renamed_identical_copy(self):
        # 1. Byte-for-byte copy under a different filename must report 0 changed functions even with --ir.
        copy_path = self.dir / "demo_renamed_copy.goose"
        copy_path.write_text(DEMO_SOURCE, encoding="utf-8")
        code, jout, err = run_tool(
            "inspect", "--diff", str(copy_path), "--ir", "--wasm", "--asm", "--json", str(self.demo)
        )
        self.assertEqual((code, err), (0, ""), jout)
        data = json.loads(jout)
        changed = [f for f in data["functions"] if f["status"] != "unchanged"]
        self.assertEqual(changed, [], f"unexpected diffs on identical copy: {changed}")

        # 2. Reordering two unchanged overloads must pair by signature with zero delta.
        ov_before = self.dir / "ov_before.goose"
        ov_after = self.dir / "ov_after.goose"
        ov_before.write_text(
            "import os;\n"
            "import std;\n"
            "fn two(x: i32) -> i32 { return x * 3 + 1; }\n"
            "fn two(x: i64) -> i64 { return x * 5 + 7; }\n"
            "fn main() {\n"
            "    var a: i32 = 4;\n"
            "    var b: i64 = 9;\n"
            "    var out: u8[>..] = [];\n"
            "    format_int(out, (two(a) as i64) + two(b));\n"
            "    write_stdout(out);\n"
            "    flush_stdout();\n"
            "}\n",
            encoding="utf-8",
        )
        ov_after.write_text(
            "import os;\n"
            "import std;\n"
            "fn two(x: i64) -> i64 { return x * 5 + 7; }\n"
            "fn two(x: i32) -> i32 { return x * 3 + 1; }\n"
            "fn main() {\n"
            "    var a: i32 = 4;\n"
            "    var b: i64 = 9;\n"
            "    var out: u8[>..] = [];\n"
            "    format_int(out, (two(a) as i64) + two(b));\n"
            "    write_stdout(out);\n"
            "    flush_stdout();\n"
            "}\n",
            encoding="utf-8",
        )
        code2, j2, err2 = run_tool(
            "inspect", "--diff", str(ov_after), "--wasm", "--asm", "--fn", "two", "--json", str(ov_before)
        )
        self.assertEqual((code2, err2), (0, ""), j2)
        d2 = json.loads(j2)
        self.assertEqual(len(d2["functions"]), 2)
        for row in d2["functions"]:
            self.assertEqual(row["wasm_delta"], 0, row)
            self.assertEqual(row["x64_delta"], 0, row)
            self.assertEqual(row["status"], "unchanged", row)

    def test_embed_shader_file_and_inline_payload_attribution(self):
        vert_src = b"#version 300 es\nvoid main() { gl_Position = vec4(0.0); }\n"
        (self.dir / "tri.vert").write_bytes(vert_src)
        shader_goose = self.dir / "shaders.goose"
        shader_goose.write_text(
            'import os;\n'
            'const VS: const u8[:] = embed_shader("tri.vert");\n'
            'const FS: const u8[:] = embed_shader("frag", "#version 300 es", "void main() {}");\n'
            'fn main() {\n'
            '    write_stdout(VS);\n'
            '    write_stdout(FS);\n'
            '    flush_stdout();\n'
            '}\n',
            encoding="utf-8",
        )
        code, jout, err = run_tool("bloat", "--group-by", "section", "--wasm-only", "--json", str(shader_goose))
        self.assertEqual((code, err), (0, ""), jout)
        data = json.loads(jout)
        shaders = {d["binding"]: d for d in data["sections"]["data_segments"] if d["kind"] == "embed_shader"}
        self.assertEqual(set(shaders.keys()), {"VS", "FS"})
        # 10-byte GWEB\0<stage>\0 header + shader source bytes
        self.assertEqual(shaders["VS"]["bytes"], 10 + len(vert_src))
        self.assertEqual(shaders["FS"]["bytes"], 10 + len(b"#version 300 es\nvoid main() {}"))
        total_attributed = sum(d["bytes"] for d in data["sections"]["data_segments"])
        self.assertEqual(total_attributed, data["summary"]["wasm_data_bytes"])

    def test_wasm_only_without_cached_wtime_and_bare_path_overrides(self):
        # Resolve available compilers without requiring build/*.tar.gz to exist.
        goosew_archive = ROOT / "build/a403f6e2a02e4fdeb5cc3b96187b6ff8bf26b0457ecd24e3dfb529a75a01b5d0.tar.gz"
        wtime_archive = ROOT / "build/f6e4558d54bc3c5685dcefefd57b246b3f464a2d158b866e3129b80c4e23aa08.tar.gz"

        def find_existing_binary(env_var: str, home_rel: str) -> str:
            if os.environ.get(env_var):
                found = shutil.which(os.environ[env_var])
                if found:
                    return str(Path(found).resolve())
            cand = Path.home() / home_rel
            if cand.is_file() and os.access(cand, os.X_OK):
                return str(cand.resolve())
            return ""

        with tempfile.TemporaryDirectory(prefix="goose-nowtime-") as mtmp:
            mirror = Path(mtmp)
            (mirror / "bin").mkdir()
            (mirror / "build").mkdir()
            shutil.copy2(ROOT / "bin/goose-tools", mirror / "bin/goose-tools")
            shutil.copytree(ROOT / "tools", mirror / "tools")
            shutil.copy2(ROOT / "toolchain.sh", mirror / "toolchain.sh")

            fake_home = mirror / "empty_home"
            fake_home.mkdir()
            base_env = {k: v for k, v in os.environ.items() if k not in ("GOOSEW", "WTIME_AOT")}
            base_env["HOME"] = str(fake_home)

            env_no_wtime = dict(base_env)
            real_goosew = find_existing_binary(
                "GOOSEW", ".local/opt/goose-to-wasm-v2026.6-40-linux-x64/bin/goosew"
            )
            real_wtime = find_existing_binary(
                "WTIME_AOT", ".local/opt/wtime-v0.18.64/wtime-aot"
            )

            unpack_dir = mirror / "unpacked"
            unpack_dir.mkdir()
            if goosew_archive.is_file():
                os.symlink(goosew_archive, mirror / "build" / goosew_archive.name)
                if not real_goosew:
                    subprocess.run(["tar", "-xzf", str(goosew_archive), "-C", str(unpack_dir)], check=True)
                    real_goosew = str(unpack_dir / "goose-to-wasm-v2026.6-40-linux-x64/bin/goosew")
            elif real_goosew:
                env_no_wtime["GOOSEW"] = real_goosew
            else:
                self.skipTest("no cached goosew archive or installed goosew binary available")

            if not real_wtime and wtime_archive.is_file():
                subprocess.run(["tar", "-xzf", str(wtime_archive), "-C", str(unpack_dir)], check=True)
                real_wtime = str(unpack_dir / "wtime-aot")

            # 1. Without --wasm-only, missing wtime-aot must fail cleanly (exit 2).
            p_fail = subprocess.run(
                [str(mirror / "bin/goose-tools"), "bloat", str(self.demo)],
                cwd=str(self.dir),
                env=env_no_wtime,
                capture_output=True,
                text=True,
                timeout=120,
            )
            self.assertEqual(p_fail.returncode, 2)
            self.assertIn("Missing cached compiler", p_fail.stderr)

            # With --wasm-only, must succeed without wtime-aot!
            p_ok = subprocess.run(
                [str(mirror / "bin/goose-tools"), "bloat", "--wasm-only", "--json", "demo.goose"],
                cwd=str(self.dir),
                env=env_no_wtime,
                capture_output=True,
                text=True,
                timeout=120,
            )
            self.assertEqual((p_ok.returncode, p_ok.stderr), (0, ""), p_ok.stdout)
            self.assertTrue(json.loads(p_ok.stdout)["wasm_only"])

            # 2. Bare command names in GOOSEW and WTIME_AOT resolved via PATH (not relative to repo root).
            if not (real_goosew and real_wtime):
                self.skipTest("both goosew and wtime-aot binaries are required for bare PATH override test")
            bin_dir = mirror / "path_bin"
            bin_dir.mkdir()
            os.symlink(real_goosew, bin_dir / "custom_goosew_cmd")
            os.symlink(real_wtime, bin_dir / "custom_wtime_cmd")
            env_path = dict(base_env)
            env_path["PATH"] = f"{bin_dir}:{os.environ.get('PATH', '')}"
            env_path["GOOSEW"] = "custom_goosew_cmd"
            env_path["WTIME_AOT"] = "custom_wtime_cmd"
            p_bare = subprocess.run(
                [str(TOOL), "inspect", "--json", "demo.goose"],
                cwd=str(self.dir),
                env=env_path,
                capture_output=True,
                text=True,
                timeout=120,
            )
            self.assertEqual((p_bare.returncode, p_bare.stderr), (0, ""), p_bare.stdout)
            bare_data = json.loads(p_bare.stdout)
            self.assertGreater(bare_data["summary"]["total_wasm_bytes"], 0)
            self.assertGreater(bare_data["summary"]["total_x64_bytes"], 0)

    def test_compiler_timeout_terminates_and_reaps_children(self):
        with tempfile.TemporaryDirectory(prefix="goose-timeout-") as ttmp:
            tdir = Path(ttmp)
            pid_file = tdir / "pids.txt"
            fake_goosew = tdir / "slow_goosew.sh"
            fake_goosew.write_text(
                f"#!/usr/bin/env bash\n"
                f"echo $$ >> {str(pid_file)!r}\n"
                f"exec sleep 30\n",
                encoding="utf-8",
            )
            fake_goosew.chmod(fake_goosew.stat().st_mode | stat.S_IXUSR)

            with mock.patch.dict(os.environ, {"GOOSEW": str(fake_goosew)}):
                with self.assertRaises(az.CompileError) as ctx:
                    az.compile_and_analyze(
                        str(self.demo), need_ir=True, need_aot=False, timeout=0.4
                    )
            self.assertEqual(ctx.exception.returncode, 124)
            self.assertIn("timed out", ctx.exception.stderr)

            # Both spawned compiler processes must have been terminated and reaped.
            pids = [int(x) for x in pid_file.read_text(encoding="utf-8").split() if x.strip()]
            self.assertGreaterEqual(len(pids), 1)
            for pid in pids:
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)

    def test_overload_lowered_arity_and_consumed_stats_tracking(self):
        # 1. Scalar i64 (1 Wasm param) vs slice const i64[:] (2 Wasm params) must match their own IR/stats lines.
        # 2. inline fn mix(i32) declared before non-inlined fn mix(i64) must leave mix(i32) as the inlined record.
        prog = self.dir / "overloads_arity.goose"
        prog.write_text(
            "import os;\n"
            "fn two(x: i64) -> i64 {\n"
            "    var s = x;\n"
            "    for i in 0..x { s += i ^ (s >> 1); if s == 9999 { write_stdout(\"a\"); } }\n"
            "    return s;\n"
            "}\n"
            "fn two(xs: const i64[:]) -> i64 {\n"
            "    var s: i64 = 0;\n"
            "    for x in xs { s += x ^ (s >> 1); if s == 9999 { write_stdout(\"b\"); } }\n"
            "    return s;\n"
            "}\n"
            "inline fn mix(x: i32) -> i32 { return x + 1; }\n"
            "fn mix(x: i64) -> i64 {\n"
            "    var s = x;\n"
            "    for i in 0..x { s += i ^ (s >> 1); if s == 9999 { write_stdout(\"c\"); } }\n"
            "    return s;\n"
            "}\n"
            "fn main() {\n"
            "    let v: i64 = arg_count() + 5;\n"
            "    let arr: i64[3] = [1, 2, v];\n"
            "    let r = two(arr[..]) + two(v) + (mix(v as i32) as i64) + mix(v);\n"
            "    if r == 0 { write_stdout(\"z\"); }\n"
            "    flush_stdout();\n"
            "}\n",
            encoding="utf-8",
        )
        code, jout, err = run_tool("inspect", "--ir", "--fn", "two", "--fn", "mix", "--json", str(prog))
        self.assertEqual((code, err), (0, ""), jout)
        data = json.loads(jout)
        twos = [f for f in data["functions"] if f["name"] == "two"]
        self.assertEqual(len(twos), 2)
        by_arity = {len(f["wasm_params"]): f for f in twos}
        self.assertEqual(set(by_arity.keys()), {1, 2})
        # 1-param Wasm `two` -> line 2 `fn two(x: i64) -> i64`
        self.assertEqual(by_arity[1]["line"], 2)
        self.assertIn("fn two(x: i64) -> i64", by_arity[1]["ir"])
        # 2-param Wasm `two` -> line 7 `fn two(xs: const i64[:]) -> i64`
        self.assertEqual(by_arity[2]["line"], 7)
        self.assertIn("fn two(xs: const i64[:]) -> i64", by_arity[2]["ir"])

        mixes = [f for f in data["functions"] if f["name"] == "mix"]
        self.assertEqual(len(mixes), 2)
        emitted_mix = next(f for f in mixes if not f["is_inlined_away"])
        inlined_mix = next(f for f in mixes if f["is_inlined_away"])
        # Emitted `mix` must be line 13 `fn mix(x: i64)`, and inlined `mix` must be line 12 `inline fn mix(x: i32)`!
        self.assertEqual(emitted_mix["line"], 13)
        self.assertIn("fn mix(x: i64) -> i64", emitted_mix["ir"])
        self.assertEqual(inlined_mix["line"], 12)
        self.assertIn("inline fn mix(x: i32) -> i32", inlined_mix["ir"])

    def test_diff_imported_modules_across_dirs_and_cross_source_labels(self):
        # Two identical project checkouts in different directories with two imported modules both defining `help`.
        with tempfile.TemporaryDirectory(prefix="goose-diff-dirs-") as dtmp:
            base = Path(dtmp)
            for proj_name in ("proj_a", "proj_b"):
                pdir = base / proj_name
                pdir.mkdir()
                (pdir / "mod_a.goose").write_text(
                    "import os;\n"
                    "fn help(x: i32) -> i32 {\n"
                    "    var s = x;\n"
                    "    for i in 0..x { s += i ^ (s >> 1); if s == 9999 { write_stdout(\"a\"); } }\n"
                    "    return s;\n"
                    "}\n",
                    encoding="utf-8",
                )
                (pdir / "mod_b.goose").write_text(
                    "import os;\n"
                    "fn help(x: i64) -> i64 {\n"
                    "    var s = x;\n"
                    "    for i in 0..x { s += i ^ (s >> 1); if s == 9999 { write_stdout(\"b\"); } }\n"
                    "    return s;\n"
                    "}\n",
                    encoding="utf-8",
                )
                (pdir / "main.goose").write_text(
                    "import os;\n"
                    "import mod_a;\n"
                    "import mod_b;\n"
                    "fn main() {\n"
                    "    let v: i64 = arg_count() + 4;\n"
                    "    let r = (help(v as i32) as i64) + help(v);\n"
                    "    if r == 0 { write_stdout(\"z\"); }\n"
                    "    flush_stdout();\n"
                    "}\n",
                    encoding="utf-8",
                )
            code, jout, err = run_tool(
                "inspect",
                "--diff",
                str(base / "proj_b/main.goose"),
                "--ir",
                "--wasm",
                "--asm",
                "--json",
                str(base / "proj_a/main.goose"),
            )
            self.assertEqual((code, err), (0, ""), jout)
            data = json.loads(jout)
            changed = [f for f in data["functions"] if f["status"] != "unchanged"]
            self.assertEqual(changed, [], f"imported modules failed to pair across dirs: {changed}")
            # Verify cross-source duplicate names (`help` in mod_a.goose & mod_b.goose) get unique labels.
            helps = [f["name"] for f in data["functions"] if f["name"].startswith("help")]
            self.assertEqual(len(helps), 2)
            self.assertEqual(len(set(helps)), 2, f"duplicate diff labels across sources: {helps}")
            self.assertTrue(any("mod_a.goose" in h for h in helps))
            self.assertTrue(any("mod_b.goose" in h for h in helps))

    def test_embed_shader_const_multiline_utf8_hex_and_symlink_stage(self):
        # Covers: #4 const arg resolution + partial rejection, #5 unindented multiline raw string,
        # #6 multi-byte UTF-8 before embed on same line, #10 raw \xHH byte escapes, #11 declared symlink extension.
        raw_target = self.dir / "shader_body.glsl"
        raw_bytes = b"#version 300 es\nvoid main() { gl_Position = vec4(1.0); }\n"
        raw_target.write_bytes(raw_bytes)
        sym_vert = self.dir / "linked.vert"
        if sym_vert.exists() or sym_vert.is_symlink():
            sym_vert.unlink()
        os.symlink(raw_target, sym_vert)

        # Unindented multiline shader (closing """ at column 1), const string part,
        # UTF-8 multi-byte comment before embed_shader on same line, raw \x80\xff escape, symlink .vert -> .glsl.
        src = (
            'import os;\n'
            'const FRAG_BODY: const u8[:] = "void main() { /* const */ }";\n'
            'const S_CONST: const u8[:] = embed_shader("frag", "#version 300 es", FRAG_BODY);\n'
            'const S_RAW: const u8[:] = embed_shader("frag", """\n'
            '#version 300 es\n'
            'void main() { /* raw */ }\n'
            '""");\n'
            '/* éèéèéè */ const S_UTF8: const u8[:] = embed_shader("comp", "// utf8-col-ok");\n'
            'const S_HEX: const u8[:] = embed_shader("comp", "// \\x80\\xff");\n'
            'const S_LINK: const u8[:] = embed_shader("linked.vert");\n'
            'fn main() {\n'
            '    write_stdout(S_CONST);\n'
            '    write_stdout(S_RAW);\n'
            '    write_stdout(S_UTF8);\n'
            '    write_stdout(S_HEX);\n'
            '    write_stdout(S_LINK);\n'
            '    flush_stdout();\n'
            '}\n'
        )
        prog = self.dir / "shader_edges.goose"
        prog.write_text(src, encoding="utf-8")

        code, jout, err = run_tool("bloat", "--group-by", "section", "--wasm-only", "--json", str(prog))
        self.assertEqual((code, err), (0, ""), jout)
        data = json.loads(jout)
        shaders = {d["binding"]: d for d in data["sections"]["data_segments"] if d["kind"] == "embed_shader"}
        self.assertEqual(set(shaders.keys()), {"S_CONST", "S_RAW", "S_UTF8", "S_HEX", "S_LINK"})
        self.assertEqual(shaders["S_CONST"]["bytes"], 10 + len(b"#version 300 es\nvoid main() { /* const */ }"))
        self.assertEqual(shaders["S_RAW"]["bytes"], 10 + len(b"#version 300 es\nvoid main() { /* raw */ }"))
        self.assertEqual(shaders["S_UTF8"]["bytes"], 10 + len(b"// utf8-col-ok"))
        self.assertEqual(shaders["S_HEX"]["bytes"], 10 + len(b"// \x80\xff"))
        self.assertEqual(shaders["S_LINK"]["bytes"], 10 + len(raw_bytes))

        # Direct unit check: unresolvable argument must return None (never a truncated partial list).
        self.assertIsNone(
            az._parse_embed_call_args_bytes(
                b'const X = embed_shader("frag", "#version 300 es", UNKNOWN_IDENT);\n',
                1,
                11,
                "embed_shader",
                const_resolver=lambda _name: None,
            )
        )

    def test_normalize_ir_for_diff_preserves_const_for_nodes(self):
        ir_a = (
            "; fn unrolled() -> i64  [path_a/demo.goose:18, const_for=1 (4 iters, 22 nodes), inline_calls=4]\n"
            "L18     BLOCK#1 '{'\n"
        )
        ir_b = (
            "; fn unrolled() -> i64  [path_b/other.goose:18, const_for=1 (4 iters, 25 nodes), inline_calls=4]\n"
            "L18     BLOCK#1 '{'\n"
        )
        norm_a = az.normalize_ir_for_diff(ir_a)
        norm_b = az.normalize_ir_for_diff(ir_b)
        self.assertEqual(
            norm_a[0],
            "; fn unrolled() -> i64  [const_for=1 (4 iters, 22 nodes), inline_calls=4]",
        )
        self.assertEqual(
            norm_b[0],
            "; fn unrolled() -> i64  [const_for=1 (4 iters, 25 nodes), inline_calls=4]",
        )
        self.assertNotEqual(norm_a, norm_b)
        # Source-only header strips bracketed section cleanly (including filenames with commas).
        self.assertEqual(
            az.normalize_ir_for_diff("; fn f() -> void  [a, b/test, copy.goose:5]\n")[0],
            "; fn f() -> void",
        )
        self.assertEqual(
            az.normalize_ir_for_diff(
                "; fn unrolled() -> i64  [dir/test, copy.goose:18, const_for=1 (4 iters, 22 nodes), inline_calls=4]\n"
            )[0],
            "; fn unrolled() -> i64  [const_for=1 (4 iters, 22 nodes), inline_calls=4]",
        )

    def test_large_struct_return_overloads_and_shared_dep_diff(self):
        # 1. Aggregate returns with >4 scalar fields (Big: 6 i32s) vs small struct (Point: 2 i32s)
        #    must not swap ov(i32) -> Big and ov(i64) -> Point.
        prog = self.dir / "agg_overloads.goose"
        prog.write_text(
            "import os;\n"
            "struct Big { a: i32, b: i32, c: i32, d: i32, e: i32, f: i32 }\n"
            "struct Point { x: i32, y: i32 }\n"
            "fn ov(x: i32) -> Big {\n"
            "    var s = x;\n"
            "    for i in 0..x { s += i ^ (s >> 1); if s == 9999 { write_stdout(\"a\"); } }\n"
            "    return Big { a: s, b: s + 1, c: s + 2, d: s + 3, e: s + 4, f: s + 5 };\n"
            "}\n"
            "fn ov(x: i64) -> Point {\n"
            "    var s = x;\n"
            "    for i in 0..x { s += i ^ (s >> 1); if s == 9999 { write_stdout(\"b\"); } }\n"
            "    return Point { x: s as i32, y: (s + 1) as i32 };\n"
            "}\n"
            "fn main() {\n"
            "    let v: i64 = arg_count() + 5;\n"
            "    let p = ov(v);\n"
            "    let b = ov(v as i32);\n"
            "    if (p.x + p.y + b.a + b.f) == 0 { write_stdout(\"z\"); }\n"
            "    flush_stdout();\n"
            "}\n",
            encoding="utf-8",
        )
        code, jout, err = run_tool("inspect", "--ir", "--fn", "ov", "--json", str(prog))
        self.assertEqual((code, err), (0, ""), jout)
        ovs = [f for f in json.loads(jout)["functions"] if f["name"] == "ov"]
        self.assertEqual(len(ovs), 2)
        by_param = {f["wasm_params"][0]: f for f in ovs}
        self.assertEqual(by_param["i32"]["line"], 4)
        self.assertIn("fn ov(x: i32) -> Big", by_param["i32"]["ir"])
        self.assertEqual(by_param["i64"]["line"], 9)
        self.assertIn("fn ov(x: i64) -> Point", by_param["i64"]["ir"])

        # 2. Entry files at different depths sharing the same canonical dependency pair by canonical path.
        with tempfile.TemporaryDirectory(prefix="goose-shared-dep-") as dtmp:
            root = Path(dtmp)
            (root / "pkg").mkdir()
            (root / "pkg/pkg.goose").write_text(
                "import os;\n"
                "fn shared_fn(x: i64) -> i64 {\n"
                "    var s = x;\n"
                "    for i in 0..x { s += i ^ (s >> 1); if s == 9999 { write_stdout(\"s\"); } }\n"
                "    return s;\n"
                "}\n",
                encoding="utf-8",
            )
            (root / "entry1.goose").write_text(
                'import os;\n'
                'import pkg from "./pkg";\n'
                'fn main() {\n'
                '    let v = shared_fn(arg_count() + 4);\n'
                '    if v == 0 { write_stdout("z"); }\n'
                '    flush_stdout();\n'
                '}\n',
                encoding="utf-8",
            )
            (root / "sub").mkdir()
            (root / "sub/entry2.goose").write_text(
                'import os;\n'
                'import pkg from "../pkg";\n'
                'fn main() {\n'
                '    let v = shared_fn(arg_count() + 4);\n'
                '    if v == 0 { write_stdout("z"); }\n'
                '    flush_stdout();\n'
                '}\n',
                encoding="utf-8",
            )
            code2, j2, err2 = run_tool(
                "inspect",
                "--diff",
                str(root / "sub/entry2.goose"),
                "--fn",
                "shared_fn",
                "--ir",
                "--wasm",
                "--asm",
                "--json",
                str(root / "entry1.goose"),
            )
            self.assertEqual((code2, err2), (0, ""), j2)
            rows = json.loads(j2)["functions"]
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0]["status"], "unchanged")

    def test_embed_shader_namespaces_casts_embed_file_const_and_nested_comments(self):
        # Covers: #2 namespaced constants & aliases, #3 casts/parens in embed args,
        # #4 embed_file-backed constant in embed_shader, #7 nested block comments.
        with tempfile.TemporaryDirectory(prefix="goose-ns-embed-") as ntmp:
            ndir = Path(ntmp)
            common_bytes = b"#version 300 es\n// common header from embed_file\n"
            (ndir / "common.glsl").write_bytes(common_bytes)
            (ndir / "ns_a.goose").write_text(
                'namespace ns_a;\n'
                'const BODY: const u8[:] = "void main() { /* namespace A */ }";\n',
                encoding="utf-8",
            )
            (ndir / "ns_b.goose").write_text(
                'namespace ns_b;\n'
                'const BODY: const u8[:] = "void main() { /* namespace B is longer */ }";\n',
                encoding="utf-8",
            )
            prog = ndir / "main.goose"
            prog.write_text(
                'import os;\n'
                'import ns_a;\n'
                'import ns_b;\n'
                'namespace nb = ns_b;\n'
                'const COMMON: const u8[:] = embed_file("common.glsl");\n'
                'const SA: const u8[:] = embed_shader("frag", "#version 300 es", ns_a::BODY);\n'
                'const SB: const u8[:] = embed_shader("frag", "#version 300 es", nb::BODY);\n'
                'const SC: const u8[:] = embed_shader("comp" as const u8[:], ("// cast-ok" as const u8[:]));\n'
                'const SE: const u8[:] = embed_shader("frag", COMMON, "void main() { /* ef */ }");\n'
                'const SN: const u8[:] = embed_shader(/* a /* b */ c */ "comp", /* d /* e */ f */ "// nested-ok");\n'
                'fn main() {\n'
                '    write_stdout(SA);\n'
                '    write_stdout(SB);\n'
                '    write_stdout(SC);\n'
                '    write_stdout(SE);\n'
                '    write_stdout(SN);\n'
                '    flush_stdout();\n'
                '}\n',
                encoding="utf-8",
            )
            code, jout, err = run_tool("bloat", "--group-by", "section", "--wasm-only", "--json", str(prog))
            self.assertEqual((code, err), (0, ""), jout)
            data = json.loads(jout)
            shaders = {d["binding"]: d for d in data["sections"]["data_segments"] if d["kind"] == "embed_shader"}
            self.assertEqual(set(shaders.keys()), {"SA", "SB", "SC", "SE", "SN"})
            self.assertEqual(shaders["SA"]["bytes"], 10 + len(b"#version 300 es\nvoid main() { /* namespace A */ }"))
            self.assertEqual(
                shaders["SB"]["bytes"],
                10 + len(b"#version 300 es\nvoid main() { /* namespace B is longer */ }"),
            )
            self.assertEqual(shaders["SC"]["bytes"], 10 + len(b"// cast-ok"))
            self.assertEqual(
                shaders["SE"]["bytes"],
                10 + len(common_bytes) + 1 + len(b"void main() { /* ef */ }"),
            )
            self.assertEqual(shaders["SN"]["bytes"], 10 + len(b"// nested-ok"))


if __name__ == "__main__":
    unittest.main()
