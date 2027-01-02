"""Tests for tools/wasm_decode.py, `goose-tools inspect`, and `goose-tools bloat`."""

import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "bin/goose-tools"
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))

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


def run_tool(*args, cwd=ROOT):
    proc = subprocess.run(
        [str(TOOL), *args],
        cwd=str(cwd),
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
        # Check multi-memory load operand formatting
        load_insn = next(i for i in insns if i.mnemonic == "i32.load")
        self.assertIn("1 offset=16 align=4", load_insn.operands)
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
        self.assertEqual(
            set(scale_origin["instances"]),
            {"scale_sum<i64>", "scale_sum<i32>", "scale_sum<f64>"},
        )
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


if __name__ == "__main__":
    unittest.main()
