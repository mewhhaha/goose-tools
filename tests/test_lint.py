"""Lint through the installed-style wrapper and the editor protocol."""
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

from client import Client, ROOT, TOOL

FIXTURES = ROOT / "tests/lint"
CLEAN = FIXTURES / "clean.goose"
WARNINGS = FIXTURES / "warnings.goose"


def lint(*args, cwd=ROOT):
    result = subprocess.run([TOOL, "lint", *args], cwd=cwd, capture_output=True, text=True, timeout=30)
    return result.returncode, result.stdout, result.stderr


class Lint(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.main = self.root / "main.goose"

    def report(self, entry, status):
        code, out, err = lint("--json", entry)
        self.assertEqual((code, err), (status, ""), out)
        return json.loads(out)

    def compare_editor(self, entry, rows):
        client = Client(entry.parent, encoding="utf-8")
        self.addCleanup(client.close)
        client.open(entry)
        self.assertCountEqual(
            [(Path(r["path"]).name, r["message"], r["range"], 2 if r["severity"] == "warning" else 1)
             for r in rows],
            [(file, d["message"], d["range"], d["severity"])
             for file, items in client.diagnostics.items() for d in items])
        return client

    def test_clean(self):
        # Inferred width and reference, bitwise &, strings, and a possible comparison.
        self.assertEqual(lint(CLEAN), (0, "", ""))
        self.assertEqual(lint("--json", "../lint/clean.goose", cwd=FIXTURES), (0, "[]\n", ""))
        self.compare_editor(CLEAN, [])

    def test_rules_and_quick_fixes(self):
        before = WARNINGS.read_bytes()
        rows = self.report(WARNINGS, 1)
        expected = [("constant-comparison", 1, 13, 14), ("redundant-reference", 10, 27, 28),
                    ("redundant-cast", 12, 19, 21)]
        self.assertEqual([r["rule"] for r in rows], [e[0] for e in expected])
        text = ""
        for row, (rule, line, start, end) in zip(rows, expected):
            self.assertEqual(row["path"], str(WARNINGS))
            self.assertEqual(row["severity"], "warning")
            self.assertEqual(row["range"], {"start": {"line": line, "character": start},
                                            "end": {"line": line, "character": end}})
            text += (f"{WARNINGS}:{line+1}:{start+1}-{line+1}:{end+1}: "
                     f"warning[{rule}]: {row['message']}\n")
        self.assertEqual(lint(WARNINGS), (1, text, ""))
        self.assertEqual(WARNINGS.read_bytes(), before)

        client = self.compare_editor(WARNINGS, rows)
        for row, title in zip(rows[1:], ["Remove the redundant &", "Remove the redundant cast"]):
            actions = client.ask("textDocument/codeAction", {
                "textDocument": {"uri": client.uri(WARNINGS)}, "range": row["range"],
                "context": {"diagnostics": [], "only": ["quickfix"]}})
            fix, = actions
            self.assertEqual(fix["title"], title)
            self.assertEqual(fix["diagnostics"][0]["range"], row["range"])
            edit, = fix["edit"]["changes"][client.uri(WARNINGS)]
            a, b = edit["range"]["start"], edit["range"]["end"]
            lines = before.decode().splitlines(keepends=True)
            line = lines[a["line"]]
            lines[a["line"]] = line[:a["character"]] + edit["newText"] + line[b["character"]:]
            self.main.write_text("".join(lines))
            self.assertEqual(self.report(self.main, 1), [dict(r, path=str(self.main)) for r in rows if r != row])

    def test_imports_and_byte_columns(self):
        other = self.root / "data.goose"
        other.write_text('fn widen(n: u8) -> i64 { print("🐥"); return n as i64; }\r\n')
        self.main.write_text("import data;\nfn main() { let x = widen(1); print(x as i64); }\n")
        rows = self.report(self.main, 1)
        self.assertEqual([r["path"] for r in rows], [str(other), str(self.main)])
        self.assertEqual(rows[0]["range"]["start"], {"line": 0, "character": other.read_bytes().index(b"as ")})
        self.assertEqual(lint("--json", self.main), lint("--json", "./main.goose", cwd=self.root))
        self.compare_editor(self.main, rows)

    def test_cli_performance_findings_do_not_enter_the_editor(self):
        entry = ROOT / "tests/performance/queries.goose"
        self.assertEqual(len(self.report(entry, 1)), 8)
        client = self.compare_editor(entry, [])
        actions = client.ask("textDocument/codeAction", {
            "textDocument": {"uri": client.uri(entry)}, "range": self.report(entry, 1)[0]["range"],
            "context": {"diagnostics": [], "only": ["quickfix"]}})
        self.assertFalse(actions)

    def test_build_file_error(self):
        self.main.write_text("fn main() {}")
        companion = self.main.with_suffix(".build")
        companion.write_text("main_thread_only = 1;")
        row, = self.report(self.main, 2)
        self.assertEqual((row["path"], row["rule"]), (str(companion), "goose-error"))

    def test_standard_library(self):
        self.main.write_text("import os;\nfn main() { print(arg_count()); }")
        self.assertEqual(lint(self.main), (0, "", ""))
        self.assertEqual(lint("--stdlib", ROOT / "build/stdlib", self.main), (0, "", ""))

    def test_errors(self):
        for source, fragment in [
            ("fn main( {", ""),
            ("import absent;\nfn main() {}", ""),
            ("fn main() { print(nope); }", "unknown name"),
            ("fn bad() -> i64& { var x = 1; return x; }\nfn main() { print(bad()); }", "returned reference"),
        ]:
            with self.subTest(source):
                self.main.write_text(source)
                rows = self.report(self.main, 2)
                self.assertEqual((rows[0]["rule"], rows[0]["severity"]), ("goose-error", "error"))
                self.assertIn(fragment, rows[0]["message"])
                self.compare_editor(self.main, rows)

    def test_other_warnings_and_error_precedence(self):
        self.main.write_text("deprecated fn old() {}\nfn main() { old(); }")
        row, = self.report(self.main, 1)
        self.assertEqual(row["rule"], "goose-warning")
        self.main.write_text("fn main() { let n: u8 = 1; let m: i64 = n as i64; print(m, nope); }")
        self.assertEqual([r["rule"] for r in self.report(self.main, 2)], ["redundant-cast", "goose-error"])

    def test_arguments(self):
        self.assertIn("entry.goose", lint("--help")[1])
        for args in [(), ("--stdio",), ("--bad",), (CLEAN, WARNINGS), (self.main,), (self.root,),
                     ("--stdlib", self.root, CLEAN)]:
            with self.subTest(args):
                code, out, err = lint(*args)
                self.assertEqual((code, out), (2, ""))
                self.assertTrue(err)


if __name__ == "__main__":
    unittest.main()
