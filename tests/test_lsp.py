"""The language server, asked over its protocol as an editor would."""
import tempfile
import unittest
from pathlib import Path

from client import Client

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

    def test_formatting(self):
        c = self.client
        messy = "fn a(){}\n\n\nfn b(){\nlet x=1;\n  let y = 2;\n}\n"
        c.open(self.base, messy)
        def apply(edits):
            lines = messy.splitlines(True)
            for e in reversed(edits):
                start, end = e["range"]["start"], e["range"]["end"]
                self.assertEqual((start["character"], end["character"]), (0, 0))
                lines[start["line"]:end["line"]] = [e["newText"]]
            return "".join(lines)
        whole = apply(c.ask("textDocument/formatting", c.place(self.base, 0, 0)))
        self.assertIn("fn a() {}\n", whole)
        self.assertIn("    let x = 1;\n    let y = 2;\n", whole)
        part = c.ask("textDocument/rangeFormatting", {**c.place(self.base, 0, 0), "range": {
            "start": {"line": 0, "character": 0}, "end": {"line": 0, "character": 5}}})
        self.assertIn("fn a() {}\n", apply(part))
        self.assertIn("let x=1;", apply(part))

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
