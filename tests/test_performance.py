"""Typed performance findings via the Linux wrapper. No benchmark thresholds."""
import json
from pathlib import Path
import tempfile
import unittest
from client import ROOT
from test_lint import lint

COSTS = ROOT / "tests/performance/costs.goose"
CONTROLS = COSTS.with_name("controls.goose")
RULES = (["duplicate-scan"] * 3 +
         "repeat-trim loop-scan push-loop fill-loop copy-length concat-length append-concat split-first "
         "split-count word-count split-iteration word-iteration front-insertion front-removal prefix-search".split())


def edit(source, fixes):
    lines = source.splitlines(keepends=True)
    for fix in reversed(fixes):
        a, b = fix["range"]["start"], fix["range"]["end"]
        assert a["line"] == b["line"]
        line = lines[a["line"]]
        lines[a["line"]] = line[:a["character"]] + fix["newText"].encode() + line[b["character"]:]
    return b"".join(lines)


class Performance(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.entry = Path(d.name) / "main.goose"

    def rows(self, path, status, *args):
        rc, text, err = lint("--json", *args, path)
        self.assertEqual((rc, err), (status, ""), text)
        return json.loads(text)

    def test_catalogue(self):
        before = COSTS.read_bytes()
        rows = self.rows(COSTS, 1, "--advice")
        self.assertEqual([r["rule"] for r in rows], RULES)
        self.assertEqual(self.rows(COSTS, 1), rows[:4])
        self.assertEqual([r["severity"] for r in rows], ["warning"] * 4 + ["advice"] * 14)
        self.assertEqual([r["rule"] for r in rows if "fix" in r], RULES[:3])
        expected = ["find(s, t)", "rfind(s, t)", "position(s, q)", "trim_start", "find", "push",
                    "push", "copy", "concat", "concat", "split", "split", "words", "split", "words",
                    "insert_at", "remove_at", "find"]
        for r, token in zip(rows, expected):
            a, b = r["range"]["start"], r["range"]["end"]
            self.assertEqual(a["line"], b["line"])
            self.assertEqual(before.splitlines()[a["line"]][a["character"]:b["character"]], token.encode())
            self.assertEqual(str(COSTS), r["path"])
            self.assertGreater(len(r["message"]), 50)
        self.assertEqual(lint("--advice", "--json", COSTS), lint("--json", "--advice", COSTS))
        self.assertEqual(before, COSTS.read_bytes())

    def test_fix_individually_and_together(self):
        rows = self.rows(COSTS, 1)
        fixes = [r["fix"] for r in rows if "fix" in r]
        self.assertEqual([f["newText"] for f in fixes], ["first", "last", "byte"])
        for subset in [[fix] for fix in fixes] + [fixes]:
            self.entry.write_bytes(edit(COSTS.read_bytes(), subset))
            result = self.rows(self.entry, 1, "--advice")
            self.assertEqual([r["rule"] for r in result], RULES[len(subset):])

    def test_close_controls(self):
        self.assertEqual(self.rows(CONTROLS, 0, "--advice"), [])

    def test_conditional_only(self):
        self.entry.write_text("import std; fn main() { print(words(\"one two\").len); }")
        self.assertEqual(self.rows(self.entry, 0), [])
        row, = self.rows(self.entry, 0, "--advice")
        self.assertEqual(row["rule"], "word-count")
        self.assertNotIn("fix", row)
        self.assertIn("advice[word-count]", lint("--advice", self.entry)[1])

    def test_library_identity(self):
        std = ROOT / "build/stdlib/std.goose"
        self.entry.with_name("std.goose").write_bytes(b"// custom library\n" + std.read_bytes())
        rows = self.rows(COSTS, 0, "--advice", "--stdlib", self.entry.parent)
        self.assertEqual([r["rule"] for r in rows], ["push-loop", "fill-loop", "copy-length"])
        self.entry.write_text("fn words(x: i64) -> i64[2] { return [x,x]; } fn main() { print(words(3).len); }")
        self.assertEqual(self.rows(self.entry, 0, "--advice"), [])

    def test_skip_unsafe_edits(self):
        for second in ["find(t,s)", "rfind(s,t)", "find(s, /* keep */ t)", "find(s, t[..])",
                       "find(s, ping(t))", "find(s,t); print(1)"]:
            body = f"let a = find(s,t); let b = {second};"
            if second.endswith("print(1)"):
                body = "let a = find(s,t); print(1); let b = find(s,t);"
            self.entry.write_text("import std; fn ping(s: const u8[:]) -> const u8[:] { print(s); return s; } "
                                  "fn f(s: const u8[:], t: const u8[:]) { " + body +
                                  ' print(a,b); } fn main() { f("a","b"); }')
            self.assertEqual(self.rows(self.entry, 0, "--advice"), [], second)

    def test_type_and_lifetime_gate(self):
        for src in ["fn bad() { print(unknown); }", "fn bad() -> i64& { var x = 1; return x; }"]:
            self.entry.write_text(src + "\n" + COSTS.read_text().replace("fn main() {", "fn main() { bad();"))
            rows = self.rows(self.entry, 2, "--advice")
            self.assertTrue(rows)
            self.assertEqual({r["rule"] for r in rows}, {"goose-error"})


if __name__ == "__main__":
    unittest.main()
