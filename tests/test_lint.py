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

    def test_unresolved_pointee_stops_before_linting(self):
        for suffix, op in [("&", "="), ("&", "+="), ("&?", "=")]:
            with self.subTest(suffix=suffix, op=op):
                # Assignment looks through the reference. Its unresolved element
                # must never be treated as an index into the checker's type table.
                source = (f"fn f(a: nowhere::Missing{suffix}) {{ a {op} 1; }}\n"
                          "fn main() { var x = 1; f(x); print(x); }\n")
                self.main.write_text(source)
                row, = self.report(self.main, 2)
                self.assertEqual((row["rule"], row["message"]), ("goose-error", "unknown type: Missing"))
                self.assertEqual(row["range"], {"start": {"line": 0, "character": 17},
                                                "end": {"line": 0, "character": 24}})
                args = ["--advice", "--performance-only"]
                code, run = self.compare_sarif(self.main, *args)
                self.assertEqual((code, [r["ruleId"] for r in run["results"]]), (2, ["goose-error"]))
                code, patch, err = lint("--diff", *args, self.main)
                self.assertEqual((code, patch), (2, ""))
                self.assertIn(row["message"], err)
                self.assertEqual(self.main.read_text(), source)

    def test_unresolved_pointee_recovers_in_editor(self):
        (self.root / "types.goose").write_text("namespace shapes;\nstruct Point { x: i64 }\n")
        good = ("import types;\n"
                "fn f(a: shapes::Point&) { a = shapes::Point { x: 2 }; }\n"
                "fn main() { var x = shapes::Point { x: 1 }; f(x); print(x.x); }\n")
        bad = good.replace("shapes::Point&", "shapes::Missing&")
        self.main.write_text(good)
        self.assertEqual(self.report(self.main, 0), [])
        for encoding in ("utf-8", "utf-16"):
            with self.subTest(encoding=encoding):
                server = Client(self.root, encoding=encoding)
                self.addCleanup(server.close)
                server.open(self.main)
                request = {"textDocument": {"uri": server.uri(self.main)},
                           "options": {"tabSize": 2, "insertSpaces": False}}
                for text in (bad, good, bad, good):
                    server.edit(self.main, text)
                    server.settle()
                    diagnostics = server.diagnostics[self.main.name]
                    self.assertEqual([d["message"] for d in diagnostics],
                                     ["unknown type: Missing"] if text == bad else [])
                    self.assertIsInstance(server.ask("textDocument/formatting", request), list)

    def test_record_equality_with_an_unresolved_field(self):
        for op in ("==", "!="):
            for suffix in ("", "&"):
                with self.subTest(op=op, suffix=suffix):
                    source = (f"struct Box {{ tag: i64, data: nowhere::Missing{suffix} }}\n"
                              f"fn same(a: Box, b: Box) -> bool {{ return a {op} b; }}\n"
                              "fn main() {}\n")
                    self.main.write_text(source)
                    # No cascading errors from the compiler-generated comparison.
                    row, = self.report(self.main, 2)
                    self.assertEqual((row["rule"], row["message"]), ("goose-error", "unknown type: Missing"))
                    self.compare_editor(self.main, [row])
                    self.main.write_text(source.replace("nowhere::Missing", "i64"))
                    self.assertEqual(self.report(self.main, 0), [])

    def test_other_warnings_and_error_precedence(self):
        self.main.write_text("deprecated fn old() {}\nfn main() { old(); }")
        row, = self.report(self.main, 1)
        self.assertEqual(row["rule"], "goose-warning")
        self.main.write_text("fn main() { let n: u8 = 1; let m: i64 = n as i64; print(m, nope); }")
        self.assertEqual([r["rule"] for r in self.report(self.main, 2)], ["redundant-cast", "goose-error"])

    def test_performance_focus_and_error_precedence(self):
        self.assertEqual(lint('--performance-only', '--json', WARNINGS), (0, '[]\n', ''))
        self.main.write_text('import std; deprecated fn old(){} fn main(){old(); print(words("hi").len);}')
        rc, data, err = lint('--performance-only', '--json', '--advice', self.main)
        self.assertEqual((rc, err), (0, ''))
        row, = json.loads(data)
        self.assertEqual((row['severity'], row['rule']), ('advice', 'word-count'))
        self.assertEqual(lint('--performance-only', '--diff', self.main), (0, '', ''))
        self.main.write_text('import std; fn main(){print(words("hi").len, bad);}')
        rc, data, err = lint('--performance-only', '--json', '--advice', self.main)
        self.assertEqual((rc, err), (2, ''))
        self.assertEqual([r['rule'] for r in json.loads(data)], ['goose-error'])
        rc, data, err = lint('--diff', '--advice', self.main)
        self.assertEqual((rc, data), (2, ''))
        self.assertIn('goose-error', err)
        self.assertEqual(lint('--diff', '--json', self.main)[:2], (2, ''))

    def test_import_patch_is_the_checked_json_edit_set(self):
        # Two files in the same trial, edits on one line, multibyte text,
        # a comment between statements and separate newline conventions.
        other = self.root / 'other.goose'
        other.write_bytes(('import std;\r\nfn helper(s:const u8[:],t:const u8[:]) { '
                           'print("🪿"); let i=find(s,t); /*keep*/ let yes=starts_with(s,t); '
                           'let n=hash(s); let m=hash(s); print(i,yes,n,m); }\r\n').encode())
        self.main.write_bytes(b'import std; import other;\n'
                              b'fn run(s:const u8[:],t:const u8[:]) { let a=compare(s,t); '
                              b'let b=compare(t,s);print(a,b);helper(s,t); }\n'
                              b'fn main(){run("abc","bc");}')
        before = {p: p.read_bytes() for p in (self.main, other)}
        rows = self.report(self.main, 1)
        self.assertEqual([r['rule'] for r in rows], ['reverse-comparison', 'reuse-prefix', 'duplicate-hash'])
        result = subprocess.run([TOOL, 'lint', '--diff', '--performance-only', 'main.goose'],
                                capture_output=True, cwd=self.root, timeout=30)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(result.stdout.count(b'--- a/'), 2)
        self.assertNotIn(b'warning[', result.stdout)
        self.assertIn(b'replace with: i == 0', result.stderr)
        for path, data in before.items():
            self.assertEqual(path.read_bytes(), data)
        subprocess.run(['git', 'apply', '--whitespace=nowarn', '-'], input=result.stdout,
                       cwd=self.root, check=True, timeout=30)
        for path, data in before.items():
            from test_performance import edit
            expected = edit(data, [r['fix'] for r in rows if Path(r['path']) == path])
            self.assertEqual(path.read_bytes(), expected)
        self.assertEqual(lint('--diff', self.main), (0, '', ''))
        self.assertEqual(self.report(self.main, 0), [])

    def test_diff_never_rewrites_advice_or_compiler_warnings(self):
        rc, patch, err = lint('--diff', WARNINGS)
        self.assertEqual((rc, patch), (1, ''))
        self.assertIn('redundant-reference', err)
        src = ROOT / 'tests/performance/encoding.goose'
        rc, patch, err = lint('--diff', '--advice', src)
        self.assertEqual((rc, patch), (0, ''))
        self.assertIn('advice[', err)
        self.assertNotIn('replace with:', err)

    def test_catalogue(self):
        rc, text, err = lint("--list-rules", "--json", cwd=self.root)
        self.assertEqual((rc, err), (0, ""))
        rules = json.loads(text)
        self.assertEqual(lint("--json", "--list-rules"), (rc, text, err))
        self.assertEqual([r["rule"] for r in rules], sorted({r["rule"] for r in rules}))
        self.assertEqual([r["rule"] for r in rules if r["category"] == "compiler"],
                         ["constant-comparison", "goose-error", "goose-warning", "redundant-cast",
                          "redundant-reference"])
        rc, table, err = lint("--list-rules")
        self.assertEqual((rc, err), (0, ""))
        self.assertEqual([line.split() for line in table.splitlines()],
                         [[r["rule"], r["severity"], r["category"]] for r in rules])
        for r in rules:
            with self.subTest(rule=r["rule"]):
                # Lookup must not need the checkout or a working compiler.
                rc, text, err = lint("--explain", r["rule"], "--json", cwd=self.root)
                self.assertEqual((rc, err), (0, ""))
                self.assertEqual(json.loads(text), r)
                self.assertTrue(r["description"])
                self.assertEqual(r["enabledByDefault"], r["severity"] != "advice")
                self.assertEqual(r["canFix"], "suggestion" in r)
                self.assertEqual(r["canFix"], "costGuard" in r)
                if r["canFix"]:
                    rc, detail, err = lint("--explain", r["rule"], cwd=self.root)
                    self.assertEqual((rc, err), (0, ""))
                    self.assertTrue(r["costGuard"].strip())
                    self.assertIn(r["costGuard"], detail)
                    self.assertIn("--explain-skipped", detail)
                    self.assertIn("verify-gain", detail)
        costs = {r["rule"]: r["costGuard"] for r in rules if r["canFix"]}
        self.assertIn("25 bytes", costs["duplicate-hash"])
        self.assertIn("seven words", costs["bounded-append"])
        self.assertIn("four hits", costs["remove-loop"])
        for name, phrase in [("goose-error", "front end"), ("guarded-pop", "--diff"),
                             ("loop-membership", "--advice")]:
            rc, text, err = lint("--explain", name)
            self.assertEqual((rc, err), (0, ""))
            self.assertIn(name, text)
            self.assertIn(phrase, text)
        for args in [("--explain",), ("--explain", "--json"), ("--explain", "no-such-rule"),
                     ("--explain", ""), ("--list-rules", CLEAN), ("--advice", "--list-rules"),
                     ("--list-rules", "--explain", "shift-left"), ("--list-rules", "--diff")]:
            rc, text, err = lint(*args)
            self.assertEqual((rc, text), (2, ""))
            self.assertTrue(err)

    def test_diagnostics_only(self):
        for path, status in [(CLEAN, 0), (WARNINGS, 1),
                             (ROOT / 'tests/performance/bounded.goose', 1),
                             (ROOT / 'tests/performance/costs.goose', 1)]:
            for opts in ([], ['--advice']):
                with self.subTest(path=path.name, opts=opts):
                    rc, out, err = lint('--json', *opts, path)
                    self.assertEqual((rc, err), (status, ''))
                    expected = [{k: v for k, v in row.items() if k != 'fix'} for row in json.loads(out)]
                    rc, out, err = lint('--no-fixes', '--json', *opts, path)
                    self.assertEqual((rc, err, json.loads(out)), (status, '', expected))
                    rc, out, err = lint('--no-fixes', *opts, path)
                    self.assertEqual((rc, err), (status, ''))
                    self.assertNotIn('replace with:', out)
                    for row in expected:
                        self.assertIn(row['message'], out)
        self.main.write_text('fn main(){missing();}')
        self.assertEqual(lint('--no-fixes', '--json', self.main), lint('--json', self.main))
        self.main.write_text('const B=embed_file("main.goose");fn main(){var x:u8[>..] = [];'
                             'x.resize(0); print(B.len);}')
        self.assertEqual(lint('--no-fixes', '--json', self.main), (0, '[]\n', ''))
        self.assertEqual(lint('--no-fixes', '--performance-only', WARNINGS), (0, '', ''))
        for opts in (['--diff', '--no-fixes'], ['--no-fixes', '--diff']):
            rc, patch, err = lint(*opts, CLEAN)
            self.assertEqual((rc, patch), (2, ''))
            self.assertIn('--diff cannot be combined with --no-fixes', err)

    def compare_sarif(self, entry, *args, cwd=ROOT):
        from urllib.parse import quote

        def region(at):
            converted = {}
            for side, pos in at.items():
                line, byte = pos['line'], pos['character']
                converted[side + 'Line'] = line + 1
                prefix = lines[line][:byte].decode()
                converted[side + 'Column'] = 1 + len(prefix.encode('utf-16-le')) // 2
            return converted

        code, raw, err = lint('--json', *args, entry, cwd=cwd)
        self.assertEqual(err, '')
        rows = json.loads(raw)
        status, out, err = lint('--sarif', *args, entry, cwd=cwd)
        self.assertEqual((status, err), (code, ''))
        doc = json.loads(out)
        self.assertEqual(doc['version'], '2.1.0')
        run, = doc['runs']
        self.assertEqual(run['columnKind'], 'utf16CodeUnits')
        self.assertEqual(len(run['results']), len(rows))
        for result, row in zip(run['results'], rows):
            path = Path(row['path'])
            lines = path.read_bytes().split(b'\n')
            uri = quote(path.relative_to(cwd).as_posix()) if cwd in path.parents else path.as_uri()
            artifact = {'uri': uri}
            self.assertEqual(result['ruleId'], row['rule'])
            self.assertEqual(result['level'], 'note' if row['severity'] == 'advice' else row['severity'])
            self.assertEqual(result['message'], {'text': row['message']})
            self.assertEqual(result['locations'], [{'physicalLocation': {
                'artifactLocation': artifact, 'region': region(row['range'])}}])
            self.assertEqual('relatedLocations' in result, 'evidence' in row)
            if 'evidence' in row:
                proof = row['evidence'].copy()
                self.assertEqual(result['relatedLocations'], [{'id': 1, 'message': {'text': proof['fact']},
                                 'physicalLocation': {'artifactLocation': artifact,
                                                      'region': region(proof.pop('range'))}}])
                self.assertEqual(result['properties']['evidence'], proof)
            self.assertEqual('fixes' in result, 'fix' in row)
            if 'fix' in row:
                fix, = result['fixes']
                self.assertEqual(fix['artifactChanges'], [{'artifactLocation': artifact, 'replacements': [{
                    'deletedRegion': region(row['fix']['range']),
                    'insertedContent': {'text': row['fix']['newText']}}]}])
        return code, run

    def test_sarif_all_rules(self):
        rc, run = self.compare_sarif(CLEAN)
        self.assertEqual((rc, run['results']), (0, []))
        driver = run['tool']['driver']
        self.assertEqual(driver['name'], 'goose-tools')
        catalogue = json.loads(lint('--json', '--list-rules')[1])
        self.assertEqual([r['id'] for r in driver['rules']], [r['rule'] for r in catalogue])
        for r, source in zip(driver['rules'], catalogue):
            self.assertEqual(r['shortDescription']['text'], source['description'])
            self.assertEqual(r['properties']['tags'], [source['category']])
            self.assertEqual(r['defaultConfiguration']['level'],
                             'note' if source['severity'] == 'advice' else source['severity'])
            self.assertEqual(r.get('help', {}).get('text'), source.get('suggestion'))
        seen, fixed = set(), set()
        for path in sorted((ROOT / 'tests/performance').glob('*.goose')):
            if path.stem.endswith('controls'):
                continue
            with self.subTest(path=path):
                rc, run = self.compare_sarif(path, '--advice', '--performance-only')
                self.assertIn(rc, (0, 1))
                for result in run['results']:
                    seen.add(result['ruleId'])
                    if 'fixes' in result:
                        fixed.add(result['ruleId'])
        self.assertEqual(seen, {r['rule'] for r in catalogue if r['category'] == 'performance'})
        self.assertEqual(fixed, {r['rule'] for r in catalogue if r['canFix']})

    def test_sarif_paths_and_status(self):
        source = self.root / '🪿 #% ?.goose'
        source.write_bytes(('import std;\r\nfn main(){print("µ🪿"); var a:u8[>..] = []; '
                            'a.resize(0); print(a.len);}\r\n').encode())
        self.assertEqual(self.compare_sarif(source, cwd=self.root)[0], 1)
        self.assertEqual(self.compare_sarif(source, '--no-fixes')[0], 1)
        self.assertEqual(self.compare_sarif(WARNINGS, cwd=self.root)[0], 1)
        self.assertEqual(lint('--sarif', source), lint('--sarif', source))
        self.main.write_text('fn main(){print("é🪿",missing);}')
        self.assertEqual(self.compare_sarif(self.main, '--performance-only')[0], 2)
        for args in [('--json', CLEAN), ('--diff', CLEAN), ('--list-rules',), ('--explain', 'shift-left')]:
            code, out, err = lint('--sarif', *args)
            self.assertEqual((code, out), (2, ''))
            self.assertTrue(err)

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
