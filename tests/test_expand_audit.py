"""Tests for `goose-tools expand` and `goose-tools audit`."""
import atexit
import hashlib
import json
import os
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

from client import ROOT, TOOL

_GOOSEW_CACHE = None
_GOOSEW_STAGE = None


def resolve_goosew():
    global _GOOSEW_CACHE, _GOOSEW_STAGE
    if _GOOSEW_CACHE is not None:
        return _GOOSEW_CACHE

    env_gw = os.environ.get("GOOSEW")
    if env_gw and os.path.isfile(env_gw) and os.access(env_gw, os.X_OK):
        _GOOSEW_CACHE = env_gw
        return _GOOSEW_CACHE

    tc_path = Path(ROOT) / "toolchain.sh"
    pkg = ""
    sha = ""
    if tc_path.is_file():
        tc = tc_path.read_text(encoding="utf-8")
        m_pkg = re.search(r"^\s*pkg=(\S+)", tc, re.M)
        m_sha = re.search(r"goose-to-wasm/releases/download/[^\n]*\\\s*\n\s*([0-9a-f]{64})", tc)
        if m_pkg:
            pkg = m_pkg.group(1)
        if m_sha:
            sha = m_sha.group(1)

    if pkg:
        home_gw = Path.home() / ".local" / "opt" / pkg / "bin" / "goosew"
        if home_gw.is_file() and os.access(home_gw, os.X_OK):
            _GOOSEW_CACHE = str(home_gw)
            return _GOOSEW_CACHE

    if pkg and sha:
        archive = Path(ROOT) / "build" / f"{sha}.tar.gz"
        if archive.is_file():
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            if digest == sha:
                stage = tempfile.TemporaryDirectory()
                _GOOSEW_STAGE = stage
                atexit.register(stage.cleanup)
                with tarfile.open(archive, "r:gz") as tf:
                    tf.extractall(stage.name)
                cand = Path(stage.name) / pkg / "bin" / "goosew"
                if cand.is_file() and os.access(cand, os.X_OK):
                    _GOOSEW_CACHE = str(cand)
                    return _GOOSEW_CACHE

    which_gw = shutil.which("goosew")
    if which_gw:
        _GOOSEW_CACHE = which_gw
        return _GOOSEW_CACHE

    _GOOSEW_CACHE = ""
    return _GOOSEW_CACHE


def run_goosew(*args, cwd):
    goosew = resolve_goosew()
    assert goosew and os.path.isfile(goosew), "pinned goosew compiler not found"
    env = dict(os.environ, GOOSEW_DAEMON="0")
    return subprocess.run(
        [goosew, *args],
        cwd=cwd,
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )


def make_custom_stdlib(base_dir):
    stdlib_dir = base_dir / "custom_stdlib"
    stdlib_dir.mkdir()
    real_std = Path(ROOT) / "build" / "stdlib"
    for item in real_std.iterdir():
        os.symlink(item, stdlib_dir / item.name)
    return stdlib_dir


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

    def test_excludes_unresolved_generic_specializations(self):
        entry = self.write("""
import std;

struct Box<T> {
    val: T,
}

fn make_arr<T>(x: T) -> Box<T[1]> {
    return Box<T[1]> { val: [x] };
}

fn wrap<T>(x: T) -> Box<T> {
    return Box<T> { val: x };
}

fn main() {
    let b = wrap<i64>(42);
    print(b.val);
}
""")
        code, out, err = run_tool("expand", "--kind", "generic", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        self.assertEqual([it["name"] for it in items], ["Box<i64>", "wrap<i64>"])

    def test_bound_anonymous_callbacks_render_helpers(self):
        entry = self.write("""
import std;

fn apply<T, F>(x: T) -> T {
    return F(x);
}

fn apply_val<T>(x: T, f: fn(T) -> T) -> T {
    return f(x);
}

fn inc(n: i64) -> i64 {
    return n + 1;
}

fn main() {
    let a = apply(10) { v => v + 1 };
    let b = apply(20) { it * 2 };
    let c = apply_val(30, inc);
    print(a, b, c);
}
""")
        code, out, err = run_tool("expand", "--kind", "generic", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        apply_items = [it for it in items if it["name"].startswith("apply<")]
        self.assertEqual(len(apply_items), 2)
        codes = "\n".join(it["code"] for it in apply_items)
        self.assertIn("fn __callback_0(v: i64) -> i64", codes)
        self.assertIn("return v + 1;", codes)
        self.assertIn("fn __callback_0(it: i64) -> i64", codes)
        self.assertIn("return it * 2;", codes)
        self.assertIn("return __callback_0(x);", codes)
        self.assertNotIn("{(x)", codes)
        for it in apply_items:
            self.assertEqual(it["typeArgs"], ["i64", "fn(i64) -> i64"])
            # Rendered snippet must be valid parseable Goose.
            fmt_res = subprocess.run(
                [TOOL, "fmt"],
                input=it["code"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(fmt_res.returncode, 0, fmt_res.stderr)

    def test_coro_multi_yield_dispatch_and_loop_restoration(self):
        entry = self.write("""
import std;

coro fn seq(x: i64) -> i64 yield i64 {
    let a = x + 1;
    yield a;
    let b = a * 2;
    yield b;
    return b + 1;
}

coro fn counter(n: i64) -> i64 yield i64 {
    for i in 0..n {
        yield i * 10;
    }
    return -1;
}

fn main() {
    var s = seq { x: 3 };
    let v1, ok1 = resume(s);
    var c = counter { n: 4 };
    let v2, ok2 = resume(c);
    print(v1, ok1, v2, ok2);
}
""")
        code, out, err = run_tool("expand", "--kind", "coro", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        by_name = {it["name"]: it for it in json.loads(out)}
        self.assertEqual(set(by_name.keys()), {"seq", "counter"})

        seq_code = by_name["seq"]["code"]
        self.assertIn("match frame.coro_state.tag", seq_code)
        self.assertIn("0 => {", seq_code)
        self.assertIn("3 => {", seq_code)
        self.assertIn("var a: i64 = frame.coro_state.a;", seq_code)
        self.assertIn("4 => {", seq_code)
        self.assertIn("var b: i64 = frame.coro_state.b;", seq_code)
        self.assertIn("1 => {", seq_code)

        ctr_code = by_name["counter"]["code"]
        self.assertIn("var for_i: i64 = default<i64>();", ctr_code)
        self.assertIn("var for_end: i64 = default<i64>();", ctr_code)
        self.assertIn("match resume_tag", ctr_code)
        self.assertIn("for_i = frame.coro_state.for_i;", ctr_code)
        self.assertIn("for_end = frame.coro_state.for_end;", ctr_code)
        self.assertIn("while (resume_tag == 0 && for_i < for_end) || resume_tag == 3", ctr_code)
        self.assertNotIn("let i = for_i;", ctr_code)

    def test_unary_cast_precedence_and_nested_negation(self):
        entry = self.write("""
import std;

fn ops<T>(b: bool, x: T) -> i64 {
    let a = (!b) as i64;
    let u = (-x) as! u64;
    let c = -(-x);
    let d = -(-1);
    return a + (u as! i64) + (c as i64) + d;
}

fn main() {
    print(ops<i64>(false, 5));
}
""")
        code, out, err = run_tool("expand", "--kind", "generic", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        self.assertEqual(len(items), 1)
        snippet = items[0]["code"]
        self.assertIn("(!b) as i64", snippet)
        self.assertIn("(-x) as! u64", snippet)
        self.assertIn("-(-x)", snippet)
        self.assertIn("-(-1)", snippet)
        self.assertNotIn("--x", snippet)
        self.assertNotIn("!b as i64", snippet)

    def test_generic_default_expression_type_substitution(self):
        entry = self.write("""
import std;

struct Box<T> {
    v: T = default<T>(),
}

enum Maybe<T> {
    None,
    Some {
        v: T = default<T>(),
    },
}

fn take_default<T>(x: T = default<T>()) -> T {
    return x;
}

fn main() {
    let b = Box<i64> {};
    let m = Maybe<i64>.Some {};
    let y = take_default<i64>();
    print(b.v, m, y);
}
""")
        code, out, err = run_tool("expand", "--kind", "generic", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        by_name = {it["name"]: it["code"] for it in json.loads(out)}
        self.assertEqual(set(by_name.keys()), {"Box<i64>", "Maybe<i64>", "take_default<i64>"})
        for name, snippet in by_name.items():
            with self.subTest(name=name):
                self.assertIn("default<i64>()", snippet)
                self.assertNotIn("default<T>()", snippet)

    def test_const_sites_in_lazily_parsed_stdlib_bodies(self):
        stdlib_dir = make_custom_stdlib(self.root)
        (stdlib_dir / "mylib.goose").write_text(
            """
const FLAG: bool = true;

fn lib_choice() -> i64 {
    const if FLAG {
        return 77;
    } else {
        return 88;
    }
}
""",
            encoding="utf-8",
        )
        entry = self.write("""
import std;
import mylib;

fn main() {
    print(lib_choice());
}
""")
        code_no, out_no, err_no = run_tool(
            "expand", "--stdlib", stdlib_dir, "--kind", "const", "--filter", "lib_choice", "--json", entry
        )
        self.assertEqual((code_no, err_no), (0, ""), out_no)
        self.assertEqual(json.loads(out_no), [])

        code, out, err = run_tool(
            "expand",
            "--stdlib",
            stdlib_dir,
            "--include-stdlib",
            "--kind",
            "const",
            "--filter",
            "lib_choice",
            "--json",
            entry,
        )
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["name"], "lib_choice")
        self.assertIn("return 77;", items[0]["code"])
        self.assertNotIn("88", items[0]["code"])
        # Deferred stdlib `const if` range covers through the closing `}` of the else branch.
        self.assertEqual(items[0]["range"]["start"], {"line": 4, "character": 4})
        self.assertEqual(items[0]["range"]["end"], {"line": 8, "character": 5})
        self.assertEqual(items[0]["originRange"], items[0]["range"])

    def test_const_expansions_in_cloned_nested_functions(self):
        entry = self.write("""
import std;

fn outer<T>(x: T) -> i64 {
    fn inner() -> i64 {
        const if same<T, i64> {
            return 111;
        } else {
            return 222;
        }
    }
    return inner();
}

fn main() {
    print(outer<i64>(1), outer<f64>(1.0));
}
""")
        code, out, err = run_tool("expand", "--kind", "const", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        by_name = {it["name"]: it for it in json.loads(out)}
        self.assertEqual(set(by_name.keys()), {"outer<i64>::inner", "outer<f64>::inner"})
        self.assertIn("return 111;", by_name["outer<i64>::inner"]["code"])
        self.assertIn("return 222;", by_name["outer<f64>::inner"]["code"])

    def test_preserves_non_utf8_bytes_in_string_literals(self):
        entry = self.write(r"""
import std;

const ON: bool = true;

fn raw_bytes<T>(x: T) -> const u8[:] {
    const if ON {
        return "\xff\xfeA";
    }
    return "";
}

fn main() {
    print(raw_bytes<i64>(1).len);
}
""")
        code_t, out_t, err_t = run_tool("expand", "--kind", "all", entry)
        self.assertEqual((code_t, err_t), (0, ""), out_t)
        self.assertIn(r'"\xff\xfeA"', out_t)
        self.assertNotIn("\ufffd", out_t)

        code_j, out_j, err_j = run_tool("expand", "--kind", "all", "--json", entry)
        self.assertEqual((code_j, err_j), (0, ""), out_j)
        items = json.loads(out_j)
        self.assertEqual(len(items), 2)
        for it in items:
            self.assertIn(r'"\xff\xfeA"', it["code"])
            self.assertNotIn("\ufffd", it["code"])

    def test_non_generic_coro_const_omits_synthetic_frame_args(self):
        entry = self.write("""
import std;

const DOUBLE: bool = true;

coro fn series(n: i64) yield i64 {
    const if DOUBLE {
        yield n * 2;
    } else {
        yield n;
    }
}

coro fn gen_series<T>(x: T) yield i64 {
    const if same<T, i64> {
        yield 10;
    } else {
        yield 20;
    }
}

fn main() {
    var s = series { n: 5 };
    let v0, ok0 = resume(s);
    var a = gen_series<i64> { x: 1 };
    let v1, ok1 = resume(a);
    print(v0, ok0, v1, ok1);
}
""")
        code, out, err = run_tool("expand", "--kind", "const", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        by_name = {it["name"]: it for it in json.loads(out)}
        self.assertEqual(set(by_name.keys()), {"series", "gen_series<i64>"})
        self.assertEqual(by_name["series"]["typeArgs"], [])
        self.assertIn("yield n * 2;", by_name["series"]["code"])
        self.assertEqual(by_name["gen_series<i64>"]["typeArgs"], ["i64"])
        self.assertIn("yield 10;", by_name["gen_series<i64>"]["code"])

    def test_coro_control_flow_multi_yield_continue_nested_loops_and_hoisted_fn(self):
        entry = self.write("""
import std;

coro fn two_yields_in_loop(n: i64) -> i64 yield i64 {
    var log = 0;
    for i in 0..n {
        log += 1;
        yield i;
        log += 10;
        yield i + 10;
        log += 100;
    }
    return log;
}

coro fn skip_one(n: i64) yield i64 {
    for i in 0..n {
        var k = 0;
        while k < 2 {
            k += 1;
            if k == 1 { continue; }
        }
        if i == 1 { continue; }
        yield i;
    }
}

coro fn grid(n: i64, m: i64) yield i64 {
    for i in 0..n {
        for j in 0..m {
            yield i * 10 + j;
        }
    }
}

coro fn with_helper(n: i64) -> i64 yield i64 {
    fn double(v: i64) -> i64 {
        return v * 2;
    }
    yield double(n);
    return double(n + 1);
}

fn main() {
    var c1 = two_yields_in_loop { n: 2 };
    loop {
        let v, ok = resume(c1);
        if !ok { break; }
        print("c1:", v);
    }
    print("c1_res:", result(c1));

    var c2 = skip_one { n: 4 };
    loop {
        let v, ok = resume(c2);
        if !ok { break; }
        print("c2:", v);
    }

    var c3 = grid { n: 2, m: 3 };
    loop {
        let v, ok = resume(c3);
        if !ok { break; }
        print("c3:", v);
    }

    var c4 = with_helper { n: 3 };
    loop {
        let v, ok = resume(c4);
        if !ok { break; }
        print("c4:", v);
    }
    print("c4_res:", result(c4));
}
""")
        code, out, err = run_tool("expand", "--kind", "coro", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        by_name = {it["name"]: it["code"] for it in items}
        self.assertEqual(set(by_name.keys()), {"two_yields_in_loop", "skip_one", "grid", "with_helper"})

        # 1. Multi-yield loop resumes at exact suspension tag without replaying earlier statements/yields.
        ty_code = by_name["two_yields_in_loop"]
        self.assertIn("} else if resume_tag == 3 {", ty_code)
        self.assertIn("} else if resume_tag == 4 {", ty_code)
        self.assertNotIn("resume_tag != 3", ty_code)

        # 2. `continue` in lowered `for` advances `for_i`, while inner `while` `continue` does not.
        sk_code = by_name["skip_one"]
        self.assertIn("if i == 1 {\n                for_i += 1;\n                continue;\n            }", sk_code)
        self.assertIn("if k == 1 {\n                    continue;\n                }", sk_code)

        # 3. Nested range loops use disambiguated state slot names consistently in saves and restores.
        gr_code = by_name["grid"]
        self.assertIn("frame.coro_state.for_i = for_i;", gr_code)
        self.assertIn("frame.coro_state.for_i_2 = for_i_2;", gr_code)
        self.assertIn("frame.coro_state.for_end_2 = for_end_2;", gr_code)
        self.assertNotIn("frame.coro_state.for_i_2 = for_i;", gr_code)

        # 4. Nested `fn double` is hoisted above `match frame.coro_state.tag`.
        wh_code = by_name["with_helper"]
        self.assertLess(wh_code.index("fn double("), wh_code.index("match frame.coro_state.tag"))

        # Runtime equivalence check: compile and run the expanded state machines with pinned goosew!
        self.assertTrue(resolve_goosew(), "pinned goosew compiler must be available")
        expanded_src = (
            "import std;\n\n"
            + "\n\n".join(it["code"] for it in items)
            + """

fn main() {
    var c1 = two_yields_in_loop_frame { n: 2, coro_state: default<two_yields_in_loop_state>() };
    loop {
        let v, ok = two_yields_in_loop_resume(c1);
        if !ok { break; }
        print("c1:", v);
    }
    print("c1_res:", two_yields_in_loop_result(c1));

    var c2 = skip_one_frame { n: 4, coro_state: default<skip_one_state>() };
    loop {
        let v, ok = skip_one_resume(c2);
        if !ok { break; }
        print("c2:", v);
    }

    var c3 = grid_frame { n: 2, m: 3, coro_state: default<grid_state>() };
    loop {
        let v, ok = grid_resume(c3);
        if !ok { break; }
        print("c3:", v);
    }

    var c4 = with_helper_frame { n: 3, coro_state: default<with_helper_state>() };
    loop {
        let v, ok = with_helper_resume(c4);
        if !ok { break; }
        print("c4:", v);
    }
    print("c4_res:", with_helper_result(c4));
}
"""
        )
        exp_file = self.root / "expanded_coros.goose"
        exp_file.write_text(expanded_src, encoding="utf-8")
        orig_run = run_goosew("--run", str(entry), cwd=self.root)
        exp_run = run_goosew("--run", str(exp_file), cwd=self.root)
        self.assertEqual((orig_run.returncode, orig_run.stderr), (0, ""))
        self.assertEqual((exp_run.returncode, exp_run.stderr), (0, ""))
        self.assertEqual(exp_run.stdout, orig_run.stdout)
        self.assertFalse((Path(ROOT) / "out.wasm").exists())

    def test_callback_helper_preserves_colliding_caller_captures(self):
        entry = self.write("""
import std;

fn apply<T, F>(x: T) -> T {
    return F(x);
}

fn main() {
    let x = 5;
    var acc = 10;
    let a = apply(10) { v => v + x };
    let b = apply(20) { v => acc += v; v + acc };
    print(a, b, acc);
}
""")
        code, out, err = run_tool("expand", "--kind", "generic", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        self.assertEqual(len(items), 2)
        codes = "\n".join(it["code"] for it in items)
        self.assertIn("fn apply(x: i64, __cap_x: i64) -> i64", codes)
        self.assertIn("fn apply(x: i64, __cap_acc: i64&) -> i64", codes)
        self.assertIn("fn __callback_0(v: i64, __cap_x: i64) -> i64", codes)
        self.assertIn("return v + __cap_x;", codes)
        self.assertIn("return __callback_0(x, __cap_x);", codes)
        self.assertIn("fn __callback_0(v: i64, __cap_acc: i64&) -> i64", codes)
        self.assertIn("return __callback_0(x, __cap_acc);", codes)
        self.assertNotIn("return v + x;", codes)
        for idx, it in enumerate(items):
            fmt_res = subprocess.run(
                [TOOL, "fmt"],
                input=it["code"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(fmt_res.returncode, 0, fmt_res.stderr)
            # Expanded specialization with captured caller bindings must type-check standalone.
            chk = self.root / f"expanded_cb_{idx}.goose"
            chk.write_text("import std;\n\n" + it["code"] + "\nfn main() {}\n", encoding="utf-8")
            chk_res = run_goosew("--check", str(chk), cwd=self.root)
            self.assertEqual((chk_res.returncode, chk_res.stderr), (0, ""), it["code"])

    def test_coro_yields_in_control_flow_conditions_and_tail_match(self):
        entry = self.write("""
import std;

coro fn cond_if(n: i64) -> i64 yield i64 resume bool {
    if (yield n) {
        return 7;
    }
    return 9;
}

coro fn cond_if_cmp(n: i64) -> i64 yield i64 resume i64 {
    if (yield n) > 0 {
        yield 100;
        return 7;
    }
    return 9;
}

coro fn else_if_yield(a: i64) -> i64 yield i64 resume bool {
    if a > 0 {
        yield 1;
        return 10;
    } else if (yield 2) {
        yield 3;
        return 20;
    } else {
        yield 4;
        return 30;
    }
}

coro fn cond_while(n: i64) -> i64 yield i64 resume bool {
    var acc = 0;
    while (yield n + acc) {
        acc += 1;
        yield acc * 10;
    }
    return acc;
}

coro fn while_cmp_yield(n: i64) -> i64 yield i64 resume i64 {
    var sum = 0;
    while (yield n + sum) > 0 {
        sum += 1;
        yield sum * 100;
    }
    return sum;
}

coro fn cond_match(n: i64) -> i64 yield i64 resume i64 {
    match (yield n) {
        1 => {
            yield 11;
            return 101;
        },
        2 => {
            yield 22;
            return 202;
        },
        _ => {
            yield 33;
            return 303;
        },
    }
}

coro fn match_expr_yield(n: i64) -> i64 yield i64 resume i64 {
    match (yield n) + 1 {
        2 => {
            yield 20;
            return 200;
        },
        _ => {
            yield 30;
            return 300;
        },
    }
}

fn main() {
    var c1a = cond_if { n: 5 };
    let v1a, ok1a = resume(c1a, false);
    let _, ok1a2 = resume(c1a, true);
    print("1a:", v1a, ok1a, ok1a2, result(c1a));

    var c1af = cond_if { n: 6 };
    let v1af, _ = resume(c1af, false);
    let _, _ = resume(c1af, false);
    print("1af:", v1af, result(c1af));

    var c1b = cond_if_cmp { n: 3 };
    let v1b1, _ = resume(c1b, 0);
    let v1b2, _ = resume(c1b, 5);
    let _, ok1b3 = resume(c1b, 0);
    print("1b:", v1b1, v1b2, ok1b3, result(c1b));

    for a in [1, 0] {
        for r in [true, false] {
            var ce = else_if_yield { a: a };
            loop {
                let v, ok = resume(ce, r);
                if !ok { break; }
                print("ei:", a, r, v);
            }
            print("eir:", a, r, result(ce));
        }
    }

    var c1c = cond_while { n: 1 };
    let w1, _ = resume(c1c, false);
    let w2, _ = resume(c1c, true);
    let w3, _ = resume(c1c, false);
    let w4, _ = resume(c1c, true);
    let w5, _ = resume(c1c, false);
    let _, wok = resume(c1c, false);
    print("1c:", w1, w2, w3, w4, w5, wok, result(c1c));

    var cw = while_cmp_yield { n: 1 };
    let a1, _ = resume(cw, 0);
    let a2, _ = resume(cw, 5);
    let a3, _ = resume(cw, 0);
    let _, aok = resume(cw, -1);
    print("wc:", a1, a2, a3, aok, result(cw));

    var c1d = cond_match { n: 4 };
    let m1, _ = resume(c1d, 0);
    let m2, _ = resume(c1d, 2);
    let _, mok = resume(c1d, 0);
    print("1d:", m1, m2, mok, result(c1d));

    var cm = match_expr_yield { n: 8 };
    let me1, _ = resume(cm, 0);
    let me2, _ = resume(cm, 1);
    let _, _ = resume(cm, 0);
    print("me:", me1, me2, result(cm));
}
""")
        code, out, err = run_tool("expand", "--kind", "coro", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        exp_src = (
            "import std;\n\n"
            + "\n\n".join(it["code"] for it in items)
            + """

fn main() {
    var c1a = cond_if_frame { n: 5, coro_state: default<cond_if_state>() };
    let v1a, ok1a = cond_if_resume(c1a, false);
    let _, ok1a2 = cond_if_resume(c1a, true);
    print("1a:", v1a, ok1a, ok1a2, cond_if_result(c1a));

    var c1af = cond_if_frame { n: 6, coro_state: default<cond_if_state>() };
    let v1af, _ = cond_if_resume(c1af, false);
    let _, _ = cond_if_resume(c1af, false);
    print("1af:", v1af, cond_if_result(c1af));

    var c1b = cond_if_cmp_frame { n: 3, coro_state: default<cond_if_cmp_state>() };
    let v1b1, _ = cond_if_cmp_resume(c1b, 0);
    let v1b2, _ = cond_if_cmp_resume(c1b, 5);
    let _, ok1b3 = cond_if_cmp_resume(c1b, 0);
    print("1b:", v1b1, v1b2, ok1b3, cond_if_cmp_result(c1b));

    for a in [1, 0] {
        for r in [true, false] {
            var ce = else_if_yield_frame { a: a, coro_state: default<else_if_yield_state>() };
            loop {
                let v, ok = else_if_yield_resume(ce, r);
                if !ok { break; }
                print("ei:", a, r, v);
            }
            print("eir:", a, r, else_if_yield_result(ce));
        }
    }

    var c1c = cond_while_frame { n: 1, coro_state: default<cond_while_state>() };
    let w1, _ = cond_while_resume(c1c, false);
    let w2, _ = cond_while_resume(c1c, true);
    let w3, _ = cond_while_resume(c1c, false);
    let w4, _ = cond_while_resume(c1c, true);
    let w5, _ = cond_while_resume(c1c, false);
    let _, wok = cond_while_resume(c1c, false);
    print("1c:", w1, w2, w3, w4, w5, wok, cond_while_result(c1c));

    var cw = while_cmp_yield_frame { n: 1, coro_state: default<while_cmp_yield_state>() };
    let a1, _ = while_cmp_yield_resume(cw, 0);
    let a2, _ = while_cmp_yield_resume(cw, 5);
    let a3, _ = while_cmp_yield_resume(cw, 0);
    let _, aok = while_cmp_yield_resume(cw, -1);
    print("wc:", a1, a2, a3, aok, while_cmp_yield_result(cw));

    var c1d = cond_match_frame { n: 4, coro_state: default<cond_match_state>() };
    let m1, _ = cond_match_resume(c1d, 0);
    let m2, _ = cond_match_resume(c1d, 2);
    let _, mok = cond_match_resume(c1d, 0);
    print("1d:", m1, m2, mok, cond_match_result(c1d));

    var cm = match_expr_yield_frame { n: 8, coro_state: default<match_expr_yield_state>() };
    let me1, _ = match_expr_yield_resume(cm, 0);
    let me2, _ = match_expr_yield_resume(cm, 1);
    let _, _ = match_expr_yield_resume(cm, 0);
    print("me:", me1, me2, match_expr_yield_result(cm));
}
"""
        )
        exp_file = self.root / "expanded_conds.goose"
        exp_file.write_text(exp_src, encoding="utf-8")
        orig_run = run_goosew("--run", str(entry), cwd=self.root)
        exp_run = run_goosew("--run", str(exp_file), cwd=self.root)
        self.assertEqual((orig_run.returncode, orig_run.stderr), (0, ""))
        self.assertEqual((exp_run.returncode, exp_run.stderr), (0, ""))
        self.assertEqual(exp_run.stdout, orig_run.stdout)

    def test_coro_scope_multi_bind_shadowing_helpers_breakable_block_and_linear_match(self):
        entry = self.write("""
import std;

enum Op {
    Add { delta: i64 },
    Mul { factor: i64 },
}

fn pair() -> i64, i64 {
    return 30, 40;
}

coro fn guard_scope(n: i64) -> i64 yield i64 {
    let flag = n > 0;
    if flag {
        yield 1;
    }
    if flag {
        return 10;
    }
    return 20;
}

coro fn multi_bind(n: i64) -> i64 yield i64 {
    let x, y = n + 10, n + 20;
    if n > 0 {
        yield x;
    }
    let a, b = pair();
    if n > 1 {
        yield a;
    }
    return x + y + a + b;
}

coro fn shadow_resumed(n: i64) -> i64 yield i64 resume i64 {
    if n > 0 {
        let n = yield n;
        return n + 1;
    }
    return 0;
}

coro fn shadow_seq(n: i64) -> i64 yield i64 {
    let x = n;
    yield x;
    var x = n + 1;
    yield x;
    let x = n + 2;
    yield x;
    return x;
}

coro fn helper_arm_local(n: i64) -> i64 yield i64 {
    let a = n + 4;
    fn add(x: i64) -> i64 {
        return a + x;
    }
    yield add(1);
    return 0;
}

coro fn helper_slot_both(n: i64) -> i64 yield i64 {
    let a = n + 4;
    fn add(x: i64) -> i64 {
        return a + x;
    }
    yield add(1);
    return add(2) + a;
}

coro fn break_blk(n: i64) yield i64 {
    block {
        if n > 0 {
            break;
        }
        yield 10;
    }
    yield 20;
}

coro fn deep_match(a: i64, b: i64, c: i64, d: i64, op: Op) -> i64 yield i64 {
    var total = 0;
    match a {
        0 => {
            match b {
                0 => {
                    match c {
                        0 => {
                            match d {
                                0 => {
                                    yield 1000;
                                    total += 1;
                                },
                                _ => {
                                    yield 1001;
                                    total += 2;
                                },
                            }
                        },
                        _ => {
                            yield 2000;
                            total += 3;
                        },
                    }
                },
                _ => {
                    yield 3000;
                    total += 4;
                },
            }
        },
        _ => {
            yield 4000;
            total += 5;
        },
    }
    match op {
        Add item => {
            yield item.delta;
            total += item.delta;
        },
        Mul item => {
            yield item.factor;
            total *= item.factor;
        },
    }
    return total;
}

fn main() {
    for n in [0, 1] {
        var cg = guard_scope { n: n };
        loop {
            let v, ok = resume(cg);
            if !ok { break; }
            print("2:", n, v);
        }
        print("2r:", n, result(cg));
    }

    var c8 = multi_bind { n: 2 };
    loop {
        let v, ok = resume(c8);
        if !ok { break; }
        print("8:", v);
    }
    print("8r:", result(c8));

    for n in [0, 3] {
        var c9 = shadow_resumed { n: n };
        let v, ok = resume(c9, 0);
        if ok {
            let _, _ = resume(c9, 50);
            print("9:", n, v, result(c9));
        } else {
            print("9:", n, "done", result(c9));
        }
    }

    var c10 = shadow_seq { n: 7 };
    loop {
        let v, ok = resume(c10);
        if !ok { break; }
        print("10:", v);
    }
    print("10r:", result(c10));

    var c11a = helper_arm_local { n: 3 };
    loop {
        let v, ok = resume(c11a);
        if !ok { break; }
        print("11a:", v);
    }
    print("11ar:", result(c11a));

    var c11b = helper_slot_both { n: 3 };
    loop {
        let v, ok = resume(c11b);
        if !ok { break; }
        print("11b:", v);
    }
    print("11br:", result(c11b));

    for n in [0, 1] {
        var c12 = break_blk { n: n };
        loop {
            let v, ok = resume(c12);
            if !ok { break; }
            print("12:", n, v);
        }
    }

    var c13 = deep_match { a: 0, b: 0, c: 0, d: 1, op: Op.Add { delta: 7 } };
    loop {
        let v, ok = resume(c13);
        if !ok { break; }
        print("13:", v);
    }
    print("13r:", result(c13));
}
""")
        code, out, err = run_tool("expand", "--kind", "coro", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        items = json.loads(out)
        by_name = {it["name"]: it["code"] for it in items}

        # #9: Hoisted resumed binding must not shadow outer parameter `n`.
        self.assertIn("var __local_n_1: i64 = default<i64>();", by_name["shadow_resumed"])
        # #10: Sequential shadowed slot declarations use disambiguated names matching saves.
        self.assertIn("var x_2 = n + 1;", by_name["shadow_seq"])
        self.assertIn("frame.coro_state.x_2 = x_2;", by_name["shadow_seq"])
        self.assertIn("let x_3 = n + 2;", by_name["shadow_seq"])
        self.assertIn("frame.coro_state.x_3 = x_3;", by_name["shadow_seq"])
        # #11: Arm-local helper stays in arm 0 (not hoisted above match); slot helper hoists after `var a`.
        self.assertGreater(
            by_name["helper_arm_local"].index("fn add("),
            by_name["helper_arm_local"].index("match frame.coro_state.tag"),
        )
        self.assertLess(
            by_name["helper_slot_both"].index("var a: i64"),
            by_name["helper_slot_both"].index("fn add("),
        )
        # #12: Breakable block preserves `block {`.
        self.assertIn("block {", by_name["break_blk"])
        # #13: 4-deep nested match is emitted linearly (each leaf arm body appears exactly once).
        self.assertEqual(by_name["deep_match"].count("total += 1;"), 1)
        self.assertEqual(by_name["deep_match"].count("total += 2;"), 1)
        self.assertEqual(by_name["deep_match"].count("total += 3;"), 1)
        self.assertEqual(by_name["deep_match"].count("total += 4;"), 1)

        exp_src = (
            """
import std;

enum Op {
    Add { delta: i64 },
    Mul { factor: i64 },
}

fn pair() -> i64, i64 {
    return 30, 40;
}

"""
            + "\n\n".join(it["code"] for it in items)
            + """

fn main() {
    for n in [0, 1] {
        var cg = guard_scope_frame { n: n, coro_state: default<guard_scope_state>() };
        loop {
            let v, ok = guard_scope_resume(cg);
            if !ok { break; }
            print("2:", n, v);
        }
        print("2r:", n, guard_scope_result(cg));
    }

    var c8 = multi_bind_frame { n: 2, coro_state: default<multi_bind_state>() };
    loop {
        let v, ok = multi_bind_resume(c8);
        if !ok { break; }
        print("8:", v);
    }
    print("8r:", multi_bind_result(c8));

    for n in [0, 3] {
        var c9 = shadow_resumed_frame { n: n, coro_state: default<shadow_resumed_state>() };
        let v, ok = shadow_resumed_resume(c9, 0);
        if ok {
            let _, _ = shadow_resumed_resume(c9, 50);
            print("9:", n, v, shadow_resumed_result(c9));
        } else {
            print("9:", n, "done", shadow_resumed_result(c9));
        }
    }

    var c10 = shadow_seq_frame { n: 7, coro_state: default<shadow_seq_state>() };
    loop {
        let v, ok = shadow_seq_resume(c10);
        if !ok { break; }
        print("10:", v);
    }
    print("10r:", shadow_seq_result(c10));

    var c11a = helper_arm_local_frame { n: 3, coro_state: default<helper_arm_local_state>() };
    loop {
        let v, ok = helper_arm_local_resume(c11a);
        if !ok { break; }
        print("11a:", v);
    }
    print("11ar:", helper_arm_local_result(c11a));

    var c11b = helper_slot_both_frame { n: 3, coro_state: default<helper_slot_both_state>() };
    loop {
        let v, ok = helper_slot_both_resume(c11b);
        if !ok { break; }
        print("11b:", v);
    }
    print("11br:", helper_slot_both_result(c11b));

    for n in [0, 1] {
        var c12 = break_blk_frame { n: n, coro_state: default<break_blk_state>() };
        loop {
            let v, ok = break_blk_resume(c12);
            if !ok { break; }
            print("12:", n, v);
        }
    }

    var c13 = deep_match_frame { a: 0, b: 0, c: 0, d: 1, op: Op.Add { delta: 7 }, coro_state: default<deep_match_state>() };
    loop {
        let v, ok = deep_match_resume(c13);
        if !ok { break; }
        print("13:", v);
    }
    print("13r:", deep_match_result(c13));
}
"""
        )
        exp_file = self.root / "expanded_misc_coros.goose"
        exp_file.write_text(exp_src, encoding="utf-8")
        orig_run = run_goosew("--run", str(entry), cwd=self.root)
        exp_run = run_goosew("--run", str(exp_file), cwd=self.root)
        self.assertEqual((orig_run.returncode, orig_run.stderr), (0, ""))
        self.assertEqual((exp_run.returncode, exp_run.stderr), (0, ""))
        self.assertEqual(exp_run.stdout, orig_run.stdout)
        self.assertFalse((Path(ROOT) / "out.wasm").exists())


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

    def test_thread_multi_initializer_globals_and_queues(self):
        entry = self.write("""
import std;

struct Msg {
    v: i64,
}

var g: i64 = 1;

thread_fn worker() {
    let a, b = 1, g;
    let c, d = 2, qget<Msg>();
    print(a, b, c, d.v);
}

fn main() {
    let h = thread_spawn(worker);
    qput(Msg { v: 7 });
    thread_wait(h);
}
""")
        code, out, err = run_tool("audit", "--fail-on", "thread-global", "--json", entry)
        self.assertEqual((code, err), (1, ""), out)
        rep = json.loads(out)
        self.assertEqual(rep["failedGates"], ["thread-global"])
        self.assertEqual(len(rep["threads"]), 1)
        th = rep["threads"][0]
        self.assertEqual(
            [(g["name"], g["type"], g["mutable"]) for g in th["globals"]],
            [("g", "i64", True)],
        )
        self.assertEqual(
            [(q["type"], q["ops"]) for q in th["queues"]],
            [("Msg", ["qget"])],
        )

    def test_uninstantiated_generic_embed_calls_trigger_gate(self):
        (self.root / "asset.txt").write_text("hello asset", encoding="utf-8")
        (self.root / "s2.frag").write_text("void main() {}\n", encoding="utf-8")
        entry = self.write("""
import std;

const SP: const u8[:] = "s2.frag";

fn unused<T>(x: T) {
    let a = embed_file("asset.txt");
    let b = embed_shader(SP);
    print(a.len + b.len, x);
}

fn main() {}
""")
        code, out, err = run_tool("audit", "--fail-on", "embed", "--json", entry)
        self.assertEqual((code, err), (1, ""), out)
        rep = json.loads(out)
        self.assertEqual(rep["failedGates"], ["embed"])
        by_kind = {e["kind"]: e for e in rep["embeds"]}
        self.assertEqual(set(by_kind.keys()), {"embed_file", "embed_shader"})
        self.assertEqual(by_kind["embed_file"]["asset"], str(self.root / "asset.txt"))
        self.assertEqual(by_kind["embed_file"]["bytes"], 11)
        self.assertEqual(by_kind["embed_shader"]["asset"], str(self.root / "s2.frag"))
        self.assertEqual(by_kind["embed_shader"]["stage"], "frag")

    def test_unknown_stdlib_extern_classified_as_ffi(self):
        stdlib_dir = make_custom_stdlib(self.root)
        (stdlib_dir / "customlib.goose").write_text(
            """
extern fn custom_call() -> i64 = "my_api";

fn call_custom() -> i64 {
    return custom_call();
}
""",
            encoding="utf-8",
        )
        entry = self.write("""
import std;
import customlib;

fn main() {
    print(call_custom());
}
""")
        code, out, err = run_tool("audit", "--stdlib", stdlib_dir, "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        rep = json.loads(out)
        self.assertFalse(rep["capabilities"]["pure"])
        self.assertEqual(rep["capabilities"]["required"], ["ffi"])
        self.assertEqual(rep["capabilities"]["reasons"][0]["symbols"], ["my_api"])

        # Known pure math intrinsics remain capability-free.
        pure_entry = self.write("""
import std;
import math;

fn main() {
    print(sqrt(9.0));
}
""")
        pc, pout, perr = run_tool("audit", "--json", pure_entry)
        self.assertEqual((pc, perr), (0, ""), pout)
        self.assertTrue(json.loads(pout)["capabilities"]["pure"])

    def test_unspawned_thread_fn_does_not_grant_capabilities(self):
        idle_entry = self.write("""
import std;
import os;

thread_fn idle_worker() {
    var buf: u8[>..] = [];
    let _ = read_file("secret.txt", buf);
}

fn main() {
    print(1);
}
""")
        code, out, err = run_tool("audit", "--json", idle_entry)
        self.assertEqual((code, err), (0, ""), out)
        rep = json.loads(out)
        self.assertEqual([t["name"] for t in rep["threads"]], ["idle_worker"])
        self.assertTrue(rep["capabilities"]["pure"])
        self.assertEqual(rep["capabilities"]["wtimeFlags"], [])

        spawned_entry = self.write("""
import std;
import os;

thread_fn active_worker() {
    var buf: u8[>..] = [];
    let _ = read_file("secret.txt", buf);
}

fn main() {
    let h = thread_spawn(active_worker);
    thread_wait(h);
}
""")
        sc, sout, serr = run_tool("audit", "--json", spawned_entry)
        self.assertEqual((sc, serr), (0, ""), sout)
        srep = json.loads(sout)
        self.assertFalse(srep["capabilities"]["pure"])
        self.assertEqual(srep["capabilities"]["wtimeFlags"], ["--allow-files"])

    def test_passing_callback_without_invoking_keeps_pure(self):
        skip_entry = self.write("""
import std;
import os;

fn probe_file() -> bool {
    return file_exists("nope.txt");
}

fn pure_cb() -> bool {
    return true;
}

fn skip(f: fn() -> bool) {}
fn skip_blk<F>() {}
fn run_cb(f: fn() -> bool) -> bool {
    return f();
}

fn main() {
    skip(probe_file);
    skip_blk() { file_exists("nope2.txt") };
    print(run_cb(pure_cb));
}
""")
        code, out, err = run_tool("audit", "--json", skip_entry)
        self.assertEqual((code, err), (0, ""), out)
        self.assertTrue(json.loads(out)["capabilities"]["pure"])

        call_entry = self.write("""
import std;
import os;

fn call_blk<F>() -> bool {
    return F();
}

fn main() {
    print(call_blk() { file_exists("yes.txt") });
}
""")
        cc, cout, cerr = run_tool("audit", "--json", call_entry)
        self.assertEqual((cc, cerr), (0, ""), cout)
        crep = json.loads(cout)
        self.assertFalse(crep["capabilities"]["pure"])
        self.assertEqual(crep["capabilities"]["wtimeFlags"], ["--allow-files"])

    def test_unsafe_cast_reachability_uses_program_call_graph(self):
        entry = self.write("""
import std;

fn dead_cast(x: i64) -> u8 {
    return x as! u8;
}

fn live_cast(x: i64) -> u8 {
    return x as! u8;
}

fn main() {
    print(live_cast(7));
}
""")
        code, out, err = run_tool("audit", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        casts = json.loads(out)["unsafeCasts"]
        self.assertEqual(len(casts), 2)
        self.assertEqual([(c["range"]["start"]["line"], c["reachable"]) for c in casts], [(4, False), (8, True)])

    def test_embed_shader_const_path_expressions(self):
        (self.root / "a.frag").write_text("void main() {}\n", encoding="utf-8")
        (self.root / "b.vert").write_text("void main() {}\n", encoding="utf-8")
        (self.root / "paths_mod.goose").write_text(
            'const MOD_SHADER: const u8[:] = "b.vert";\n', encoding="utf-8"
        )
        entry = self.write("""
import std;
import paths_mod;

const A: const u8[:] = "a.frag";
const B: const u8[:] = A;
const ST: const u8[:] = "comp";
const S1 = embed_shader(B);
const S2 = embed_shader(MOD_SHADER);
const S3 = embed_shader(ST, "void main() {}");

fn main() {
    print(S1.len, S2.len, S3.len);
}
""")
        code, out, err = run_tool("audit", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        embeds = json.loads(out)["embeds"]
        self.assertEqual(
            [(e["asset"], e["stage"]) for e in embeds],
            [
                (str(self.root / "a.frag"), "frag"),
                (str(self.root / "b.vert"), "vert"),
                ("<inline:comp>", "comp"),
            ],
        )

    def test_unchecked_embed_distinguishes_qualified_and_shadowed_user_fns(self):
        (self.root / "mylib.goose").write_text(
            """
namespace mylib;

fn embed_file(p: const u8[:]) -> const u8[:] {
    return p;
}

fn embed_shader(p: const u8[:]) -> const u8[:] {
    return p;
}

fn inside_ns<T>(x: T) {
    let a = embed_file("ns_shadowed.txt");
    print(a, x);
}
""",
            encoding="utf-8",
        )
        entry = self.write("""
import std;
import mylib;

fn unused_qualified<T>(x: T) {
    let a = mylib::embed_file("fake1.txt");
    let b = mylib::embed_shader("fake2.frag");
    print(a, b, x);
}

fn unused_local_shadow<T>(x: T) {
    fn embed_file(p: const u8[:]) -> const u8[:] {
        return p;
    }
    let a = embed_file("local_shadow.txt");
    print(a, x);
}

fn main() {}
""")
        code, out, err = run_tool("audit", "--fail-on", "embed", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        self.assertEqual(json.loads(out)["embeds"], [])

        # Top-level user fn shadowing embed_file must also be ignored.
        top_shadow = self.write("""
import std;

fn embed_file(p: const u8[:]) -> const u8[:] {
    return p;
}

fn unused<T>(x: T) {
    let a = embed_file("top_shadow.txt");
    print(a, x);
}

fn main() {}
""")
        sc, sout, serr = run_tool("audit", "--fail-on", "embed", "--json", top_shadow)
        self.assertEqual((sc, serr), (0, ""), sout)
        self.assertEqual(json.loads(sout)["embeds"], [])

        # Namespaced `mylib::embed_file` must NOT hide real bare `embed_file` in another file.
        (self.root / "real.txt").write_text("real", encoding="utf-8")
        bare_real = self.write("""
import std;
import mylib;

fn unused_real<T>(x: T) {
    let a = embed_file("real.txt");
    print(a.len, x);
}

fn main() {}
""")
        rc, rout, rerr = run_tool("audit", "--fail-on", "embed", "--json", bare_real)
        self.assertEqual((rc, rerr), (1, ""), rout)
        embeds = json.loads(rout)["embeds"]
        self.assertEqual(len(embeds), 1)
        self.assertEqual(embeds[0]["asset"], str(self.root / "real.txt"))
        self.assertEqual(embeds[0]["bytes"], 4)

    def test_embed_shader_const_resolution_respects_lexical_scope(self):
        (self.root / "wrong.frag").write_text("wrong\n", encoding="utf-8")
        (self.root / "real.frag").write_text("void main() {}\n", encoding="utf-8")
        entry = self.write("""
import std;

fn earlier_unrelated() {
    let PATH: const u8[:] = "wrong.frag";
    print(PATH);
}

const PATH: const u8[:] = "real.frag";

fn main() {
    {
        let PATH: const u8[:] = "wrong.frag";
        print(PATH);
    }
    let s = embed_shader(PATH);
    print(s.len);
}
""")
        code, out, err = run_tool("audit", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        embeds = json.loads(out)["embeds"]
        self.assertEqual(len(embeds), 1)
        self.assertEqual(embeds[0]["asset"], str(self.root / "real.frag"))
        self.assertEqual(embeds[0]["bytes"], 25)

    def test_uninstantiated_shader_byte_counts_and_backslash_normalization(self):
        sub = self.root / "sub"
        sub.mkdir()
        (sub / "a.txt").write_text("winpath", encoding="utf-8")
        (sub / "u.frag").write_text("void main() {}\n", encoding="utf-8")
        entry = self.write(r"""
import std;

const UPATH: const u8[:] = "sub\\u.frag";

fn unused<T>(x: T) {
    let f = embed_file("sub\\a.txt");
    let s1 = embed_shader(UPATH);
    let s2 = embed_shader("vert", "line1", "line22");
    print(f.len + s1.len + s2.len, x);
}

fn main() {}
""")
        code, out, err = run_tool("audit", "--json", entry)
        self.assertEqual((code, err), (0, ""), out)
        embeds = json.loads(out)["embeds"]
        self.assertEqual(
            [(e["kind"], e["asset"], e.get("stage", ""), e["bytes"]) for e in embeds],
            [
                ("embed_file", str(sub / "a.txt"), "", 7),
                ("embed_shader", str(sub / "u.frag"), "frag", 25),
                ("embed_shader", "<inline:vert>", "vert", 22),
            ],
        )

    def test_embed_overload_applicability_and_self_initializer(self):
        (self.root / "real.txt").write_text("hello world\n", encoding="utf-8")

        # Non-callable global, incompatible param type, incompatible arity, and
        # mutable `u8[:]` overloads must NOT suppress builtin `embed_file("real.txt")`.
        cases = [
            (
                "non_callable_const",
                """
import std;
const embed_file: i64 = 1;
fn unused<T>(x: T) {
    let b = embed_file("real.txt");
    print(b.len, x);
}
fn main() { print(embed_file); }
""",
            ),
            (
                "wrong_param_type",
                """
import std;
fn embed_file(x: i64) -> i64 { return x; }
fn unused<T>(x: T) {
    let b = embed_file("real.txt");
    print(b.len, x);
}
fn main() { print(embed_file(1)); }
""",
            ),
            (
                "wrong_arity",
                """
import std;
fn embed_file(a: const u8[:], b: const u8[:]) -> const u8[:] { return a; }
fn unused<T>(x: T) {
    let b = embed_file("real.txt");
    print(b.len, x);
}
fn main() { print(embed_file("a", "b").len); }
""",
            ),
            (
                "mutable_u8_slice",
                """
import std;
fn embed_file(p: u8[:]) -> u8[:] { return p; }
fn unused<T>(x: T) {
    let b = embed_file("real.txt");
    print(b.len, x);
}
fn main() {}
""",
            ),
            (
                "self_initializer",
                """
import std;
fn unused<T>(x: T) {
    let embed_file = embed_file("real.txt");
    print(embed_file.len, x);
}
fn main() {}
""",
            ),
        ]
        for label, src in cases:
            with self.subTest(case=label):
                entry = self.write(src)
                code, out, err = run_tool("audit", "--fail-on", "embed", "--json", entry)
                self.assertEqual((code, err), (1, ""), out)
                embeds = json.loads(out)["embeds"]
                self.assertEqual(len(embeds), 1, embeds)
                self.assertEqual(embeds[0]["asset"], str(self.root / "real.txt"))
                self.assertEqual(embeds[0]["bytes"], 12)

        # An applicable `const u8[:]` overload DOES shadow builtin `embed_file`.
        shadow = self.write("""
import std;
fn embed_file(p: const u8[:]) -> const u8[:] { return p; }
fn unused<T>(x: T) {
    let b = embed_file("real.txt");
    print(b.len, x);
}
fn main() { print(embed_file("a").len); }
""")
        sc, sout, serr = run_tool("audit", "--fail-on", "embed", "--json", shadow)
        self.assertEqual((sc, serr), (0, ""), sout)
        self.assertEqual(json.loads(sout)["embeds"], [])

    def test_embed_ufcs_member_syntax(self):
        (self.root / "real.txt").write_text("hello world\n", encoding="utf-8")
        (self.root / "real.frag").write_text("void main() {}\n", encoding="utf-8")
        entry = self.write("""
import std;

const PATH: const u8[:] = "real.frag";

fn unused<T>(x: T) {
    let a = "real.txt".embed_file();
    let b = PATH.embed_shader();
    let c = "vert".embed_shader("void main() {}");
    print(a.len, b.len, c.len, x);
}

fn main() {
    let a = "real.txt".embed_file();
    let b = PATH.embed_shader();
    let c = "vert".embed_shader("void main() {}");
    print(a.len, b.len, c.len);
}
""")
        code, out, err = run_tool("audit", "--fail-on", "embed", "--json", entry)
        self.assertEqual((code, err), (1, ""), out)
        embeds = json.loads(out)["embeds"]
        expected = [
            ("embed_file", "", str(self.root / "real.txt"), 12),
            ("embed_shader", "frag", str(self.root / "real.frag"), 25),
            ("embed_shader", "vert", "<inline:vert>", 24),
        ]
        self.assertEqual(
            [(e["kind"], e.get("stage", ""), e["asset"], e["bytes"]) for e in embeds],
            expected + expected,
        )

        # Matching user function still suppresses UFCS embed_file.
        shadow = self.write("""
import std;
fn embed_file(p: const u8[:]) -> const u8[:] { return p; }
fn unused<T>(x: T) {
    let a = "real.txt".embed_file();
    print(a.len, x);
}
fn main() {
    print("real.txt".embed_file().len);
}
""")
        sc, sout, serr = run_tool("audit", "--fail-on", "embed", "--json", shadow)
        self.assertEqual((sc, serr), (0, ""), sout)
        self.assertEqual(json.loads(sout)["embeds"], [])

    def test_explicit_declaration_namespace_qualifiers(self):
        (self.root / "real.txt").write_text("hello world\n", encoding="utf-8")
        (self.root / "real.frag").write_text("void main() {}\n", encoding="utf-8")
        (self.root / "wrong.frag").write_text("WRONG\n", encoding="utf-8")
        entry = self.write("""
import std;

fn lib::embed_file(p: const u8[:]) -> const u8[:] {
    return p;
}

const lib::PATH: const u8[:] = "wrong.frag";
const PATH: const u8[:] = "real.frag";

fn unused<T>(x: T) {
    let a = embed_file("real.txt");
    let b = embed_shader(PATH);
    print(a.len, b.len, x);
}

fn main() {
    let c = embed_shader(PATH);
    print(lib::embed_file("x").len, lib::PATH.len, c.len);
}
""")
        code, out, err = run_tool("audit", "--fail-on", "embed", "--json", entry)
        self.assertEqual((code, err), (1, ""), out)
        embeds = json.loads(out)["embeds"]
        self.assertEqual(
            [(e["kind"], e.get("stage", ""), e["asset"], e["bytes"]) for e in embeds],
            [
                ("embed_file", "", str(self.root / "real.txt"), 12),
                ("embed_shader", "frag", str(self.root / "real.frag"), 25),
                ("embed_shader", "frag", str(self.root / "real.frag"), 25),
            ],
        )


if __name__ == "__main__":
    unittest.main()
