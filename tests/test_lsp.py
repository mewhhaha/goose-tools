"""The language server, asked over its protocol as an editor would."""
import tempfile
import unittest
from pathlib import Path

from client import Client
from test_format import fmt

GEO = """namespace geo;
import lib.base;
// A point.
struct Vec { x: i64, y: i64 = 2 }
// Adds.
fn add(a: Vec&, k: i64) -> i64 { return a.x + helper(a.y) + k; }
fn twice<T>(v: T) -> T { let w = v + v; return w; }
"""
BASE = "fn helper(n: i64) -> i64 { return n; }\n"
MAIN = """import std;
import lib.geo;
enum Shape { circle { r: i64 }, empty }
fn main() {
    var v = geo::Vec { x: 1 };
    var list: geo::Vec[>..] = [];
    list.push(v);
    for item, i in list { print(item.y + i); }
    print(geo::twice(v.x), geo::add(v, v.y), v.add(3));
    let s: Shape = Shape.circle { r: 3 };
    match s { circle c => print(c.r), empty => print(0) }
}
"""


class Server(unittest.TestCase):
    options = {}

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name).resolve()
        (self.root / "lib").mkdir()
        self.main, self.geo, self.base = self.root / "main.goose", self.root / "lib/geo.goose", self.root / "lib/base.goose"
        for path, text in [(self.main, MAIN), (self.geo, GEO), (self.base, BASE)]:
            path.write_text(text)
        self.client = Client(self.root, **self.options)
        self.addCleanup(self.stop)

    def stop(self):
        self.assertEqual(self.client.close(), 0)

    def hover(self, *place, **more):
        answer = self.client.at("hover", *place, **more)
        return answer and answer["contents"]["value"]

    def labels(self, *place, **more):
        answer = self.client.at("completion", *place, **more)
        return [i["label"] for i in answer["items"]] if answer else None

    def spots(self, locations):
        return sorted((l["uri"].rsplit("/", 1)[1], l["range"]["start"]["line"], l["range"]["start"]["character"]) for l in locations)

    def test_diagnostics_follow_edits(self):
        c = self.client
        c.open(self.main)
        self.assertEqual(c.diagnostics["main.goose"], [])
        c.edit(self.main, MAIN.replace("x: 1", "x: true"))
        c.settle()
        found = c.diagnostics["main.goose"]
        self.assertEqual([(d["severity"], d["range"]["start"]["line"]) for d in found], [(1, 4)])
        c.edit(self.main, MAIN)
        c.settle()
        self.assertEqual(c.diagnostics["main.goose"], [])

    def test_unsaved_module_and_close(self):
        c = self.client
        c.open(self.main)
        c.open(self.base, "fn renamed(n: i64) -> i64 { return n; }\n")
        self.assertTrue(c.diagnostics["geo.goose"])
        c.tell("textDocument/didClose", {"textDocument": {"uri": c.uri(self.base)}})
        c.settle()
        self.assertEqual(c.diagnostics["geo.goose"], [])

    def test_module_is_checked_under_its_program(self):
        # `import lib.base;` in lib/geo.goose is looked up from main's folder.
        self.client.open(self.geo)
        self.assertEqual(self.client.diagnostics["geo.goose"], [])

    def test_quick_edits_are_checked_once(self):
        c = self.client
        c.open(self.main)
        before = c.published
        for i in range(50):
            c.edit(self.main, MAIN + f"// {i}\n")
        while (message := c.read(timeout=1)) is not None:
            c.take(message)
        self.assertGreater(c.published, before)
        self.assertLess(c.published - before, 50)

    def test_incremental_edits(self):
        c = self.client
        c.open(self.main)
        def at(line, a, b, text):
            return {"range": {"start": {"line": line, "character": a}, "end": {"line": line, "character": b}}, "text": text}
        c.tell("textDocument/didChange", {"textDocument": {"uri": c.uri(self.main), "version": 2},
                                          "contentChanges": [at(4, 8, 9, "vector"), at(4, 8, 14, "v"), at(11, 1, 1, "\nfn late() {}")]})
        c.settle()
        names = [s["name"] for s in c.ask("textDocument/documentSymbol", c.place(self.main, 0, 0))]
        self.assertEqual(names, ["Shape", "main", "late"])
        self.assertEqual([d for d in c.diagnostics["main.goose"] if d["severity"] == 1], [])

    def test_hover(self):
        self.client.open(self.main)
        for mark, inside, want in [("v =", 0, "var v: geo::Vec"), ("twice", 0, "fn twice<T>(v: T) -> T"),
                                   ("Vec {", 0, "A point."), ("add(3", 0, "Adds."), ("item.y", 5, "Vec.y: i64"),
                                   ("c.r", 2, "Shape.circle.r: i64"), ("push", 0, "builtin push")]:
            with self.subTest(mark):
                self.assertIn(want, self.hover(self.main, mark, inside=inside))
        self.assertIsNone(self.hover(self.main, "= geo"))

    def test_uncalled_generic(self):
        # The checker has no types here; the names still resolve.
        c = self.client
        c.open(self.main, MAIN.replace("geo::twice(v.x), ", ""))
        c.open(self.geo)
        target = c.at("definition", self.geo, "w;")
        self.assertEqual(self.spots([target]), [("geo.goose", 6, 29)])

    def test_definition(self):
        c = self.client
        c.open(self.main)
        self.assertEqual(self.spots([c.at("definition", self.main, "add(3")]), [("geo.goose", 5, 3)])
        self.assertEqual(self.spots([c.at("definition", self.main, "lib.geo")]), [("geo.goose", 0, 0)])
        self.assertTrue(c.at("definition", self.main, "std")["uri"].endswith("/std.goose"))
        self.assertIsNone(c.at("definition", self.main, "print"))

    def test_definition_while_broken(self):
        c = self.client
        c.open(self.main)
        c.edit(self.main, MAIN.replace("    list.push", "    let q = (\n    list.push"))
        self.assertEqual(self.spots([c.at("definition", self.main, "add(3")]), [("geo.goose", 5, 3)])

    def test_references_and_rename(self):
        c = self.client
        c.open(self.main)
        found = c.at("references", self.main, "v.y", inside=2, context={"includeDeclaration": True})
        self.assertEqual(self.spots(found), [("geo.goose", 3, 21), ("geo.goose", 5, 55), ("main.goose", 7, 37), ("main.goose", 8, 41)])
        changes = c.at("rename", self.main, "v.y", inside=2, newName="height")["changes"]
        for uri, edits in changes.items():
            path = Path(uri.removeprefix("file://"))
            lines = path.read_text().split("\n")
            for e in sorted(edits, key=lambda e: -e["range"]["start"]["character"]):
                n, a, b = e["range"]["start"]["line"], e["range"]["start"]["character"], e["range"]["end"]["character"]
                self.assertEqual(lines[n][a:b], "y")
                lines[n] = lines[n][:a] + e["newText"] + lines[n][b:]
            path.write_text("\n".join(lines))
        again = Client(self.root)
        again.open(self.main)
        self.assertEqual(again.diagnostics["main.goose"], [])
        again.close()

    def test_rename_refuses(self):
        c = self.client
        c.open(self.main)
        def refusal(mark, name):
            return c.ask("textDocument/rename", {**c.find(self.main, mark), "newName": name}, error=True)["message"]
        self.assertIn("not a name", refusal("v =", "let"))
        self.assertIn("nothing to rename", refusal("print", "x"))
        c.edit(self.main, MAIN.replace("x: 1", "x: true"))
        self.assertIn("has errors", refusal("v =", "w"))

    def test_completion_with_import(self):
        c = self.client
        c.open(self.main)
        c.edit(self.main, MAIN.replace("    match", "    arg_c\n    match"))
        item = next(i for i in c.at("completion", self.main, "arg_c", inside=5)["items"] if i["label"] == "arg_count")
        edit, = item["additionalTextEdits"]
        self.assertEqual((edit["range"]["start"], edit["newText"]), ({"line": 2, "character": 0}, "import os;\n"))

    def test_lifetime_errors(self):
        c = self.client
        bad = "fn bad() -> i64& { var x = 1; return x; }\nfn main() { print(bad()); }\n"
        c.open(self.main, bad)
        found = c.diagnostics["main.goose"]
        self.assertEqual([d["range"]["start"]["line"] for d in found], [0])
        self.assertIn("returned reference", found[0]["message"])
        # It stays, and moves with the text, until the next check of lifetimes.
        c.edit(self.main, "\n\n" + bad)
        before = c.published
        while c.published == before:
            c.take(c.read())
        self.assertEqual([d["range"]["start"]["line"] for d in c.diagnostics["main.goose"]], [2])
        c.edit(self.main, bad.replace("i64&", "i64"))
        c.settle()
        self.assertEqual(c.diagnostics["main.goose"], [])

    LIFETIME = "fn main() { print(bad()); }\nfn bad() -> i64& { var x = 1; return x; }\n"

    def test_lifetimes_after_closing(self):
        c = self.client
        self.base.write_text("fn helper(n: i64) -> i64& { var x = n; return x; }\n")
        c.open(self.main)
        self.assertTrue(c.diagnostics["base.goose"])
        c.open(self.base, BASE)
        self.assertEqual(c.diagnostics["base.goose"], [])
        c.tell("textDocument/didClose", {"textDocument": {"uri": c.uri(self.base)}})
        c.settle()
        self.assertTrue(c.diagnostics["base.goose"])

    def test_lifetimes_of_two_programs(self):
        c = self.client
        other = self.root / "other.goose"
        c.open(other, self.LIFETIME)
        c.open(self.main)
        for _ in range(2):
            c.at("hover", other, "bad()")
            c.settle()
            self.assertEqual(len(c.diagnostics["other.goose"]), 1)
            c.at("hover", self.main, "geo::twice")
            c.settle()
            self.assertEqual(len(c.diagnostics["other.goose"]), 1)

    def test_highlights_right_after_an_edit(self):
        c = self.client
        c.open(self.main)
        c.edit(self.main, "\n" + MAIN)
        found = c.at("documentHighlight", self.main, "item.y")
        self.assertEqual([h["range"]["start"] for h in found], [{"line": 8, "character": 8}, {"line": 8, "character": 32}])

    def test_choice_follows_edits(self):
        c = self.client
        (self.root / "aaa.goose").write_text("import lib.geo;\nimport lib.base;\nfn main() {}\n")
        (self.root / "bbb.goose").write_text("import lib.geo;\nimport lib.base;\nfn main() {}\n")
        self.main.unlink()
        c.open(self.geo)
        c.open(self.root / "aaa.goose")
        c.edit(self.root / "aaa.goose", "import lib.geo;\nimport lib.base;\nfn main() { gone(); }\n")
        c.settle()
        c.open(self.base)
        # Were it checked under aaa.goose, the error would be in the way.
        renamed = c.at("rename", self.base, "helper", newName="aid")
        self.assertEqual(len(renamed["changes"]), 2)

    def test_the_program_that_checks_is_chosen(self):
        # aaa.goose comes first, but no longer checks.
        (self.root / "main.goose").unlink()
        (self.root / "aaa.goose").write_text("import lib.geo;\nfn main() { gone(); }\n")
        (self.root / "bbb.goose").write_text(MAIN.replace("v.add(3)", "v.add(true)").replace("true", "3"))
        self.client.open(self.geo)
        self.assertEqual(set(self.client.diagnostics), {"geo.goose"})
        found = self.client.at("references", self.geo, "twice", context={"includeDeclaration": False})
        self.assertEqual([l["uri"].rsplit("/", 1)[1] for l in found], ["bbb.goose"])

    def colours(self, path, data):
        """The words of a file with what each is, from the five numbers a word."""
        legend = self.client.info["capabilities"]["semanticTokensProvider"]["legend"]
        lines = self.client.texts[path].split("\n")
        words, line, column = [], 0, 0
        for i in range(0, len(data), 5):
            down, right, length, kind, marks = data[i:i + 5]
            line, column = line + down, right if down else column + right
            marks = [m for k, m in enumerate(legend["tokenModifiers"]) if marks & 1 << k]
            words.append((lines[line].encode()[column:column + length].decode(), legend["tokenTypes"][kind], *marks))
        return words

    def test_semantic_tokens(self):
        c = self.client
        c.open(self.main)
        document = c.place(self.main, 0, 0)
        first = c.ask("textDocument/semanticTokens/full", document)
        words = self.colours(self.main, first["data"])
        for want in [("geo", "namespace"), ("Vec", "struct"), ("circle", "enumMember", "declaration"), ("x", "property"),
                     ("push", "function", "defaultLibrary"), ("s", "variable", "declaration", "readonly"), ("match", "keyword"), ("3", "number")]:
            self.assertIn(want, words)
        c.edit(self.main, "/* two\nlines */\n" + MAIN.replace("x: 1", "x: 12345"))
        data = list(first["data"])

        def apply_delta(previous):
            change = c.ask("textDocument/semanticTokens/full/delta", {**document, "previousResultId": previous})
            for e in change["edits"]:
                data[e["start"]:e["start"] + e["deleteCount"]] = e["data"]
            return change["resultId"]

        early = apply_delta(first["resultId"])
        words = self.colours(self.main, data)
        self.assertEqual(words[:3], [("/* two", "comment"), ("lines */", "comment"), ("import", "keyword")])
        self.assertIn(("12345", "number"), words)
        # A check may finish between requests. Apply the server's refresh
        # before comparing incremental and full results for the checked text.
        c.settle()
        apply_delta(early)
        self.assertIn(("circle", "enumMember", "declaration"), self.colours(self.main, data))
        self.assertEqual(data, c.ask("textDocument/semanticTokens/full", document)["data"])

    def test_inlay_hints(self):
        c = self.client
        text = "import std;\nfn area(width: i64, high: i64) -> i64 { return width * high; }\n" \
               "fn main() { let a = area(2, 3); let b = 1; let c: i64 = a; print(a + b + c); }\n"
        c.open(self.main, text)
        found = c.ask("textDocument/inlayHint", {**c.place(self.main, 0, 0), "range": {
            "start": {"line": 0, "character": 0}, "end": {"line": 9, "character": 0}}})
        self.assertEqual([(h["position"]["character"], h["label"]) for h in found], [(17, ": i64"), (25, "width:"), (28, "high:")])

    def test_calls_and_types(self):
        c = self.client
        c.open(self.main)
        item, = c.at("prepareCallHierarchy", self.main, "add(3")
        self.assertEqual(item["name"], "add")
        caller, = c.ask("callHierarchy/incomingCalls", {"item": item})
        self.assertEqual((caller["from"]["name"], len(caller["fromRanges"])), ("main", 2))
        called, = c.ask("callHierarchy/outgoingCalls", {"item": item})
        self.assertEqual((called["to"]["name"], called["to"]["uri"].rsplit("/", 1)[1]), ("helper", "base.goose"))
        self.assertEqual(self.spots([c.at("typeDefinition", self.main, "item.y")]), [("geo.goose", 3, 7)])

    def test_calls_of_an_inner_function(self):
        c = self.client
        text = "fn leaf() -> i64 { return 1; }\nfn main() {\n    fn inner() -> i64 { return leaf(); }\n    print(inner());\n}\n"
        c.open(self.main, text)
        item, = c.at("prepareCallHierarchy", self.main, "inner())")
        self.assertEqual((item["name"], item["selectionRange"]["start"]), ("inner", {"line": 2, "character": 7}))
        self.assertEqual([x["from"]["name"] for x in c.ask("callHierarchy/incomingCalls", {"item": item})], ["main"])
        self.assertEqual([x["to"]["name"] for x in c.ask("callHierarchy/outgoingCalls", {"item": item})], ["leaf"])
        leaf, = c.at("prepareCallHierarchy", self.main, "leaf")
        self.assertEqual([x["from"]["name"] for x in c.ask("callHierarchy/incomingCalls", {"item": leaf})], ["inner"])

    def test_calls_across_programs(self):
        c = self.client
        one, two = self.root / "one.goose", self.root / "two.goose"
        shared = self.root / "shared.goose"
        shared.write_text("fn work() -> i64 { return 1; }\n")
        for path, name in [(one, "first"), (two, "second")]:
            path.write_text(f"import shared;\nfn {name}() -> i64 {{ return work(); }}\nfn main() {{ print({name}()); }}\n")
        two.write_text(two.read_text() + "fn wrong() { gone(); }\n")
        c.open(one)
        item, = c.at("prepareCallHierarchy", one, "work")
        callers = {x["from"]["name"]: x["from"] for x in c.ask("callHierarchy/incomingCalls", {"item": item})}
        self.assertEqual(sorted(callers), ["first", "second"])
        for name in ["second", "first", "second"]:
            self.assertEqual([x["from"]["name"] for x in c.ask("callHierarchy/incomingCalls", {"item": callers[name]})], ["main"])
            self.assertEqual([x["to"]["name"] for x in c.ask("callHierarchy/outgoingCalls", {"item": callers[name]})], ["work"])
        self.assertFalse(c.diagnostics.get("two.goose"))
        # The other program is read again after a change on the disk.
        two.write_text(two.read_text().replace("print(second())", "print(1)"))
        self.assertEqual(c.ask("callHierarchy/incomingCalls", {"item": callers["second"]}), [])

    def test_library_uses_across_programs(self):
        c = self.client
        for name in ["one", "two"]:
            (self.root / f"{name}.goose").write_text("import os;\nfn main() { print(arg_count()); }\n")
        c.open(self.root / "one.goose")
        found = c.at("references", self.root / "one.goose", "arg_count", context={"includeDeclaration": False})
        self.assertEqual([f for f, _, _ in self.spots(found) if f != "os.goose"], ["one.goose", "two.goose"])

    def test_refresh_after_a_question_checks(self):
        c = self.client
        c.open(self.main)
        c.refreshed.clear()
        document = {"textDocument": {"uri": c.uri(self.main)}}
        c.edit(self.main, "\n" + MAIN)
        c.ask("textDocument/semanticTokens/full", document)
        self.hover(self.main, "item.y")
        c.settle()
        if c.configuration:
            self.assertEqual(c.refreshed, ["workspace/semanticTokens/refresh", "workspace/inlayHint/refresh"])

    def fixed(self, text, mark, title, **context):
        """The text after the quick fix called `title` at `mark`."""
        c = self.client
        if self.main in c.texts:
            c.edit(self.main, text)
        else:
            c.open(self.main, text)
        place = c.find(self.main, mark)
        actions = c.ask("textDocument/codeAction", {**place, "range": {"start": place["position"], "end": place["position"]},
                                                    "context": {"diagnostics": [], **context}})
        action = next((a for a in actions if a["title"] == title), None)
        self.assertIsNotNone(action, [a["title"] for a in actions])
        lines = text.split("\n")
        for e in reversed(action["edit"]["changes"][c.uri(self.main)]):
            a, b = e["range"]["start"], e["range"]["end"]
            head, tail = lines[a["line"]][:a["character"]], lines[b["line"]][b["character"]:]
            lines[a["line"]:b["line"] + 1] = (head + e["newText"] + tail).split("\n")
        return "\n".join(lines)

    def test_quick_fixes(self):
        def body(text):
            return "fn main() {\n    " + text + "\n}\n"
        cast = "Remove the redundant cast"
        for before, mark, title, after in [
            ("let n: u8 = 1; let m: i64 = (n as i64); print(m);", "as", cast, "let n: u8 = 1; let m: i64 = n; print(m);"),
            ("let n: u8 = 1; let m: i64 = n as i64; print(m);", "as", cast, "let n: u8 = 1; let m: i64 = n; print(m);"),
            ("let n = 1; n = 2; print(n);", "n = 2", "Declare `n` with var", "var n = 1; n = 2; print(n);"),
            ("let count = 1; print(coutn);", "coutn", "Change to `count`", "let count = 1; print(count);"),
            ("match 3 { 1 => print(1) }", "match", "Add the missing arm", "match 3 { 1 => print(1), _ => {} }"),
            ("match 3 { 1 => return }", "match", "Add the missing arm", "match 3 { 1 => { return; }, _ => {} }"),
            ("match 3 {\n        1 => return\n    }", "match", "Add the missing arm", "match 3 {\n        1 => { return; },\n        _ => {},\n    }"),
        ]:
            with self.subTest(before):
                self.assertEqual(self.fixed(body(before), mark, title), body(after))
        enum = "enum Shape { round, square, flat }\n"
        self.assertEqual(self.fixed(enum + body("let s = Shape.flat;\n    match s {\n        flat => print(1)\n    }"), "match", "Add the missing arms"),
                         enum + body("let s = Shape.flat;\n    match s {\n        flat => print(1),\n        round => {},\n        square => {},\n    }"))
        self.assertEqual(self.fixed(body("match 3 { 1 => print(\n        1) }"), "match", "Add the missing arm"),
                         body("match 3 { 1 => print(\n        1),\n        _ => {},\n    }"))

    def test_missing_imports(self):
        self.assertEqual(self.fixed("fn main() { print(arg_count()); }\n", "arg_count", "Import os"),
                         "import os;\nfn main() { print(arg_count()); }\n")
        self.assertEqual(self.fixed("import std;\nfn main() { print(twice(1)); }\n", "twice", "Import lib.geo"),
                         "import std;\nimport lib.geo;\nfn main() { print(geo::twice(1)); }\n")
        self.assertEqual(self.fixed("import lib.geo;\nfn main() { print(twice(1)); }\n", "twice", "Change to `geo::twice`"),
                         "import lib.geo;\nfn main() { print(geo::twice(1)); }\n")

    def test_casts_of_a_file(self):
        # One a statement: without both casts the bytes would be added as bytes.
        text = "fn f(a: u8, b: u8) -> i64 { let x: i64 = a as i64; let y: i64 = b as i64; return (a as i64) + (b as i64) + x + y; }\n" \
               "fn main() { print(f(1, 2)); }\n"
        self.assertEqual(self.fixed(text, "fn f", "Remove the redundant casts in this file", only=["source.fixAll"]),
                         text.replace("= a as i64", "= a").replace("= b as i64", "= b").replace("+ (b as i64)", "+ b"))

    def test_broken_code(self):
        # Each of these ended the server.
        c = self.client
        c.open(self.main)
        for text in ["fn main() { for i in &nope {} }\n", "fn main() { &nope = 1; }\n",
                     'import std from "";\nimport tools from "./a\\0b";\nfn main() {}\n', "root struct A { a: i64[>..] = [].", "match"]:
            with self.subTest(text):
                c.edit(self.main, text)
                c.settle()
                self.assertTrue(c.diagnostics["main.goose"])
                c.at("completion", self.main, text[-1:], inside=1)

    def test_completion(self):
        c = self.client
        c.open(self.main)
        c.edit(self.main, MAIN.replace("    match", "    v.\n    match"))
        members = self.labels(self.main, "    v.\n", inside=6)
        self.assertEqual(members[:2], ["x", "y"])
        self.assertIn("add", members)
        c.edit(self.main, MAIN.replace("    match", "    list[0].\n    match"))
        self.assertEqual(self.labels(self.main, "list[0].", inside=8)[:2], ["x", "y"])
        c.edit(self.main, MAIN.replace("    match", "    geo::\n    match"))
        self.assertEqual(sorted(self.labels(self.main, "geo::\n", inside=5)), ["Vec", "add", "twice"])
        c.edit(self.main, MAIN.replace("    match", "    li\n    match"))
        self.assertEqual(self.labels(self.main, "    li\n", inside=6)[0], "list")
        c.edit(self.main, MAIN + "// v.")
        self.assertIsNone(self.labels(self.main, "// v.", inside=5))

    def test_signature_help(self):
        c = self.client
        c.open(self.main)
        c.edit(self.main, MAIN.replace("    match", "    geo::add(v, \n    match"))
        answer = c.at("signatureHelp", self.main, "geo::add(v, \n", inside=12)
        self.assertEqual([s["label"] for s in answer["signatures"]], ["fn add(a: Vec&, k: i64) -> i64"])
        self.assertEqual(answer["activeParameter"], 1)

    def test_formatting_protects_source_observations(self):
        c = self.client
        c.open(self.main, 'fn main(){print(src_line());}')
        for method in ('formatting', 'rangeFormatting'):
            params = c.place(self.main, 0, 0)
            params['range'] = {'start': {'line': 0, 'character': 0},
                               'end': {'line': 0, 'character': 8}}
            failure = c.ask('textDocument/' + method, params, error=True)
            self.assertIn('line 1', failure['message'])
            self.assertIn('src_line()', failure['message'])
        c.edit(self.main, 'fn main(){print("src_line()");}')
        self.assertTrue(c.ask('textDocument/formatting', c.place(self.main, 0, 0)))

    def test_formatting(self):
        c = self.client
        messy = "fn a(){print(1,2,3);}\n\n\nfn b(){\nlet x=1;\n  let y = 2;\n}\n"
        c.open(self.base, messy)
        def apply(edits):
            lines = messy.splitlines(True)
            for e in reversed(edits):
                start, end = e["range"]["start"], e["range"]["end"]
                self.assertEqual((start["character"], end["character"]), (0, 0))
                lines[start["line"]:end["line"]] = [e["newText"]]
            return "".join(lines)
        whole = apply(c.ask("textDocument/formatting", c.place(self.base, 0, 0)))
        self.assertEqual(fmt(stdin=messy), (0, whole, ""))
        self.assertIn("fn a() {\n    print(1, 2, 3);\n}\n", whole)
        self.assertIn("    let x = 1;\n    let y = 2;\n", whole)
        part = c.ask("textDocument/rangeFormatting", {**c.place(self.base, 0, 0), "range": {
            "start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 5}}})
        self.assertIn("fn a() {\n    print(1, 2, 3);\n}\n", apply(part))
        self.assertIn("let x=1;", apply(part))

    def test_format_range_after_repeated_lines(self):
        # The old heuristic searched 200 lines for a resynchronization
        # point, so one collapsed function could absorb the rest of a file.
        c = self.client
        messy = "fn f(){\r\n" + 'print("🪿",1,2,3,);\r\n'*225 + "}\r\n"
        c.open(self.base, messy)
        params = c.place(self.base, 0, 0)
        edits = c.ask("textDocument/rangeFormatting", {**params, "range": {
            "start": {"line": 202, "character": 0}, "end": {"line": 203, "character": 0}}})
        item, = edits
        self.assertEqual(item["range"], {"start": {"line": 202, "character": 0},
                                        "end": {"line": 203, "character": 0}})
        self.assertEqual(item["newText"], '    print(\n        "🪿",\n        1,\n        2,\n        3,\n    );\n')
        lines = messy.splitlines(True)
        for edit in reversed(c.ask("textDocument/formatting", params)):
            r = edit["range"]
            lines[r["start"]["line"]:r["end"]["line"]] = [edit["newText"]]
        self.assertEqual(fmt(stdin=messy), (0, "".join(lines), ""))

    def test_folding(self):
        self.client.open(self.main)
        folds = self.client.ask("textDocument/foldingRange", self.client.place(self.main, 0, 0))
        self.assertIn({"startLine": 3, "endLine": 10}, folds)

    def test_protocol_errors(self):
        c = self.client
        self.assertEqual(c.ask("textDocument/nonsense", {}, error=True)["code"], -32601)
        self.assertEqual(c.ask("textDocument/hover", c.place(self.main, 0, 0), error=True)["code"], -32602)
        c.process.stdin.write(b"Content-Length: 5\r\n\r\n{nope")
        c.process.stdin.flush()
        self.assertEqual(c.read()["error"]["code"], -32700)


class Utf16WithoutConfiguration(Server):
    """The same, for a client with neither UTF-8 columns nor configuration."""
    options = {"encoding": "utf-16", "configuration": False}
    test_quick_edits_are_checked_once = None

    def test_columns(self):
        c = self.client
        c.open(self.base, 'fn f() -> i64 { let s = "é𝄞"; return s.len; }\n')
        self.assertEqual(c.info["capabilities"]["positionEncoding"], "utf-16")
        found = c.ask("textDocument/documentHighlight", c.place(self.base, 0, 38))
        self.assertEqual([h["range"]["start"]["character"] for h in found], [20, 38])


if __name__ == "__main__":
    unittest.main()
