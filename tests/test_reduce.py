"""Tests for `goose-tools syntax-spans` and `goose-tools reduce`."""

import hashlib
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "bin/goose-tools"


def run_tool(*args, stdin=None, cwd=None, env=None, timeout=60):
    data = None
    if stdin is not None:
        data = stdin if isinstance(stdin, bytes) else stdin.encode("utf-8")
    proc = subprocess.run(
        [str(TOOL), *map(str, args)],
        input=data,
        capture_output=True,
        cwd=cwd,
        env=env,
        timeout=timeout,
    )
    return (
        proc.returncode,
        proc.stdout.decode("utf-8", "replace"),
        proc.stderr.decode("utf-8", "replace"),
    )


def slice_span(raw: bytes, span) -> str:
    if isinstance(span, dict):
        return raw[span["start"]:span["end"]].decode("utf-8")
    return raw[span[0]:span[1]].decode("utf-8")


class SyntaxSpans(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.addCleanup(self.tmp.cleanup)

    def test_complex_goose_syntax(self):
        src = (
            'import std;\n'
            'import syntax.tokens;\n'
            'namespace demo;\n'
            'type Num = i64;\n'
            'const LIMIT: i64 = 10;\n'
            'var counter: i64 = 0;\n'
            'extern fn host_ping(x: i64) -> i64 = "ping";\n'
            'extern "env" {\n'
            '    fn ext_a(a: i64);\n'
            '    fn ext_b(b: u8, c: i64);\n'
            '}\n'
            'root struct Box<T> {\n'
            '    // nested /* comment /* inner */ */\n'
            '    first: i64 = 1,\n'
            '    pad 4,\n'
            '    val: T,\n'
            '}\n'
            'enum Msg<T> {\n'
            '    Empty,\n'
            '    Data { id: i64, payload: T },\n'
            '}\n'
            'coro fn stepper(n: i64) -> i64 yield i64 resume bool {\n'
            '    let r = yield n;\n'
            '    if r { return n + 1; }\n'
            '    return 0;\n'
            '}\n'
            'fn work(a: Box<i64>, b: i64) -> i64 {\n'
            '    let raw = """\n'
            '        if fake { while fake { match fake { 1 => 2 } } }\n'
            '        /* not a comment */\n'
            '        """;\n'
            '    let xs = [1, 2, 3];\n'
            '    let item = Box<i64> { first: 1, val: b };\n'
            '    {\n'
            '        counter += 1;\n'
            '    }\n'
            '    if a.first > 0 {\n'
            '        return b;\n'
            '    } else if a.first < 0 {\n'
            '        return -b;\n'
            '    } else {\n'
            '        while b > 0 {\n'
            '            b--;\n'
            '        }\n'
            '    }\n'
            '    for i in 0..3 {\n'
            '        let m = match i {\n'
            '            0, 1 => {\n'
            '                helper(i, b);\n'
            '                10\n'
            '            },\n'
            '            _ => 20,\n'
            '        };\n'
            '    }\n'
            '    loop {\n'
            '        break;\n'
            '    }\n'
            '    const for <f> in fields<Box<i64>> {\n'
            '        counter += 0;\n'
            '    }\n'
            '    return raw.len + xs.len + item.val;\n'
            '}\n'
        )
        raw = src.encode("utf-8")
        code, out, err = run_tool("syntax-spans", "-", stdin=raw)
        self.assertEqual((code, err), (0, ""))
        data = json.loads(out)
        self.assertTrue(data["ok"])
        self.assertEqual(data["errors"], 0)
        self.assertEqual(data["bytes"], len(raw))

        # Top-level declarations.
        decls = data["decls"]
        self.assertEqual(
            [(d["kind"], d["name"]) for d in decls],
            [
                ("import", "std"),
                ("import", "syntax.tokens"),
                ("namespace", "demo"),
                ("type", "Num"),
                ("const", "LIMIT"),
                ("var", "counter"),
                ("extern", "host_ping"),
                ("extern", ""),
                ("struct", "Box"),
                ("enum", "Msg"),
                ("fn", "stepper"),
                ("fn", "work"),
            ],
        )

        # Verify extern block members.
        ext_block = decls[7]
        self.assertEqual([m["name"] for m in ext_block["members"]], ["ext_a", "ext_b"])
        self.assertEqual(slice_span(raw, ext_block["members"][0]), "fn ext_a(a: i64);")

        # Verify struct fields (including pad).
        box_decl = decls[8]
        self.assertEqual([f["name"] for f in box_decl["fields"]], ["first", "", "val"])
        self.assertEqual(slice_span(raw, box_decl["fields"][1]), "pad 4")

        # Verify enum variants and variant fields.
        msg_decl = decls[9]
        self.assertEqual([v["name"] for v in msg_decl["variants"]], ["Empty", "Data"])
        data_var = msg_decl["variants"][1]
        self.assertEqual([f["name"] for f in data_var["fields"]], ["id", "payload"])

        # Verify coro fn return type stops before `yield`.
        stepper = decls[10]
        self.assertEqual(slice_span(raw, stepper["return_type"]), "i64")
        self.assertTrue(slice_span(raw, stepper["body"]).startswith("{"))

        # Verify work() params with generic type (comma inside Box<i64> not split).
        work = decls[11]
        self.assertEqual(
            [slice_span(raw, p) for p in work["params"]],
            ["a: Box<i64>", "b: i64"],
        )

        # Verify control-flow constructs (raw string fake keywords must NOT appear).
        cf_kinds = [c["kind"] for c in data["control_flow"]]
        self.assertEqual(
            cf_kinds,
            ["if", "if", "while", "for", "match", "loop", "const_for"],
        )
        work_if = data["control_flow"][1]
        self.assertEqual([b["kind"] for b in work_if["branches"]], ["if", "else_if", "else"])
        self.assertEqual(slice_span(raw, work_if["cond"]), "a.first > 0")

        match_cf = data["control_flow"][4]
        self.assertEqual(slice_span(raw, match_cf["scrutinee"]), "i")
        self.assertEqual(len(match_cf["arms"]), 2)
        self.assertIn("0, 1 =>", slice_span(raw, match_cf["arms"][0]))
        self.assertEqual(slice_span(raw, match_cf["arms"][1]["expr"]), "20")

        # Verify lists include arrays, init_list with type_name, call_args with callee, variants.
        lists_by_kind = {}
        for lst in data["lists"]:
            lists_by_kind.setdefault(lst["kind"], []).append(lst)
        self.assertIn("array", lists_by_kind)
        self.assertEqual(
            [slice_span(raw, it) for it in lists_by_kind["array"][0]["items"]],
            ["1", "2", "3"],
        )
        self.assertIn("init_list", lists_by_kind)
        self.assertEqual(lists_by_kind["init_list"][0].get("type_name"), "Box")
        self.assertIn("call_args", lists_by_kind)
        self.assertEqual(lists_by_kind["call_args"][0].get("callee"), "helper")
        self.assertEqual(
            [slice_span(raw, it) for it in lists_by_kind["call_args"][0]["items"]],
            ["i", "b"],
        )
        self.assertIn("variants", lists_by_kind)

        # Verify relative import, spaced import tokens, and sourced package import.
        rel_src = (
            b"import .helper;\n"
            b"import foo /* note */ . bar;\n"
            b'import pkg from "./vendor";\n'
            b"import std;\n"
            b"fn main() {}\n"
        )
        rcode, rout, rerr = run_tool("syntax-spans", "-", stdin=rel_src)
        self.assertEqual((rcode, rerr), (0, ""))
        rdata = json.loads(rout)
        self.assertTrue(rdata["ok"])
        self.assertTrue(rdata["decls"][0].get("relative"))
        self.assertEqual(rdata["decls"][0]["name"], "helper")
        self.assertEqual(rdata["decls"][1]["name"], "foo.bar")
        self.assertEqual(rdata["decls"][2]["name"], "pkg")
        self.assertEqual(rdata["decls"][2].get("source"), '"./vendor"')
        self.assertFalse(rdata["decls"][3].get("relative", False))

        # Verify standalone block was classified as `block`.
        block_kinds = [b["kind"] for b in data["blocks"]]
        self.assertIn("block", block_kinds)

    def test_bom_crlf_and_file_paths(self):
        src = b"\xef\xbb\xbffn main() {\r\n    let x = 1;\r\n}\r\n"
        sub = self.root / "a/b"
        sub.mkdir(parents=True)
        path = self.root / "a/test.goose"
        path.write_bytes(src)

        code, out, err = run_tool("syntax-spans", "../test.goose", cwd=sub)
        self.assertEqual((code, err), (0, ""))
        data = json.loads(out)
        self.assertTrue(data["ok"])
        self.assertEqual(slice_span(src, data["decls"][0]), "fn main() {\r\n    let x = 1;\r\n}")

    def test_syntax_error_reported_cleanly(self):
        bad = "fn broken(x: i64 { let y = ; }\nfn ok() { return; }\n"
        code, out, err = run_tool("syntax-spans", "-", stdin=bad)
        self.assertEqual((code, err), (0, ""))
        data = json.loads(out)
        self.assertFalse(data["ok"])
        self.assertGreater(data["errors"], 0)

    def test_cli_errors_and_unknown_pwd(self):
        code, _, err = run_tool("syntax-spans", self.root / "missing.goose")
        self.assertEqual(code, 2)
        self.assertIn("cannot read", err)

        elf = ROOT / "build/goose-tools.elf"
        r = subprocess.run(
            [str(elf), "--allow-files", "/", "--", "syntax-spans", "../x.goose"],
            cwd=self.root,
            capture_output=True,
            timeout=10,
        )
        self.assertEqual((r.returncode, r.stdout), (2, b""))
        self.assertIn(b"$PWD", r.stderr)

    def test_nested_control_expressions_in_conditions(self):
        src = (
            "fn main() {\n"
            "    let x = 1;\n"
            "    let flag = true;\n"
            "    let a = [1, 2];\n"
            "    let b = [3, 4];\n"
            "    if if true { true } else { false } {\n"
            "        print(2);\n"
            "    }\n"
            "    if match x { 1 => true, _ => false } {\n"
            "        print(3);\n"
            "    } else {\n"
            "        print(4);\n"
            "    }\n"
            "    let m = match match x { 1 => 2, _ => 3 } {\n"
            "        2 => 10,\n"
            "        _ => 20,\n"
            "    };\n"
            "    while if flag { true } else { false } {\n"
            "        break;\n"
            "    }\n"
            "    for v in if flag { a } else { b } {\n"
            "        print(v);\n"
            "    }\n"
            "}\n"
        )
        raw = src.encode("utf-8")
        code, out, err = run_tool("syntax-spans", "-", stdin=raw)
        self.assertEqual((code, err), (0, ""))
        data = json.loads(out)
        self.assertTrue(data["ok"])

        cfs = data["control_flow"]
        # Outer `if if true { true } else { false } { print(2); }`
        outer_if1 = cfs[0]
        self.assertEqual(outer_if1["kind"], "if")
        self.assertEqual(slice_span(raw, outer_if1["cond"]), "if true { true } else { false }")
        self.assertEqual(slice_span(raw, outer_if1["branches"][0]["inner"]).strip(), "print(2);")
        # Inner `if true { true } else { false }`
        inner_if1 = cfs[1]
        self.assertEqual(inner_if1["kind"], "if")
        self.assertEqual(slice_span(raw, inner_if1["cond"]), "true")
        self.assertEqual([b["kind"] for b in inner_if1["branches"]], ["if", "else"])

        # Outer `if match x { ... } { print(3); } else { print(4); }`
        outer_if2 = cfs[2]
        self.assertEqual(outer_if2["kind"], "if")
        self.assertEqual(slice_span(raw, outer_if2["cond"]), "match x { 1 => true, _ => false }")
        self.assertEqual(slice_span(raw, outer_if2["branches"][0]["inner"]).strip(), "print(3);")
        self.assertEqual(slice_span(raw, outer_if2["branches"][1]["inner"]).strip(), "print(4);")

        # Outer `match match x { 1 => 2, _ => 3 } { 2 => 10, _ => 20, }`
        outer_match = [c for c in cfs if c["kind"] == "match" and slice_span(raw, c["scrutinee"]).startswith("match")][0]
        self.assertEqual(slice_span(raw, outer_match["scrutinee"]), "match x { 1 => 2, _ => 3 }")
        self.assertEqual(len(outer_match["arms"]), 2)
        self.assertEqual(slice_span(raw, outer_match["arms"][0]["expr"]), "10")

        # Outer `while if flag { true } else { false } { break; }`
        outer_while = [c for c in cfs if c["kind"] == "while"][0]
        self.assertEqual(slice_span(raw, outer_while["cond"]), "if flag { true } else { false }")
        self.assertEqual(slice_span(raw, outer_while["inner"]).strip(), "break;")

        # Outer `for v in if flag { a } else { b } { print(v); }`
        outer_for = [c for c in cfs if c["kind"] == "for"][0]
        self.assertEqual(slice_span(raw, outer_for["inner"]).strip(), "print(v);")


class ReduceDriver(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.addCleanup(self.tmp.cleanup)

    def write(self, name: str, text: str, executable: bool = False) -> Path:
        p = self.root / name
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text, encoding="utf-8")
        if executable:
            p.chmod(p.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        return p

    def make_large_reproducer(self) -> str:
        """Build a 120+ line valid Goose file with dead decls, structs, enums,
        params, branches, loops, match arms, arrays, and a small target core."""
        parts = [
            "import std;",
            "// Dead header comment",
            "const UNUSED_CONST: i64 = 999;",
            "var unused_global: i64 = 123;",
        ]
        for i in range(12):
            parts.append(f"struct DeadStruct{i} {{ f1: i64, f2: u8, f3: bool }}")
            parts.append(
                f"fn dead_fn_{i}(a: i64, b: i64) -> i64 {{\n"
                f"    var total = a + b;\n"
                f"    for k in 0..4 {{\n"
                f"        total += k;\n"
                f"    }}\n"
                f"    return total;\n"
                f"}}"
            )
        parts.append(
            "enum Mode {\n"
            "    UnusedA,\n"
            "    Active,\n"
            "    UnusedB,\n"
            "}\n"
            "\n"
            "struct Config {\n"
            "    dead_a: i64,\n"
            "    magic: i64,\n"
            "    dead_b: bool,\n"
            "}\n"
            "\n"
            "fn compute(dead_p: i64, cfg: Config, dead_q: i64) -> i64 {\n"
            "    var noise = 1;\n"
            "    noise += dead_p;\n"
            "    noise += dead_q;\n"
            "    let arr = [10, 20, 30, 40];\n"
            "    if noise > 5000 {\n"
            "        return arr[0];\n"
            "    } else {\n"
            "        let target_val = cfg.magic * 7;\n"
            "        return target_val;\n"
            "    }\n"
            "}\n"
            "\n"
            "fn main() {\n"
            "    let c = Config { dead_a: 1, magic: 6, dead_b: false };\n"
            "    let unused_x = dead_fn_0(1, 2);\n"
            "    let unused_y = dead_fn_1(3, 4);\n"
            "    var picked = 0;\n"
            "    match 1 {\n"
            "        0 => { picked = 10; },\n"
            "        1 => { picked = compute(11, c, 22); },\n"
            "        _ => { picked = 99; },\n"
            "    }\n"
            "    print(picked + unused_x - unused_x + unused_y - unused_y);\n"
            "}\n"
        )
        return "\n".join(parts) + "\n"

    def test_cmd_reduces_large_file_to_minimal_fmt_clean_goose(self):
        src = self.make_large_reproducer()
        self.assertGreater(len(src.splitlines()), 110)
        entry = self.write("big.goose", src)
        out_file = self.root / "reduced.goose"

        # Fast shell oracle: must parse cleanly (verified by `fmt -`) AND
        # preserve `struct Config`, `magic: i64`, `cfg: Config`, `cfg.magic * 7`,
        # and a call to `compute(` inside `fn main()`.
        oracle = self.write(
            "oracle.sh",
            f"""#!/bin/sh
f="$1"
grep -q "struct Config" "$f" || exit 1
grep -q "magic: i64" "$f" || exit 1
grep -q "cfg: Config" "$f" || exit 1
grep -q "cfg.magic \\* 7" "$f" || exit 1
grep -q "fn main()" "$f" || exit 1
grep -q "compute(" "$f" || exit 1
"{TOOL}" fmt - < "$f" >/dev/null 2>&1
""",
            executable=True,
        )

        code, out, err = run_tool(
            "reduce",
            "--cmd",
            f"{oracle} {{file}}",
            "--output",
            out_file,
            "--json",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        # Original file untouched.
        self.assertEqual(entry.read_text(encoding="utf-8"), src)

        report = json.loads(out)
        self.assertEqual(report["oracle"], "cmd")
        self.assertEqual(report["output"], str(out_file))
        self.assertTrue(report["formatted"])
        self.assertFalse(report["stopped_early"])
        self.assertLess(report["final_lines"], 15)
        self.assertLess(report["final_bytes"], report["initial_bytes"] // 5)
        self.assertGreater(report["accepted_reductions"], 0)
        # Accounting invariant: sum of per-pass bytes_removed == initial - final.
        self.assertEqual(
            sum(p["bytes_removed"] for p in report["passes"]),
            report["initial_bytes"] - report["final_bytes"],
        )

        reduced = out_file.read_text(encoding="utf-8")
        self.assertEqual(reduced, report["reduced_source"])
        # Dead items pruned cleanly.
        self.assertNotIn("DeadStruct", reduced)
        self.assertNotIn("dead_fn_", reduced)
        self.assertNotIn("dead_a", reduced)
        self.assertNotIn("dead_b", reduced)
        self.assertNotIn("dead_p", reduced)
        self.assertNotIn("dead_q", reduced)
        self.assertNotIn("UnusedA", reduced)
        # Must be fmt-clean!
        fmt_code, fmt_out, fmt_err = run_tool("fmt", "--check", out_file)
        self.assertEqual((fmt_code, fmt_out, fmt_err), (0, "", ""))

    def test_cmd_env_var_and_trailing_arg_modes_and_memoization(self):
        src = (
            "fn dead1() { print(1); }\n"
            "fn dead2() { print(2); }\n"
            "fn keep() {\n"
            "    let a = 1;\n"
            "    let b = 2;\n"
            "    if true { print(42); } else { print(99); }\n"
            "}\n"
        )
        entry = self.write("memo.goose", src)
        seen_log = self.root / "seen_hashes.txt"

        # Script that logs sha256 of EVERY candidate it is invoked on, using trailing arg.
        logger = self.write(
            "log_oracle.sh",
            f"""#!/bin/sh
f="$1"
[ "$GOOSE_REDUCE_FILE" = "$f" ] || exit 99
sha256sum "$f" | awk '{{print $1}}' >> "{seen_log}"
grep -q "print(42);" "$f" && grep -q "fn keep()" "$f"
""",
            executable=True,
        )

        code, out, err = run_tool(
            "reduce",
            "--cmd",
            str(logger),
            "--json",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        report = json.loads(out)
        hashes = seen_log.read_text(encoding="utf-8").splitlines()
        # No duplicate candidate was EVER passed to the oracle!
        self.assertEqual(len(hashes), len(set(hashes)))
        self.assertEqual(len(hashes), report["oracle_calls"])
        self.assertGreater(report["cache_hits"], 0)
        self.assertIn("print(42);", report["reduced_source"])
        self.assertNotIn("dead1", report["reduced_source"])
        self.assertNotIn("print(99);", report["reduced_source"])

        # Also verify explicit $GOOSE_REDUCE_FILE mode without {file}.
        code2, out2, err2 = run_tool(
            "reduce",
            "--cmd",
            'grep -q "print(42);" "$GOOSE_REDUCE_FILE"',
            entry,
        )
        self.assertEqual((code2, err2), (0, ""))
        self.assertIn("print(42);", out2)

    def test_crash_match_real_goosew_diagnostic(self):
        parts = ["import std;"]
        for i in range(6):
            parts.append(f"fn filler_{i}(n: i64) -> i64 {{ return n + {i}; }}")
        parts.append(
            "fn bad_ref() -> i64& {\n"
            "    var x = 1;\n"
            "    x += 2;\n"
            "    var local = 7;\n"
            "    return local;\n"
            "}\n"
            "fn main() {\n"
            "    let a = filler_0(1);\n"
            "    let r = bad_ref();\n"
            "    print(a, r);\n"
            "}\n"
        )
        entry = self.write("lifetime.goose", "\n".join(parts) + "\n")

        # Check-only mode with --match.
        code, out, err = run_tool(
            "reduce",
            "--crash",
            "--check-only",
            "--match",
            "returned reference",
            "--json",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        report = json.loads(out)
        self.assertEqual(report["oracle"], "crash")
        self.assertLessEqual(report["final_lines"], 6)
        self.assertIn("bad_ref", report["reduced_source"])
        self.assertNotIn("filler_", report["reduced_source"])
        self.assertTrue(report["formatted"])

        # Compile mode (without --check-only) on a type error.
        type_err = self.write(
            "type_err.goose",
            "fn dead() -> i64 { return 1; }\n"
            "fn main() {\n"
            "    let ok = 1;\n"
            "    print(no_such_ident);\n"
            "}\n",
        )
        code2, out2, err2 = run_tool(
            "reduce",
            "--crash",
            "--match",
            "unknown name",
            type_err,
        )
        self.assertEqual((code2, err2), (0, ""))
        self.assertIn("no_such_ident", out2)
        self.assertNotIn("dead", out2)

    def test_diff_opt_clean_program_fails_initial_check_and_mock_diff(self):
        clean = self.write("clean.goose", "fn main() {\n    print(123);\n}\n")
        code, out, err = run_tool("reduce", "--diff-opt", clean)
        self.assertEqual((code, out), (2, ""))
        self.assertIn("does not satisfy oracle", err)
        self.assertIn("identical output", err)

        # Test --diff-opt with tiny shell wrappers simulating a -O2 miscompile
        # whenever a file contains `trigger_opt_bug`.
        fake_goosew = self.write(
            "fake_goosew.sh",
            """#!/bin/sh
src=""
out=""
o2=0
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift; out="$1" ;;
        -O2) o2=1 ;;
        *.goose) src="$1" ;;
    esac
    shift
done
grep -q "fn main()" "$src" && grep -q "{" "$src" || { echo "compile error" >&2; exit 1; }
if [ "$o2" = 1 ] && grep -q "compile_only_bug" "$src"; then
    echo "o2 crash" >&2
    exit 1
fi
if [ "$o2" = 1 ] && grep -q "trigger_opt_bug" "$src"; then
    printf "BUG\\n" > "$out"
else
    printf "OK\\n" > "$out"
fi
""",
            executable=True,
        )
        fake_wtime = self.write(
            "fake_wtime.sh",
            """#!/bin/sh
wasm="$1"
out=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift; out="$1" ;;
    esac
    shift
done
payload=$(cat "$wasm")
printf '#!/bin/sh\\necho "%s"\\n' "$payload" > "$out"
chmod 755 "$out"
""",
            executable=True,
        )
        miscompile = self.write(
            "miscompile.goose",
            "fn dead_helper() -> i64 { return 99; }\n"
            "fn main() {\n"
            "    let a = 1;\n"
            "    let trigger_opt_bug = 2;\n"
            "    print(a + trigger_opt_bug);\n"
            "}\n",
        )
        env = dict(os.environ, GOOSEW=str(fake_goosew), WTIME_AOT=str(fake_wtime))
        code2, out2, err2 = run_tool("reduce", "--diff-opt", "--json", miscompile, env=env)
        self.assertEqual((code2, err2), (0, ""))
        rep = json.loads(out2)
        self.assertEqual(rep["oracle"], "diff-opt")
        self.assertIn("trigger_opt_bug", rep["reduced_source"])
        self.assertNotIn("dead_helper", rep["reduced_source"])
        self.assertLess(rep["final_bytes"], rep["initial_bytes"])

        # Compile diff is rejected by default, accepted with --include-compile-diff.
        comp_diff = self.write(
            "comp_diff.goose",
            "fn dead() {}\nfn main() { let compile_only_bug = 1; }\n",
        )
        code3, _, err3 = run_tool("reduce", "--diff-opt", comp_diff, env=env)
        self.assertEqual(code3, 2)
        self.assertIn("--include-compile-diff", err3)
        code4, out4, err4 = run_tool(
            "reduce", "--diff-opt", "--include-compile-diff", comp_diff, env=env
        )
        self.assertEqual((code4, err4), (0, ""))
        self.assertIn("compile_only_bug", out4)
        self.assertNotIn("dead", out4)

    def test_diff_compiler_with_mock_wrappers(self):
        # Compiler A accepts everything with `fn main()`; Compiler B fails when `bad_token` appears.
        comp_a = self.write(
            "comp_a.sh",
            """#!/bin/sh
src=""; out=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift; out="$1" ;;
        *.goose) src="$1" ;;
    esac
    shift
done
grep -q "fn main()" "$src" || { echo "missing main" >&2; exit 1; }
[ -n "$out" ] && printf "SAME\\n" > "$out"
exit 0
""",
            executable=True,
        )
        comp_b = self.write(
            "comp_b.sh",
            """#!/bin/sh
src=""; out=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift; out="$1" ;;
        *.goose) src="$1" ;;
    esac
    shift
done
grep -q "fn main()" "$src" || { echo "missing main" >&2; exit 1; }
if grep -q "bad_token" "$src"; then
    echo "compiler B ICE" >&2
    exit 1
fi
if [ -n "$out" ]; then
    if grep -q "runtime_diff_bug" "$src"; then
        printf "DIFF\\n" > "$out"
    else
        printf "SAME\\n" > "$out"
    fi
fi
exit 0
""",
            executable=True,
        )
        fake_wtime = self.write(
            "fake_wtime_dc.sh",
            """#!/bin/sh
wasm="$1"; out=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift; out="$1" ;;
    esac
    shift
done
payload=$(cat "$wasm")
printf '#!/bin/sh\\necho "%s"\\n' "$payload" > "$out"
chmod 755 "$out"
""",
            executable=True,
        )

        entry = self.write(
            "diff_comp.goose",
            "fn unused() -> i64 { return 5; }\n"
            "fn main() {\n"
            "    let a = 1;\n"
            "    let bad_token = 2;\n"
            "    let c = 3;\n"
            "    print(a, bad_token, c);\n"
            "}\n",
        )
        code, out, err = run_tool(
            "reduce",
            "--diff-compiler",
            comp_a,
            comp_b,
            "--json",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        rep = json.loads(out)
        self.assertEqual(rep["oracle"], "diff-compiler")
        self.assertIn("bad_token", rep["reduced_source"])
        self.assertNotIn("unused", rep["reduced_source"])
        self.assertNotIn("let c = 3;", rep["reduced_source"])

        # Same file without `bad_token` must fail initial check with exit 2.
        same = self.write("same.goose", "fn main() { print(1); }\n")
        code2, _, err2 = run_tool("reduce", "--diff-compiler", comp_a, comp_b, same)
        self.assertEqual(code2, 2)
        self.assertIn("identical results", err2)

        # --diff-compiler --run mode comparing runtime output via wtime-aot.
        run_entry = self.write(
            "diff_run.goose",
            "fn dead() -> i64 { return 1; }\n"
            "fn main() {\n"
            "    let x = 1;\n"
            "    let runtime_diff_bug = 2;\n"
            "    print(x, runtime_diff_bug);\n"
            "}\n",
        )
        env = dict(os.environ, WTIME_AOT=str(fake_wtime))
        code3, out3, err3 = run_tool(
            "reduce",
            "--diff-compiler",
            comp_a,
            comp_b,
            "--run",
            "--json",
            run_entry,
            env=env,
        )
        self.assertEqual((code3, err3), (0, ""))
        rep3 = json.loads(out3)
        self.assertIn("runtime_diff_bug", rep3["reduced_source"])
        self.assertNotIn("dead", rep3["reduced_source"])

    def test_timeout_handles_hanging_oracle(self):
        entry = self.write("hang.goose", "fn main() {}\n")
        code, out, err = run_tool(
            "reduce",
            "--cmd",
            "test -f {file} && sleep 30",
            "--timeout",
            "0.2",
            entry,
        )
        self.assertEqual((code, out), (2, ""))
        self.assertIn("timed out", err)

    def test_max_steps_in_place_no_format_and_non_interesting(self):
        src = (
            "fn a(){let x=1;let y=2;}\n"
            "fn b(){let x=1;let y=2;}\n"
            "fn c(){let x=1;let y=2;}\n"
            "fn keep(){print(777);}\n"
        )
        entry = self.write("steps.goose", src)

        # --max-steps caps oracle invocations and reports stopped_early.
        code, out, err = run_tool(
            "reduce",
            "--cmd",
            "grep -q 777 {file}",
            "--max-steps",
            "3",
            "--json",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        rep = json.loads(out)
        self.assertEqual(rep["oracle_calls"], 3)
        self.assertTrue(rep["stopped_early"])
        self.assertEqual(entry.read_text(encoding="utf-8"), src)

        # --no-format skips formatting.
        code2, out2, err2 = run_tool(
            "reduce",
            "--cmd",
            "grep -q 777 {file}",
            "--no-format",
            "--json",
            entry,
        )
        self.assertEqual((code2, err2), (0, ""))
        rep2 = json.loads(out2)
        self.assertFalse(rep2["formatted"])
        self.assertIn("777", rep2["reduced_source"])

        # --in-place updates the file itself.
        in_place = self.write("inplace.goose", src)
        code3, out3, err3 = run_tool(
            "reduce",
            "--cmd",
            "grep -q 777 {file}",
            "--in-place",
            in_place,
        )
        self.assertEqual((code3, out3, err3), (0, "", ""))
        self.assertIn("777", in_place.read_text(encoding="utf-8"))
        self.assertLess(len(in_place.read_text(encoding="utf-8")), len(src))

        # Non-interesting initial file exits 2 and never touches --output or --in-place.
        untouched = self.write("untouched.goose", src)
        out_missing = self.root / "never_created.goose"
        code4, out4, err4 = run_tool(
            "reduce",
            "--cmd",
            "grep -q NEVER_PRESENT {file}",
            "--output",
            out_missing,
            untouched,
        )
        self.assertEqual((code4, out4), (2, ""))
        self.assertIn("initial file does not satisfy oracle", err4)
        self.assertFalse(out_missing.exists())
        self.assertEqual(untouched.read_text(encoding="utf-8"), src)

    def test_help_documents_execution_warning(self):
        code, out, err = run_tool("reduce", "--help")
        self.assertEqual((code, err), (0, ""))
        self.assertIn("WARNING", out)
        self.assertIn("--diff-opt", out)
        self.assertIn("--cmd", out)
        self.assertIn("execute", out.lower())

    def test_candidate_never_overwrites_imported_sibling_named_candidate(self):
        # Regression for P1 #1: entry filename with spaces falls back to a
        # collision-free candidate name instead of overwriting `candidate.goose`.
        sibling_src = "fn helper() -> i64 {\n    return 42;\n}\n"
        sibling = self.write("proj/candidate.goose", sibling_src)
        entry_src = (
            "import candidate;\n"
            "fn dead() -> i64 { return 1; }\n"
            "fn main() {\n"
            "    let v = helper();\n"
            "    print(v + unknown_var);\n"
            "}\n"
        )
        entry = self.write("proj/my bug.goose", entry_src)
        code, out, err = run_tool(
            "reduce",
            "--crash",
            "--check-only",
            "--match",
            "unknown name",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("unknown_var", out)
        self.assertNotIn("dead", out)
        # Sibling `candidate.goose` and original entry MUST remain completely untouched.
        self.assertEqual(sibling.read_text(encoding="utf-8"), sibling_src)
        self.assertEqual(entry.read_text(encoding="utf-8"), entry_src)

    def test_rejects_output_aliasing_input(self):
        # Regression for P1 #2: --output resolving to the input via direct path,
        # relative path, symlink, or hardlink must be rejected with exit 2.
        src = "fn main() {\n    let x = 1;\n    print(x);\n}\n"
        entry = self.write("alias/entry.goose", src)
        sym = entry.parent / "sym.goose"
        sym.symlink_to(entry.name)
        hard = entry.parent / "hard.goose"
        os.link(entry, hard)
        marker = self.root / "oracle_ran"

        for out_target in (entry, Path("./entry.goose"), sym, hard):
            with self.subTest(out_target=str(out_target)):
                code, out, err = run_tool(
                    "reduce",
                    "--cmd",
                    f"touch {marker} && grep -q main {{file}}",
                    "--output",
                    out_target,
                    entry,
                    cwd=entry.parent,
                )
                self.assertEqual((code, out), (2, ""))
                self.assertIn("--in-place", err)
                self.assertFalse(marker.exists())
                self.assertEqual(entry.read_text(encoding="utf-8"), src)

    def test_preserves_valid_syntax_by_default_and_allows_opt_in(self):
        # Regression for P1 #3: parse-clean input must remain valid Goose unless
        # --allow-invalid-syntax is passed; malformed inputs reduce automatically.
        src = (
            "fn dead() {\n"
            "    print(0);\n"
            "}\n"
            "fn main() {\n"
            "    let a = 1;\n"
            "    print(target_val);\n"
            "    let b = 2;\n"
            "}\n"
        )
        entry = self.write("syntax_keep.goose", src)

        # Default: preserves valid Goose syntax even though oracle is raw grep.
        # (`print(target_val);` is only valid inside a function body, so `fn main()`
        # MUST be kept rather than line-stripped into broken top-level syntax.)
        code, out, err = run_tool(
            "reduce",
            "--cmd",
            "grep -q target_val {file}",
            "--json",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        rep = json.loads(out)
        self.assertTrue(rep["require_valid_syntax"])
        self.assertGreater(rep["syntax_rejected"], 0)
        self.assertTrue(rep["formatted"])
        # Verify reduced output parses cleanly!
        sc, sout, serr = run_tool("syntax-spans", "-", stdin=rep["reduced_source"])
        self.assertEqual((sc, serr), (0, ""))
        self.assertTrue(json.loads(sout)["ok"])
        self.assertIn("print(target_val);", rep["reduced_source"])
        self.assertIn("fn main()", rep["reduced_source"])

        # Opt-in --allow-invalid-syntax allows breaking syntax down to the single line.
        code2, out2, err2 = run_tool(
            "reduce",
            "--cmd",
            "grep -q target_val {file}",
            "--allow-invalid-syntax",
            "--no-format",
            "--json",
            entry,
        )
        self.assertEqual((code2, err2), (0, ""))
        rep2 = json.loads(out2)
        self.assertFalse(rep2["require_valid_syntax"])
        self.assertEqual(rep2["final_lines"], 1)

        # Intentionally malformed input automatically allows invalid syntax.
        bad = self.write(
            "malformed.goose",
            "fn broken( {\n"
            "    let noise = 1;\n"
            "    let keep_bad = 2;\n"
            "    let more = 3;\n",
        )
        code3, out3, err3 = run_tool(
            "reduce",
            "--cmd",
            "grep -q keep_bad {file}",
            "--no-format",
            "--json",
            bad,
        )
        self.assertEqual((code3, err3), (0, ""))
        rep3 = json.loads(out3)
        self.assertFalse(rep3["require_valid_syntax"])
        self.assertIn("keep_bad", rep3["reduced_source"])
        self.assertLess(rep3["final_lines"], 4)

    def test_preserves_transitive_imports_and_embed_file(self):
        # Regression for P1 #4: transitive imports (entry -> foo -> bar) and
        # sibling/parent-relative embed_file() assets must stay resolvable.
        self.write("tree/shared/msg.txt", "hello-embed")
        self.write("tree/app/data.txt", "local-data")
        self.write(
            "tree/app/bar.goose",
            "struct BarStruct { x: i64 }\n"
            "fn bar_val() -> BarStruct {\n"
            "    return BarStruct { x: 7 };\n"
            "}\n",
        )
        self.write(
            "tree/app/foo.goose",
            "import bar;\n"
            "fn foo_val() -> BarStruct {\n"
            '    let a = embed_file("data.txt");\n'
            '    let b = embed_file("../shared/msg.txt");\n'
            "    let r = bar_val();\n"
            "    return BarStruct { x: r.x + a.len + b.len };\n"
            "}\n",
        )
        entry = self.write(
            "tree/app/entry.goose",
            "import foo;\n"
            "fn dead_helper() -> i64 {\n"
            "    return 123;\n"
            "}\n"
            "fn main() {\n"
            "    let bad: bool = foo_val();\n"
            "    print(bad);\n"
            "}\n",
        )
        # Oracle verifies transitive `BarStruct` type error AND zero missing-embed errors.
        check_oracle = self.write(
            "check_deps.sh",
            """#!/bin/sh
out=$("$GOOSEW" --check "$1" 2>&1)
[ "$?" -ne 0 ] || exit 1
printf "%s" "$out" | grep -q "cannot open embedded file" && exit 1
printf "%s" "$out" | grep -q "BarStruct"
""",
            executable=True,
        )
        code, out, err = run_tool(
            "reduce",
            "--cmd",
            f"{check_oracle} {{file}} # $GOOSEW",
            "--json",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        rep = json.loads(out)
        self.assertIn("foo_val", rep["reduced_source"])
        self.assertIn("import foo;", rep["reduced_source"])
        self.assertNotIn("dead_helper", rep["reduced_source"])

    def test_diff_opt_and_diff_compiler_run_give_identical_argv0(self):
        # Regression for P2 #5: a program printing args()[0] must NOT trigger a
        # false differential between -O0 and -O2 or identical compilers.
        prog = self.write(
            "argv0.goose",
            "import os;\nfn main() {\n    print(args()[0]);\n}\n",
        )
        code, out, err = run_tool("reduce", "--diff-opt", prog)
        self.assertEqual((code, out), (2, ""))
        self.assertIn("identical output", err)

        # Also check `--diff-compiler A B --run` with two copies of a mock wrapper
        # whose compiled binary prints `$0` (executable path / argv[0]).
        mock_comp = self.write(
            "argv0_comp.sh",
            """#!/bin/sh
out=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift; out="$1" ;;
    esac
    shift
done
[ -n "$out" ] && printf "echo_argv0\\n" > "$out"
exit 0
""",
            executable=True,
        )
        mock_wtime = self.write(
            "argv0_wtime.sh",
            """#!/bin/sh
out=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        -o) shift; out="$1" ;;
    esac
    shift
done
printf '#!/bin/sh\\necho "$0"\\n' > "$out"
chmod 755 "$out"
""",
            executable=True,
        )
        env = dict(os.environ, WTIME_AOT=str(mock_wtime))
        code2, out2, err2 = run_tool(
            "reduce", "--diff-compiler", mock_comp, mock_comp, "--run", prog, env=env
        )
        self.assertEqual((code2, out2), (2, ""))
        self.assertIn("identical output", err2)

    def test_distinguishes_identical_fragments_at_different_locations(self):
        # Regression for P2 #6: failing to shrink `foo(1, 2)` or `f1`'s body
        # must NOT prevent shrinking identical `bar(1, 2)` or `f2`'s body.
        src = (
            "fn f1() {\n"
            "    let keep_me = 1;\n"
            "}\n"
            "fn f2() {\n"
            "    let keep_me = 1;\n"
            "}\n"
            "fn main() {\n"
            "    foo(1, 2);\n"
            "    bar(1, 2);\n"
            "}\n"
        )
        entry = self.write("dup_frags.goose", src)
        oracle = self.write(
            "dup_oracle.sh",
            """#!/bin/sh
f="$1"
grep -q "foo(1, 2)" "$f" || exit 1
grep -q "bar(" "$f" || exit 1
grep -q "fn f1()" "$f" || exit 1
grep -q "fn f2()" "$f" || exit 1
grep -q "let keep_me = 1;" "$f" || exit 1
""",
            executable=True,
        )
        code, out, err = run_tool("reduce", "--cmd", f"{oracle} {{file}}", entry)
        self.assertEqual((code, err), (0, ""))
        self.assertIn("foo(1, 2);", out)
        # `bar(1, 2)` MUST have shrunk to `bar()`.
        self.assertIn("bar();", out)
        # One of the two identical bodies (`f1`/`f2`) must have shrunk to `{}`!
        self.assertEqual(out.count("let keep_me = 1;"), 1)

    def test_cmd_placeholder_with_spaces_in_tmpdir(self):
        # Regression for P2 #8: `{file}`, `"{file}"`, and `'{file}'` must all
        # work when TMPDIR contains spaces.
        spaced_tmp = self.root / "tmp dir with spaces"
        spaced_tmp.mkdir()
        src = (
            "fn dead() {}\n"
            "fn main() {\n"
            "    let keep_space = 1;\n"
            "}\n"
        )
        entry = self.write("spaced.goose", src)
        env = dict(os.environ, TMPDIR=str(spaced_tmp))
        for cmd in (
            "test -f {file} && grep -q keep_space {file}",
            'test -f "{file}" && grep -q keep_space "{file}"',
            "test -f '{file}' && grep -q keep_space '{file}'",
        ):
            with self.subTest(cmd=cmd):
                code, out, err = run_tool("reduce", "--cmd", cmd, entry, env=env)
                self.assertEqual((code, err), (0, ""))
                self.assertIn("keep_space", out)
                self.assertNotIn("dead", out)

    def test_opt_flag_accepts_space_separated_dash_o(self):
        # Regression for P3 #9: `--opt -O2` and `--opt -O0` must work cleanly
        # alongside `--opt=-O2`.
        entry = self.write(
            "opt_flag.goose",
            "fn dead() -> i64 { return 1; }\n"
            "fn main() {\n"
            "    print(missing_symbol);\n"
            "}\n",
        )
        for opt_args in (["--opt", "-O2"], ["--opt", "-O0"], ["--opt=-O2"]):
            with self.subTest(opt_args=opt_args):
                code, out, err = run_tool(
                    "reduce",
                    "--crash",
                    *opt_args,
                    "--match",
                    "unknown name",
                    entry,
                )
                self.assertEqual((code, err), (0, ""))
                self.assertIn("missing_symbol", out)
                self.assertNotIn("dead", out)

    def test_staged_sibling_files_isolated_from_oracle_writes(self):
        # Regression for P1 #1: staged dependencies are copied (never symlinked),
        # so an oracle writing beside `{file}` can never mutate original files.
        orig_wasm = self.write("iso/main.wasm", "ORIGINAL-WASM")
        orig_foo = self.write("iso/foo.goose", "fn foo_v() -> i64 {\n    return 5;\n}\n")
        orig_sub = self.write("iso/sub/note.txt", "ORIGINAL-NOTE")
        entry = self.write(
            "iso/main.goose",
            "import foo;\n"
            "fn dead() {}\n"
            "fn main() {\n"
            "    let keep_iso = foo_v();\n"
            "    print(keep_iso);\n"
            "}\n",
        )
        oracle = self.write(
            "clobber_oracle.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
# Ensure staged dependency exists as a real file (NOT a symlink).
[ -f "$d/foo.goose" ] && [ ! -L "$d/foo.goose" ] || exit 1
echo "CLOBBERED-WASM" > "$d/main.wasm"
echo "CLOBBERED-FOO" > "$d/foo.goose"
grep -q "keep_iso" "$f"
""",
            executable=True,
        )
        code, out, err = run_tool("reduce", "--cmd", f"{oracle} {{file}}", entry)
        self.assertEqual((code, err), (0, ""))
        self.assertIn("keep_iso", out)
        self.assertNotIn("dead", out)
        # Original files MUST remain 100% untouched!
        self.assertEqual(orig_wasm.read_text(encoding="utf-8"), "ORIGINAL-WASM")
        self.assertEqual(orig_foo.read_text(encoding="utf-8"), "fn foo_v() -> i64 {\n    return 5;\n}\n")
        self.assertEqual(orig_sub.read_text(encoding="utf-8"), "ORIGINAL-NOTE")

    def test_stdlib_excluded_from_staging_root_selection(self):
        # Regression for P1 #2: goosew's bin/stdlib is excluded from staging root
        # selection so `import std;` never forces stage_root to `/` or copies std.goose.
        self.write("stdtest/shared/msg.txt", "shared-ok")
        entry = self.write(
            "stdtest/app/entry.goose",
            "import std;\n"
            "fn dead() -> i64 { return 1; }\n"
            "fn main() {\n"
            '    let bad: bool = embed_file("../shared/msg.txt").len;\n'
            "    print(bad);\n"
            "}\n",
        )
        check_oracle = self.write(
            "check_no_stdlib_staged.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
# std.goose must NOT have been copied into the staging directory, and
# ../shared/msg.txt MUST exist relative to the staged entry directory!
[ ! -e "$d/std.goose" ] || exit 1
[ -f "$d/../shared/msg.txt" ] || exit 1
out=$("$GOOSEW" --check "$f" 2>&1)
[ "$?" -ne 0 ] || exit 1
printf "%s" "$out" | grep -q "cannot open embedded file" && exit 1
printf "%s" "$out" | grep -q "got .i64., expected .bool."
""",
            executable=True,
        )
        code, out, err = run_tool(
            "reduce", "--cmd", f"{check_oracle} {{file}} # $GOOSEW", entry
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("embed_file", out)
        self.assertNotIn("dead", out)

    def test_preserves_symlinked_dependency_logical_paths(self):
        # Regression for P2 #3: symlinked imports (`lib.goose -> actual.goose`) and
        # symlinked embed_file targets (`alias.txt -> real_data.txt`) are copied at
        # their logical paths rather than resolved target names.
        real_mod = self.write(
            "symproj/other/actual.goose",
            "struct ActualType { v: i64 }\n"
            "fn actual_fn() -> ActualType {\n"
            "    return ActualType { v: 1 };\n"
            "}\n",
        )
        real_data = self.write("symproj/other/real_data.txt", "real-bytes")
        proj_dir = self.root / "symproj/app"
        proj_dir.mkdir(parents=True)
        (proj_dir / "lib.goose").symlink_to(real_mod)
        (proj_dir / "alias.txt").symlink_to(real_data)
        entry = self.write(
            "symproj/app/entry.goose",
            "import lib;\n"
            "fn dead() {}\n"
            "fn main() {\n"
            '    let d = embed_file("alias.txt");\n'
            "    let a = actual_fn();\n"
            "    let bad: bool = a;\n"
            "    print(d.len, bad);\n"
            "}\n",
        )
        oracle = self.write(
            "check_sym_deps.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
[ -f "$d/lib.goose" ] && [ ! -L "$d/lib.goose" ] || exit 1
[ -f "$d/alias.txt" ] && [ ! -L "$d/alias.txt" ] || exit 1
out=$("$GOOSEW" --check "$f" 2>&1)
[ "$?" -ne 0 ] || exit 1
printf "%s" "$out" | grep -q "cannot open embedded file" && exit 1
printf "%s" "$out" | grep -q "ActualType"
""",
            executable=True,
        )
        code, out, err = run_tool(
            "reduce", "--cmd", f"{oracle} {{file}} # $GOOSEW", entry
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("import lib;", out)
        self.assertNotIn("dead", out)
        self.assertEqual(real_data.read_text(encoding="utf-8"), "real-bytes")

    def test_relative_imports_from_importing_module_and_build_dir_dep(self):
        # Regression for P2 #4: `import .helper;` inside `sub/mod.goose` resolves
        # against `sub/` (not entry dir), and explicit deps under `build/` are staged.
        self.write("relproj/helper.goose", "fn wrong_root_helper() -> i64 { return 1; }\n")
        self.write(
            "relproj/sub/helper.goose",
            "struct SubHelperType { n: i64 }\n"
            "fn sub_helper() -> SubHelperType {\n"
            "    return SubHelperType { n: 2 };\n"
            "}\n",
        )
        self.write(
            "relproj/sub/mod.goose",
            "import .helper;\n"
            "fn from_sub() -> SubHelperType {\n"
            "    return sub_helper();\n"
            "}\n",
        )
        self.write(
            "relproj/build/gen.goose",
            "fn gen_num() -> i64 {\n"
            "    return 3;\n"
            "}\n",
        )
        entry = self.write(
            "relproj/entry.goose",
            "import sub.mod;\n"
            "import build.gen;\n"
            "fn dead() {}\n"
            "fn main() {\n"
            "    let g = gen_num();\n"
            "    let bad: bool = from_sub();\n"
            "    print(g, bad);\n"
            "}\n",
        )
        # Run with `--cmd` WITHOUT setting GOOSEW during staging? Even with GOOSEW
        # unset in staging, `_collect_local_deps_bfs` alone must find sub/helper.goose
        # and build/gen.goose! Verify both files exist in the staging dir.
        oracle = self.write(
            "check_rel_build.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
[ -f "$d/sub/helper.goose" ] && [ ! -L "$d/sub/helper.goose" ] || exit 1
[ -f "$d/build/gen.goose" ] && [ ! -L "$d/build/gen.goose" ] || exit 1
[ ! -e "$d/helper.goose" ] || exit 1
grep -q "from_sub" "$f" && grep -q "gen_num" "$f"
""",
            executable=True,
        )
        code, out, err = run_tool("reduce", "--cmd", f"{oracle} {{file}}", entry)
        self.assertEqual((code, err), (0, ""))
        self.assertIn("from_sub", out)
        self.assertIn("gen_num", out)
        self.assertNotIn("dead", out)

        # Also verify with real goosew --crash --check-only!
        code2, out2, err2 = run_tool(
            "reduce", "--crash", "--check-only", "--match", "SubHelperType", entry
        )
        self.assertEqual((code2, err2), (0, ""))
        self.assertIn("import sub.mod;", out2)
        self.assertIn("from_sub", out2)
        self.assertNotIn("dead", out2)

    def test_reserves_candidate_companion_build_filename(self):
        # Regression for P2 #5: if `candidate.build` exists in entry.parent while
        # entry has spaces in its name, choose_candidate_name skips `candidate.goose`.
        self.write("buildcoll/candidate.build", "main_thread_only = 1;\n")
        entry = self.write(
            "buildcoll/my bug.goose",
            "fn dead() {}\n"
            "fn main() {\n"
            "    print(missing_sym);\n"
            "}\n",
        )
        code, out, err = run_tool(
            "reduce",
            "--crash",
            "--check-only",
            "--match",
            "unknown name",
            entry,
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("missing_sym", out)
        self.assertNotIn("dead", out)
        self.assertEqual(
            (self.root / "buildcoll/candidate.build").read_text(encoding="utf-8"),
            "main_thread_only = 1;\n",
        )

    def test_nested_shell_quoting_in_file_placeholder_with_spaces(self):
        # Regression for P2 #6: nested `$(dirname "{file}")` / backtick quoting
        # works when TMPDIR contains spaces.
        spaced_tmp = self.root / "nested tmp spaces"
        spaced_tmp.mkdir()
        entry = self.write(
            "nested_q.goose",
            "fn dead() {}\n"
            "fn main() {\n"
            "    let keep_nested = 1;\n"
            "}\n",
        )
        env = dict(os.environ, TMPDIR=str(spaced_tmp))
        for cmd in (
            'test -d "$(dirname "{file}")" && grep -q keep_nested "{file}"',
            'test -d "$(dirname {file})" && grep -q keep_nested {file}',
            'test -d "$(dirname \'{file}\')" && grep -q keep_nested \'{file}\'',
            'test -d "`dirname {file}`" && grep -q keep_nested {file}',
        ):
            with self.subTest(cmd=cmd):
                code, out, err = run_tool("reduce", "--cmd", cmd, entry, env=env)
                self.assertEqual((code, err), (0, ""))
                self.assertIn("keep_nested", out)
                self.assertNotIn("dead", out)

    def test_ignores_malformed_embed_file_with_nul_byte(self):
        # Regression for P3 #7: malformed embed_file("x\x00y") must not crash
        # dependency discovery with ValueError: embedded null byte.
        p = self.root / "nul_embed.goose"
        p.write_bytes(
            b'// embed_file("x\x00y")\n'
            b"fn dead() {}\n"
            b"fn main() {\n"
            b"    let keep_nul = 1;\n"
            b"}\n"
        )
        code, out, err = run_tool(
            "reduce",
            "--cmd",
            "grep -q keep_nul {file}",
            "--no-format",
            p,
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("keep_nul", out)
        self.assertNotIn("Traceback", err)

    def test_local_package_import_with_build_file_fallback(self):
        # Regression for P1 #1: `import pkg from "./vendor";` copies vendor/pkg.goose,
        # vendor/pkg.build, and package-internal imports even without `--wasm-deps`.
        self.write(
            "pkgproj/vendor/util.goose",
            "struct PkgType { n: i64 }\nfn util_v() -> PkgType { return PkgType { n: 9 }; }\n",
        )
        self.write(
            "pkgproj/vendor/mylib.goose",
            "import util;\nfn lib_v() -> PkgType { return util_v(); }\n",
        )
        self.write("pkgproj/vendor/mylib.build", "main_thread_only = true;\n")
        entry = self.write(
            "pkgproj/entry.goose",
            'import mylib from "./vendor";\n'
            "fn dead() {}\n"
            "fn main() {\n"
            "    let bad: bool = lib_v();\n"
            "    print(bad);\n"
            "}\n",
        )
        # First verify via --cmd (no GOOSEW -> pure BFS fallback!) that vendor files
        # including mylib.build and util.goose were staged as isolated copies.
        oracle = self.write(
            "check_pkg_bfs.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
[ -f "$d/vendor/mylib.goose" ] && [ ! -L "$d/vendor/mylib.goose" ] || exit 1
[ -f "$d/vendor/mylib.build" ] && [ ! -L "$d/vendor/mylib.build" ] || exit 1
[ -f "$d/vendor/util.goose" ] && [ ! -L "$d/vendor/util.goose" ] || exit 1
grep -q "lib_v" "$f"
""",
            executable=True,
        )
        code, out, err = run_tool("reduce", "--cmd", f"{oracle} {{file}}", entry)
        self.assertEqual((code, err), (0, ""))
        self.assertIn("lib_v", out)
        self.assertNotIn("dead", out)

        # Also verify with real goosew --crash --check-only!
        code2, out2, err2 = run_tool(
            "reduce", "--crash", "--check-only", "--match", "PkgType", entry
        )
        self.assertEqual((code2, err2), (0, ""))
        self.assertIn('import mylib from "./vendor";', out2)
        self.assertNotIn("dead", out2)

    def test_stages_embed_shader_even_when_wasm_deps_succeeds(self):
        # Regression for P1 #2: `embed_shader("tri.vert")` is not emitted by
        # `goosew --wasm-deps`, so staging must discover and copy it explicitly.
        self.write("shproj/tri.vert", "#version 450\nvoid main() {}\n")
        entry = self.write(
            "shproj/entry.goose",
            "fn dead() -> i64 { return 1; }\n"
            "fn main() {\n"
            '    let bad: bool = embed_shader("tri.vert").len;\n'
            "    print(bad);\n"
            "}\n",
        )
        oracle = self.write(
            "check_shader.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
[ -f "$d/tri.vert" ] && [ ! -L "$d/tri.vert" ] || exit 1
out=$("$GOOSEW" --check "$f" 2>&1)
[ "$?" -ne 0 ] || exit 1
printf "%s" "$out" | grep -q "cannot open embedded shader" && exit 1
printf "%s" "$out" | grep -q "got .i64., expected .bool."
""",
            executable=True,
        )
        code, out, err = run_tool(
            "reduce", "--cmd", f"{oracle} {{file}} # $GOOSEW", entry
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("embed_shader", out)
        self.assertNotIn("dead", out)

    def test_resolves_const_embed_file_and_embed_shader_paths(self):
        # Regression for P2 #3: chained immutable `const`/`let` aliases and parens
        # in `embed_file(expr)` and `embed_shader(expr)` are resolved during BFS staging.
        self.write("cembed/payload.txt", "const-payload")
        self.write("cembed/fx.frag", "#version 450\nvoid main() {}\n")
        entry = self.write(
            "cembed/entry.goose",
            'const RAW_DATA: const u8[:] = "payload.txt";\n'
            "let DATA_ALIAS = (RAW_DATA);\n"
            'const SHADER_PATH = ("fx.frag");\n'
            "fn dead() {}\n"
            "fn main() {\n"
            "    let a = embed_file((DATA_ALIAS));\n"
            "    let b = embed_shader(SHADER_PATH);\n"
            "    print(a.len + b.len);\n"
            "}\n",
        )
        # Pure --cmd (no GOOSEW -> forces fallback BFS resolution!).
        oracle = self.write(
            "check_const_embed.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
[ -f "$d/payload.txt" ] || exit 1
[ -f "$d/fx.frag" ] || exit 1
grep -q "embed_file" "$f" && grep -q "embed_shader" "$f"
""",
            executable=True,
        )
        code, out, err = run_tool("reduce", "--cmd", f"{oracle} {{file}}", entry)
        self.assertEqual((code, err), (0, ""))
        self.assertIn("embed_file", out)
        self.assertIn("embed_shader", out)
        self.assertNotIn("dead", out)

    def test_spaced_import_tokens_resolve_cleanly(self):
        # Regression for P2 #4: `import sub /* c */ . mod;` resolves to `sub/mod.goose`.
        self.write("spimp/sub/mod.goose", "fn sub_v() -> i64 { return 3; }\n")
        entry = self.write(
            "spimp/entry.goose",
            "import sub /* comment */ . mod;\n"
            "fn dead() {}\n"
            "fn main() {\n"
            "    let keep_sp = sub_v();\n"
            "    print(keep_sp);\n"
            "}\n",
        )
        oracle = self.write(
            "check_spimp.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
[ -f "$d/sub/mod.goose" ] || exit 1
grep -q "keep_sp" "$f"
""",
            executable=True,
        )
        code, out, err = run_tool("reduce", "--cmd", f"{oracle} {{file}}", entry)
        self.assertEqual((code, err), (0, ""))
        self.assertIn("keep_sp", out)
        self.assertNotIn("dead", out)

    def test_keeps_project_local_symlink_pointing_into_stdlib(self):
        # Regression for P2 #5: a project-local symlink `data.txt -> build/stdlib/std.goose`
        # referenced by `embed_file("data.txt")` must still be copied into staging.
        stdlib_file = ROOT / "build/stdlib/std.goose"
        self.assertTrue(stdlib_file.is_file())
        proj = self.root / "stdalias"
        proj.mkdir()
        (proj / "data.txt").symlink_to(stdlib_file)
        entry = self.write(
            "stdalias/entry.goose",
            "fn dead() {}\n"
            "fn main() {\n"
            '    let bad: bool = embed_file("data.txt").len;\n'
            "    print(bad);\n"
            "}\n",
        )
        oracle = self.write(
            "check_stdalias.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
[ -f "$d/data.txt" ] && [ ! -L "$d/data.txt" ] || exit 1
out=$("$GOOSEW" --check "$f" 2>&1)
[ "$?" -ne 0 ] || exit 1
printf "%s" "$out" | grep -q "cannot open embedded file" && exit 1
printf "%s" "$out" | grep -q "got .i64., expected .bool."
""",
            executable=True,
        )
        code, out, err = run_tool(
            "reduce", "--cmd", f"{oracle} {{file}} # $GOOSEW", entry
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("embed_file", out)
        self.assertNotIn("dead", out)

    def test_preserves_explicitly_referenced_companion_build_paths(self):
        # Regression for P2 #6: companion `.build` is copied to candidate stem AND
        # explicit embeds referencing a symlink to it (`cfg.txt`) or the original
        # renamed `.build` (`bad name.build`) remain staged at their referenced paths.
        self.write("bref/bad name.build", "main_thread_only = true;\n")
        (self.root / "bref/cfg.txt").symlink_to(self.root / "bref/bad name.build")
        entry = self.write(
            "bref/bad name.goose",
            "fn dead() {}\n"
            "fn main() {\n"
            '    let a = embed_file("cfg.txt");\n'
            '    let b = embed_file("bad name.build");\n'
            "    let bad: bool = a.len + b.len;\n"
            "    print(bad);\n"
            "}\n",
        )
        oracle = self.write(
            "check_bref.sh",
            """#!/bin/sh
f="$1"
d=$(dirname "$f")
[ -f "$d/cfg.txt" ] && [ -f "$d/bad name.build" ] || exit 1
out=$("$GOOSEW" --check "$f" 2>&1)
[ "$?" -ne 0 ] || exit 1
printf "%s" "$out" | grep -q "cannot open embedded file" && exit 1
printf "%s" "$out" | grep -q "got .i64., expected .bool."
""",
            executable=True,
        )
        code, out, err = run_tool(
            "reduce", "--cmd", f"{oracle} {{file}} # $GOOSEW", entry
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("embed_file", out)
        self.assertNotIn("dead", out)

    def test_preserves_filesystem_semantics_for_symlinked_entry_path(self):
        # Regression for P2 #7: `link/../sub/entry.goose` where `link -> real/sub`
        # resolves via POSIX filesystem semantics instead of collapsing `link/..` lexically.
        self.write("fssem/real/sub/dep.goose", "fn dep_v() -> i64 { return 7; }\n")
        self.write(
            "fssem/real/sub/entry.goose",
            "import dep;\n"
            "fn dead() {}\n"
            "fn main() {\n"
            "    let bad: bool = dep_v();\n"
            "    print(bad);\n"
            "}\n",
        )
        (self.root / "fssem/link").symlink_to(self.root / "fssem/real/sub")
        via_symlink = self.root / "fssem/link/../sub/entry.goose"
        code, out, err = run_tool(
            "reduce",
            "--crash",
            "--check-only",
            "--match",
            "got .i64., expected .bool.",
            via_symlink,
        )
        self.assertEqual((code, err), (0, ""))
        self.assertIn("dep_v", out)
        self.assertNotIn("dead", out)

    def test_escaped_quotes_in_backticks_and_quoted_heredocs(self):
        # Regression for P2 #8 (escaped quotes inside double-quoted backticks)
        # and P3 #9 (literal path substitution inside quoted heredocs).
        spaced_tmp = self.root / "bt heredoc spaces"
        spaced_tmp.mkdir()
        entry = self.write(
            "bt_hd.goose",
            "fn dead() {}\n"
            "fn main() {\n"
            "    let keep_bthd = 1;\n"
            "}\n",
        )
        env = dict(os.environ, TMPDIR=str(spaced_tmp))
        heredoc_squote = (
            f"{sys.executable} - <<'EOF'\n"
            'import pathlib, sys\n'
            'sys.exit(0 if "keep_bthd" in pathlib.Path("{file}").read_text() else 1)\n'
            "EOF"
        )
        heredoc_dquote = (
            'p=$(cat <<"EOF"\n'
            "{file}\n"
            "EOF\n"
            ')\n'
            'grep -q keep_bthd "$p"'
        )
        heredoc_tab_escaped = (
            "p=$(cat <<-\\EOF\n"
            "\t{file}\n"
            "\tEOF\n"
            ")\n"
            'p=${p#\t}\n'
            'grep -q keep_bthd "$p"'
        )
        for cmd in (
            r'test -d "`dirname \"{file}\"`" && grep -q keep_bthd "{file}"',
            heredoc_squote,
            heredoc_dquote,
            heredoc_tab_escaped,
        ):
            with self.subTest(cmd=cmd):
                code, out, err = run_tool("reduce", "--cmd", cmd, entry, env=env)
                self.assertEqual((code, err), (0, ""))
                self.assertIn("keep_bthd", out)
                self.assertNotIn("dead", out)


if __name__ == "__main__":
    unittest.main()
