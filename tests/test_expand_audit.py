"""Tests for `goose-tools expand` and `goose-tools audit`."""
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from client import ROOT, TOOL


def run_tool(*args, cwd=ROOT):
    result = subprocess.run(
        [TOOL, *args],
        cwd=cwd,
        capture_output=True,
        text=True,
        timeout=30,
    )
    return result.returncode, result.stdout, result.stderr


class ExpandTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.main = self.root / "main.goose"

    def write(self, source):
        self.main.write_text(source, encoding="utf-8")
        return self.main

    def test_generics_functions_structs_enums(self):
        entry = self.write("""
import std;

struct Box<T> {
    value: T,
}

enum Opt<T> {
    None,
    Some { item: T },
}

fn pair_add<T>(a: T, b: T) -> T {
    return a + b;
}

fn main() {
    let bx = Box<i64> { value: pair_add(2, 3) };
    let bf = Box<f64> { value: pair_add(1.5, 2.5) };
    let o = Opt<i64>.Some { item: bx.value };
    print(bf.value, o);
}
""")
        code, out, err = run_tool("expand", "--kind", "generic", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        by_name = {item["name"]: item for item in items}
        self.assertEqual(
            set(by_name.keys()),
            {"Box<i64>", "Box<f64>", "Opt<i64>", "pair_add<i64>", "pair_add<f64>"},
        )
        self.assertEqual(by_name["Box<i64>"]["kind"], "generic")
        self.assertEqual(by_name["Box<i64>"]["typeArgs"], ["i64"])
        self.assertIn("value: i64", by_name["Box<i64>"]["code"])
        self.assertEqual(by_name["Opt<i64>"]["typeArgs"], ["i64"])
        self.assertIn("item: i64", by_name["Opt<i64>"]["code"])
        self.assertEqual(by_name["pair_add<f64>"]["typeArgs"], ["f64"])
        self.assertIn("fn pair_add(a: f64, b: f64) -> f64", by_name["pair_add<f64>"]["code"])
        for item in items:
            self.assertEqual(item["path"], str(entry))
            self.assertEqual(item["originPath"], str(entry))
            self.assertIn("start", item["range"])
            self.assertIn("end", item["range"])
            self.assertIn("start", item["originRange"])
            self.assertIn("end", item["originRange"])

        # Stdlib generics are excluded by default, included with --include-stdlib.
        code_std, out_std, err_std = run_tool(
            "expand", "--kind", "generic", "--include-stdlib", "--json", entry
        )
        self.assertEqual((code_std, err_std), (0, ""))
        self.assertGreaterEqual(len(json.loads(out_std)), len(items))

    def test_const_if_and_const_for_all_contexts(self):
        entry = self.write("""
import std;

const ENABLED: bool = true;
const DISABLED: bool = false;

struct Point {
    x: i64,
    y: i64,
}

enum Color {
    Red,
    Green,
    Blue,
}

fn stmt_demo() -> i64 {
    var acc = 0;
    const if ENABLED {
        acc += 10;
    } else {
        acc += 99;
    }
    const if DISABLED {
        acc += 500;
    }
    const for <V> in [2, 4, 6] {
        acc += V;
    }
    return acc;
}

fn make_zero<T>() -> T {
    return T {
        const for <N, A, FT> in fields<T> {
            A: default<FT>(),
        }
    };
}

fn sum_ints<T>(p: const T&) -> i64 {
    var s = 0;
    const for <N, A, FT> in fields<T> {
        const if same<FT, i64> {
            s += p.A;
        }
    }
    return s;
}

fn color_label(c: Color) -> const u8[:] {
    return match c {
        const for <N, V> in variants<Color> {
            V => N,
        }
    };
}

fn main() {
    let pt = make_zero<Point>();
    print(stmt_demo(), sum_ints(pt), color_label(Color.Blue));
}
""")
        code, out, err = run_tool("expand", "--kind", "const", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        self.assertTrue(all(it["kind"] == "const" for it in items))

        stmt_items = [it for it in items if it["name"] == "stmt_demo"]
        self.assertEqual(len(stmt_items), 3)
        self.assertIn("acc += 10;", stmt_items[0]["code"])
        self.assertNotIn("99", stmt_items[0]["code"])
        self.assertIn("empty expansion", stmt_items[1]["code"])
        self.assertIn("acc += 2;", stmt_items[2]["code"])
        self.assertIn("acc += 4;", stmt_items[2]["code"])
        self.assertIn("acc += 6;", stmt_items[2]["code"])

        zero_items = [it for it in items if it["name"] == "make_zero<Point>"]
        self.assertEqual(len(zero_items), 1)
        self.assertEqual(zero_items[0]["typeArgs"], ["Point"])
        self.assertIn("Point { x: 0, y: 0 }", zero_items[0]["code"])

        sum_items = [it for it in items if it["name"] == "sum_ints<Point>"]
        self.assertEqual(len(sum_items), 1)
        self.assertIn("s += p.x;", sum_items[0]["code"])
        self.assertIn("s += p.y;", sum_items[0]["code"])

        color_items = [it for it in items if it["name"] == "color_label"]
        self.assertEqual(len(color_items), 1)
        self.assertIn('Red => "Red"', color_items[0]["code"])
        self.assertIn('Green => "Green"', color_items[0]["code"])
        self.assertIn('Blue => "Blue"', color_items[0]["code"])

    def test_const_if_in_record_and_match_and_relative_dotdot_path(self):
        sub = self.root / "sub"
        sub.mkdir()
        entry = self.write("""
import std;

const EXTRA: bool = true;

struct Config {
    base: i64 = 1,
    extra: i64 = 2,
}

fn build_cfg() -> Config {
    return Config {
        base: 10,
        const if EXTRA {
            extra: 20,
        }
    };
}

fn classify(n: i64) -> const u8[:] {
    return match n {
        const if EXTRA {
            0 => "zero",
        },
        _ => "other",
    };
}

fn main() {
    let c = build_cfg();
    print(c.base + c.extra, classify(0));
}
""")
        code, out, err = run_tool("expand", "--kind", "const", "--json", "../main.goose", cwd=sub)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        by_name = {it["name"]: it for it in items}
        self.assertIn("build_cfg", by_name)
        self.assertIn("extra: 20", by_name["build_cfg"]["code"])
        self.assertIn("classify", by_name)
        self.assertIn('"zero"', by_name["classify"]["code"])

        # Also verify audit accepts `..` relative paths cleanly under wtime-aot.
        ac, aout, aerr = run_tool("audit", "--json", "../main.goose", cwd=sub)
        self.assertEqual((ac, aerr), (0, ""), aout)
        self.assertTrue(json.loads(aout)["capabilities"]["pure"])

    def test_coro_state_machine_and_generic_coro(self):
        entry = self.write("""
import std;

enum Cmd {
    Add { delta: i64 },
    Done,
}

coro fn accumulator(start: i64) -> i64 yield i64 resume Cmd {
    var total = start;
    loop {
        let cmd = yield total;
        match cmd {
            Add a => { total += a.delta; },
            Done => { return total; },
        }
    }
}

coro fn repeat<T>(value: T, n: i64) yield T {
    for _ in 0..n {
        yield value;
    }
}

fn main() {
    var acc = accumulator { start: 5 };
    let y1, ok1 = resume(acc, Cmd.Add { delta: 3 });
    let y2, ok2 = resume(acc, Cmd.Done);
    let final_total = result(acc);
    var rep = repeat<i64> { value: 9, n: 2 };
    let v, ok3 = resume(rep);
    print(y1, ok1, y2, ok2, final_total, v, ok3);
}
""")
        code, out, err = run_tool("expand", "--kind", "coro", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        names = [it["name"] for it in items]
        self.assertEqual(names, ["accumulator", "repeat<i64>"])

        acc = items[0]
        self.assertEqual(acc["kind"], "coro")
        self.assertEqual(acc["typeArgs"], [])
        self.assertIn("struct accumulator_state", acc["code"])
        self.assertIn("tag: u8", acc["code"])
        self.assertIn("result_0: i64", acc["code"])
        self.assertIn("total: i64", acc["code"])
        self.assertIn("struct accumulator_frame", acc["code"])
        self.assertIn("fn accumulator_resume(frame: accumulator_frame&, resumed: Cmd) -> i64, bool", acc["code"])
        self.assertIn("frame.coro_state.total = total;", acc["code"])
        self.assertIn("frame.coro_state.tag = 3;", acc["code"])
        self.assertIn("fn accumulator_result(frame: const accumulator_frame&) -> i64", acc["code"])

        rep = items[1]
        self.assertEqual(rep["typeArgs"], ["i64"])
        self.assertIn("for_i: i64", rep["code"])
        self.assertIn("for_end: i64", rep["code"])
        self.assertIn("frame.coro_state.for_i = for_i;", rep["code"])
        self.assertIn("frame.coro_state.for_end = for_end;", rep["code"])

    def test_filter_no_format_and_text_output(self):
        entry = self.write("""
import std;

fn id<T>(x: T) -> T {
    return x;
}

fn dbl<T>(x: T) -> T {
    return x + x;
}

fn main() {
    print(id(1), dbl(2));
}
""")
        code, out, err = run_tool("expand", "--filter", "dbl", "--json", entry)
        self.assertEqual((code, err), (0, ""))
        items = json.loads(out)
        self.assertEqual([it["name"] for it in items], ["dbl<i64>"])

        code_raw, out_raw, err_raw = run_tool(
            "expand", "--filter", "dbl", "--no-format", entry
        )
        self.assertEqual((code_raw, err_raw), (0, ""))
        self.assertIn("=== generic: dbl<i64>", out_raw)
        self.assertIn("fn dbl(x: i64) -> i64", out_raw)

        # Formatted vs --no-format both succeed and produce valid output.
        code_fmt, out_fmt, err_fmt = run_tool("expand", "--filter", "dbl", entry)
        self.assertEqual((code_fmt, err_fmt), (0, ""))
        self.assertIn("=== generic: dbl<i64>", out_fmt)

    def test_error_cases(self):
        # Missing file
        code, out, err = run_tool("expand", self.root / "missing.goose")
        self.assertEqual(code, 2)
        self.assertIn("cannot open file", err)

        # Unknown --kind
        entry = self.write("fn main() {}\n")
        code, out, err = run_tool("expand", "--kind", "bogus", entry)
        self.assertEqual(code, 2)
        self.assertIn("unknown --kind", err)

        # Missing entry argument
        code, out, err = run_tool("expand")
        self.assertEqual(code, 2)
        self.assertIn("usage: goose-tools expand", err)

        # Help exits 0
        code, out, err = run_tool("expand", "--help")
        self.assertEqual((code, err), (0, ""))
        self.assertIn("usage: goose-tools expand", out)

        # Type error -> exit 2, stderr in text mode, valid JSON error in --json mode
        bad = self.write("fn main() { print(undefined_var); }\n")
        code, out, err = run_tool("expand", bad)
        self.assertEqual((code, out), (2, ""))
        self.assertIn("unknown name", err)

        code_j, out_j, err_j = run_tool("expand", "--json", bad)
        self.assertEqual((code_j, err_j), (2, ""))
        payload = json.loads(out_j)
        self.assertEqual(payload["error"], "check failed")
        self.assertGreaterEqual(len(payload["diagnostics"]), 1)
        self.assertIn("unknown name", payload["diagnostics"][0]["message"])


class AuditTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.main = self.root / "main.goose"

    def write(self, source):
        self.main.write_text(source, encoding="utf-8")
        return self.main

    def test_pure_program_capabilities_and_clean_gates(self):
        entry = self.write("""
import std;

fn add(a: i64, b: i64) -> i64 {
    return a + b;
}

fn main() {
    print(add(2, 3));
}
""")
        code, out, err = run_tool(
            "audit",
            "--json",
            "--fail-on", "extern",
            "--fail-on", "trusted",
            "--fail-on", "unsafe-cast",
            "--fail-on", "embed",
            "--fail-on", "thread-global",
            entry,
        )
        self.assertEqual((code, err), (0, ""), out)
        rep = json.loads(out)
        self.assertEqual(rep["externs"], [])
        self.assertEqual(rep["trusted"], [])
        self.assertEqual(rep["unsafeCasts"], [])
        self.assertEqual(rep["embeds"], [])
        self.assertEqual(rep["threads"], [])
        self.assertTrue(rep["capabilities"]["pure"])
        self.assertEqual(rep["capabilities"]["required"], ["pure"])
        self.assertEqual(rep["capabilities"]["wtimeFlags"], [])
        self.assertEqual(rep["failedGates"], [])

        code_t, out_t, err_t = run_tool("audit", entry)
        self.assertEqual((code_t, err_t), (0, ""))
        self.assertIn("pure (no host capabilities required)", out_t)

    def test_os_capabilities_files_env_time_random_process_stdio(self):
        entry = self.write("""
import std;
import os;

fn main() {
    var buf: u8[>..] = [];
    let _ = read_file("nonexistent.txt", buf);
    let _ = env("HOME", buf);
    let t = clock_ns();
    let r = random_seed();
    let n = arg_count();
    write_stdout("hi");
    print(t, r, n);
}
""")
        code, out, err = run_tool("audit", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        rep = json.loads(out)
        self.assertFalse(rep["capabilities"]["pure"])
        self.assertEqual(
            set(rep["capabilities"]["required"]),
            {"files", "env", "stdio", "time", "random", "process"},
        )
        self.assertEqual(rep["capabilities"]["wtimeFlags"], ["--allow-files", "--allow-env"])
        # Without --include-stdlib, stdlib externs do not trigger --fail-on extern.
        code_f, _, _ = run_tool("audit", "--fail-on", "extern", entry)
        self.assertEqual(code_f, 0)
        # With --include-stdlib, stdlib externs ARE reported and trigger --fail-on extern.
        code_inc, out_inc, err_inc = run_tool(
            "audit", "--include-stdlib", "--fail-on", "extern", "--json", entry
        )
        self.assertEqual((code_inc, err_inc), (1, ""))
        rep_inc = json.loads(out_inc)
        self.assertTrue(any(e["stdlib"] and e["symbol"] == "gs_os_read_file" and e["reachable"]
                            for e in rep_inc["externs"]))
        self.assertIn("extern", rep_inc["failedGates"])

    def test_full_audit_findings_and_fail_on_gates(self):
        (self.root / "asset.txt").write_text("hello goose\n", encoding="utf-8")
        (self.root / "tri.frag").write_text("void main() {}\n", encoding="utf-8")
        entry = self.write("""
import std;
import os;

extern fn host_used(x: i64) -> i64 = "c_host_used";
extern fn host_unused() -> i64 = "c_host_unused";

extern "libdemo" {
    fn demo_api(v: i64) -> i64 = "demo_c_api";
}

trusted fn mint_handle(v: i64) -> linear i64 {
    return v as linear i64;
}

trusted fn drop_handle(h: linear i64) -> i64 {
    return h as i64;
}

trusted fn unused_trusted(v: i64) -> linear i64 {
    return v as linear i64;
}

const ASSET: const u8[:] = embed_file("asset.txt");
const FRAG: const u8[:] = embed_shader("tri.frag");
const VERT: const u8[:] = embed_shader("vert", "void main() {}");

var worker_scale: i64 = 3;
let worker_bias: i64 = 7;

struct Msg {
    val: i64,
}

fn compute(x: i64) -> i64 {
    return x * worker_scale;
}

thread_fn worker(seed: i64) {
    let v = compute(seed) + worker_bias;
    let m, ok = qpoll<Msg>();
    if ok {
        qput(Msg { val: m.val + v });
    }
}

fn main() {
    let h = mint_handle(9);
    let raw = drop_handle(h);
    let byte = raw as! u8;
    var num: i64 = 1;
    let opt_ref: i64? = num;
    let cast_ref: u64? = opt_ref as! u64?;
    var buf: u8[>..] = [];
    let _ = env("USER", buf);
    let w = thread_spawn(worker, 2);
    qput(Msg { val: 4 });
    thread_wait(w);
    print(host_used(byte as i64), demo_api(1), cast_ref != null, ASSET.len, FRAG.len, VERT.len);
}
""")
        code, out, err = run_tool("audit", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        rep = json.loads(out)

        # 1. externs
        ext_by_name = {e["name"]: e for e in rep["externs"]}
        self.assertEqual(set(ext_by_name.keys()), {"host_used", "host_unused", "demo_api"})
        self.assertEqual(ext_by_name["host_used"]["symbol"], "c_host_used")
        self.assertTrue(ext_by_name["host_used"]["reachable"])
        self.assertFalse(ext_by_name["host_used"]["stdlib"])
        self.assertFalse(ext_by_name["host_unused"]["reachable"])
        self.assertEqual(ext_by_name["demo_api"]["library"], "libdemo")
        self.assertTrue(ext_by_name["demo_api"]["reachable"])

        # 2. trusted & unsafe casts
        tr_by_name = {t["name"]: t for t in rep["trusted"]}
        self.assertEqual(set(tr_by_name.keys()), {"mint_handle", "drop_handle", "unused_trusted"})
        self.assertTrue(tr_by_name["mint_handle"]["reachable"])
        self.assertTrue(tr_by_name["drop_handle"]["reachable"])
        self.assertFalse(tr_by_name["unused_trusted"]["reachable"])

        self.assertTrue(rep["unsafeRefCast"]["detected"])
        self.assertTrue(rep["unsafeRefCast"]["exact"])
        self.assertEqual(rep["unsafeRefCast"]["userRefCastCount"], 1)
        self.assertEqual(len(rep["unsafeCasts"]), 2)
        self.assertEqual(
            [(c["sourceType"], c["targetType"], c["refCast"]) for c in rep["unsafeCasts"]],
            [("i64", "u8", False), ("i64?", "u64?", True)],
        )

        # 3. embeds
        self.assertEqual(len(rep["embeds"]), 3)
        self.assertEqual(rep["embeds"][0]["kind"], "embed_file")
        self.assertEqual(rep["embeds"][0]["asset"], str(self.root / "asset.txt"))
        self.assertEqual(rep["embeds"][0]["bytes"], 12)
        self.assertEqual(rep["embeds"][1]["kind"], "embed_shader")
        self.assertEqual(rep["embeds"][1]["stage"], "frag")
        self.assertEqual(rep["embeds"][1]["asset"], str(self.root / "tri.frag"))
        self.assertEqual(rep["embeds"][2]["kind"], "embed_shader")
        self.assertEqual(rep["embeds"][2]["stage"], "vert")
        self.assertEqual(rep["embeds"][2]["asset"], "<inline:vert>")

        # 4. thread_fn isolation
        self.assertEqual(len(rep["threads"]), 1)
        th = rep["threads"][0]
        self.assertEqual(th["name"], "worker")
        self.assertFalse(th["mainThreadOnly"])
        self.assertEqual(
            [(g["name"], g["type"], g["mutable"]) for g in th["globals"]],
            [("worker_scale", "i64", True), ("worker_bias", "i64", False)],
        )
        self.assertEqual(len(th["queues"]), 1)
        self.assertEqual(th["queues"][0]["type"], "Msg")
        self.assertEqual(set(th["queues"][0]["ops"]), {"qput", "qpoll"})

        # 5. capabilities
        self.assertEqual(set(rep["capabilities"]["required"]), {"env", "ffi"})
        self.assertEqual(rep["capabilities"]["wtimeFlags"], ["--allow-env"])

        # 6. Each --fail-on gate independently exits 1
        for gate in ("extern", "trusted", "unsafe-cast", "embed", "thread-global"):
            with self.subTest(gate=gate):
                gc, gout, gerr = run_tool("audit", "--fail-on", gate, "--json", entry)
                self.assertEqual((gc, gerr), (1, ""))
                self.assertEqual(json.loads(gout)["failedGates"], [gate])

        # Repeatable --fail-on lists all triggered gates
        gc, gout, gerr = run_tool(
            "audit", "--fail-on", "extern", "--fail-on", "embed", "--json", entry
        )
        self.assertEqual((gc, gerr), (1, ""))
        self.assertEqual(json.loads(gout)["failedGates"], ["extern", "embed"])

    def test_main_thread_only_build_file(self):
        pkg_dir = self.root / "gui"
        pkg_dir.mkdir()
        (pkg_dir / "gui.goose").write_text(
            'extern fn ui_tick() = "c_ui_tick";\n', encoding="utf-8"
        )
        (pkg_dir / "gui.build").write_text(
            "main_thread_only = true;\n", encoding="utf-8"
        )
        entry = self.write(
            'import gui from "./gui";\n'
            'extern fn bg_helper() = "c_bg_helper";\n'
            "fn main() { ui_tick(); bg_helper(); }\n"
        )
        code, out, err = run_tool("audit", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        rep = json.loads(out)
        by_name = {e["name"]: e for e in rep["externs"]}
        self.assertEqual(set(by_name.keys()), {"ui_tick", "bg_helper"})
        self.assertTrue(by_name["ui_tick"]["mainThreadOnly"])
        self.assertTrue(by_name["ui_tick"]["reachable"])
        self.assertFalse(by_name["bg_helper"]["mainThreadOnly"])
        self.assertTrue(by_name["bg_helper"]["reachable"])

    def test_include_stdlib_trusted_slice_pool(self):
        entry = self.write("""
import std;
import slice_pool;

fn main() {
    var pool = slice_pool<i64> {};
    let s = take_slice(pool, 4);
    release(pool, s);
}
""")
        code, out, err = run_tool("audit", "--fail-on", "trusted", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        self.assertEqual(json.loads(out)["trusted"], [])

        code_inc, out_inc, err_inc = run_tool(
            "audit", "--include-stdlib", "--fail-on", "trusted", "--json", entry
        )
        self.assertEqual((code_inc, err_inc), (1, ""))
        rep = json.loads(out_inc)
        names = {t["name"]: t["reachable"] for t in rep["trusted"] if t["stdlib"]}
        self.assertTrue(names.get("take_slice"))
        self.assertTrue(names.get("release"))

    def test_error_cases(self):
        # Missing file
        code, out, err = run_tool("audit", self.root / "absent.goose")
        self.assertEqual(code, 2)
        self.assertIn("cannot open file", err)

        # Unknown --fail-on kind
        entry = self.write("fn main() {}\n")
        code, out, err = run_tool("audit", "--fail-on", "unknown-kind", entry)
        self.assertEqual(code, 2)
        self.assertIn("unknown --fail-on kind", err)

        # Missing entry argument
        code, out, err = run_tool("audit")
        self.assertEqual(code, 2)
        self.assertIn("usage: goose-tools audit", err)

        # Help exits 0
        code, out, err = run_tool("audit", "--help")
        self.assertEqual((code, err), (0, ""))
        self.assertIn("usage: goose-tools audit", out)

        # Parse/type error -> exit 2
        bad = self.write("fn main( {\n")
        code, out, err = run_tool("audit", bad)
        self.assertEqual((code, out), (2, ""))
        self.assertTrue(len(err) > 0)

        code_j, out_j, err_j = run_tool("audit", "--json", bad)
        self.assertEqual((code_j, err_j), (2, ""))
        payload = json.loads(out_j)
        self.assertEqual(payload["error"], "check failed")
        self.assertGreaterEqual(len(payload["diagnostics"]), 1)


if __name__ == "__main__":
    unittest.main()
