"""Exercise the installed entry point, with no editor or lint options."""
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_format import TOOL, fmt


class Opinionated(unittest.TestCase):
    def render(self, src):
        code, text, err = fmt(stdin=src)
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(fmt("-", stdin=text), (0, text, ""))
        return text

    def test_signatures_calls_literals_blocks(self):
        src = ("struct Item{x:i64,y:i64,z:i64}\n"
               "fn run(a:i64,b:i64,c:i64){let xs=[1,2,3];if a>b{print(a,b,c);}else{print(0);}}")
        self.assertEqual(self.render(src), """struct Item {
    x: i64,
    y: i64,
    z: i64
}

fn run(a: i64, b: i64, c: i64) {
    let xs = [1, 2, 3];
    if a > b { print(a, b, c); } else { print(0); }
}
""")

    def test_width_boundary_and_grouping(self):
        # Four spaces, f(, the argument and ). Width excludes the semicolon.
        for n in (93, 94):
            out = self.render("fn f(){f(" + "x"*n + ");}")
            self.assertEqual("    f(\n" in out, n == 94)
        out = self.render("fn f(){let x=(1+g(" + "x"*91 + ",2));}")
        self.assertIn("let x = (1 + g(\n", out)
        self.assertIn("\n    ));", out)

    def test_nested_and_trailing(self):
        out = self.render("fn f(){a(1,2,);b(g(1,2,3,4,),2);let y=[0;8];}")
        self.assertIn("    a(\n        1,\n        2,\n    );\n", out)
        self.assertIn("    b(\n        g(\n            1,\n            2,\n            3,\n            4,\n        ),\n        2\n    );", out)
        self.assertIn("    let y = [0; 8];", out)

    def test_continuations_match_and_return(self):
        out = self.render("fn f(){if a &&\nb {return;}else{}let n=match a {1=>2,_=>3};return\n42;}")
        self.assertIn("    if a &&\n        b { return; } else {}", out)
        self.assertIn("match a {\n        1 => 2,\n        _ => 3\n    };", out)
        self.assertIn("return\n        42;", out)

    def test_comments_and_literals(self):
        literal = '"""\n     /* text */ // 🪿\n     """'
        out = self.render("// doc\nfn f(){let s=" + literal + ";foo(a, // note  \nb, /* c /* d */ */ c);}")
        self.assertTrue(out.startswith("// doc\nfn f() {\n"))
        self.assertIn(literal, out)
        self.assertIn("a, // note  \n        b, /* c /* d */ */\n        c\n", out)
        self.assertEqual(self.render("// alone  "), "// alone  \n")
        self.assertEqual(self.render("\ufefffn f(){}\r\n"), "fn f() {}\n")

    def test_extensions_and_lexical_glue(self):
        src = "fn f(a:u8[:],n:u32){var xs:u8[>..]=[];let v=a[n as i64..n as i64+1];let y=n- -n;}"
        out = self.render(src)
        for part in ["u8[>..]", "a[n as i64..n as i64 + 1]", "n - -n"]:
            self.assertIn(part, out)

    def test_review_locality(self):
        for source, old, new in [
            ("struct X{a:i64,b:u8,c:i64,}", "b:", "much_longer_field:"),
            ("fn f(){let x:i64=0;let y:u8=1;let z:i64=2;}", "y:", "long_variable:"),
            ("fn f(){let code=match x {1,2=>3,4=>5,_=>6};}", "4 => 5", "4 => 50"),
            ("fn f(){let x=a&&b&&c&&d&&e;}", "b &&", "longer_condition &&"),
            ("fn f(){g(1,2,3,4);}", "2,", "200,"),
        ]:
            with self.subTest(source):
                before = self.render(source)
                self.assertEqual(before.count(old), 1)
                after = before.replace(old, new)
                self.assertEqual(self.render(after), after)
                self.assertEqual(sum(a != b for a,b in zip(before.splitlines(), after.splitlines())), 1)

    def test_add_and_remove_one_line(self):
        for src, anchor, added in [
            ("fn g(x:i64,y:i64,z:i64,){}", ") {", "    extra: i64,"),
            ("fn f(){g(x,y,z,);}", "    );", "        extra,"),
            ("struct X{a:i64,b:u8,}", "}", "    extra: i64,"),
            ("fn f(){let x=[a,b,c,];}", "    ];", "        extra,"),
            ("fn f(){let y=match x{1,2=>3,_=>0};}", "        _ =>", "        4 => 5,"),
        ]:
            with self.subTest(src):
                original = self.render(src)
                self.assertEqual(original.count(anchor), 1)
                expanded = original.replace(anchor, added+"\n"+anchor)
                self.assertEqual(self.render(expanded), expanded)
                self.assertEqual(self.render(expanded.replace(added+"\n","")), original)

    def test_host_import_group(self):
        names = [f'extern fn {n}() = "{n}";' for n in ("input", "event", "output")]
        adjacent = "\n".join(names)
        for start in ["", "import os;\n\n"]:
            expected = start + adjacent + "\n\nfn main() {}\n"
            self.assertEqual(self.render(start + " ".join(names) + "fn main(){}"), expected)
            self.assertEqual(self.render(expected.replace(names[1] + "\n", "")),
                             expected.replace(names[1] + "\n", ""))
        separate = names[0] + "\n\n" + names[1] + "\n"
        self.assertEqual(self.render(separate), separate)

    def test_grouping_and_sticky_breaks(self):
        out = self.render("fn f(){let a=match x{1,2=>3,_=>4};let b=x&&y&&z&&q&&ready;}")
        self.assertIn("1, 2 => 3,\n        _ => 4", out)
        self.assertIn("x &&\n        y &&\n        z &&\n        q &&\n        ready;", out)
        out = self.render("fn f(){g(1,2,3,4,5,6,7,8,9);}")
        shortened = out.replace("        9\n", "").replace("8,\n", "8\n")
        self.assertEqual(self.render(shortened), shortened)
        self.assertIn("return; }", self.render("fn f(){if ready{return;}}"))

    def test_logical_operators_follow_their_own_group(self):
        src = ("fn f(){if enabled && (cached || warm) && rendered && permitted && final {return;}"
               "if alpha(a,b) && beta(c,d) && gamma(e,f) && result(g,h) && done {return;}"
               "if (alpha || beta || gamma || delta || echo) && enabled {return;}}")
        out = self.render(src)
        self.assertEqual(out, """fn f() {
    if enabled &&
        (cached || warm) &&
        rendered &&
        permitted &&
        final { return; }
    if alpha(a, b) &&
        beta(c, d) &&
        gamma(e, f) &&
        result(g, h) &&
        done { return; }
    if (alpha ||
        beta ||
        gamma ||
        delta ||
        echo) && enabled { return; }
}
""")
        changed = out.replace("cached || warm", "warm || cached")
        self.assertEqual(self.render(changed), changed)
        # Commas and logical operators inside one argument mustn't
        # redistribute an unrelated short chain in the next argument.
        args = self.render("fn f(){send(a&&b&&c&&d&&e, hot&&(fast||warm), g(x,y));}")
        self.assertIn("hot && (fast || warm),", args)
        commented = self.render("fn f(){if a && /* keep */ b && c && d && e{return;}}")
        self.assertIn("/* keep */", commented)
        self.assertIn("c &&\n        d", commented)

    def test_list_thresholds_and_short_control_bodies(self):
        for count in (5, 6):
            args = ",".join("x" + str(i) + ":i64" for i in range(count))
            text = self.render(f"fn draw({args}) {{}}")
            self.assertEqual("draw(\n" in text, count == 6)
        for count in (8, 9):
            args = ",".join("x" + str(i) for i in range(count))
            text = self.render("fn f(){draw(" + args + ");}")
            self.assertEqual("draw(\n" in text, count == 9)
        self.assertIn("Point { x: 1, y: 2 }", self.render("fn f(){let p=Point{x:1,y:2};}"))
        for cond in ("for i in 10", "while next", "loop", "if ok"):
            with self.subTest(cond):
                self.assertIn(cond + " { add(i); }", self.render("fn f(){" + cond + "{add(i);}}"))
                self.assertIn(cond + " {\n        a();\n        b();\n    }",
                              self.render("fn f(){" + cond + "{a();b();}}"))
                self.assertIn(cond + " {\n        add(i);\n    }",
                              self.render("fn f(){" + cond + "{\nadd(i);}}"))
        # A long prefix can't be shortened by breaking a tiny group.
        self.assertIn("call(a, b);", self.render("fn f(){let " + "x"*95 + "=call(a,b);}"))

    def test_dense_numeric_tables(self):
        nums = ",".join(str(i) for i in range(19))
        out = self.render("fn f(){let x=[" + nums + ",];}")
        self.assertEqual(out, """fn f() {
    let x = [
        0, 1, 2, 3, 4, 5, 6, 7,
        8, 9, 10, 11, 12, 13, 14, 15,
        16, 17, 18,
    ];
}
""")
        # Inserting one element doesn't disturb the downstream rows.
        changed = out.replace("4, 5", "4, 99, 5")
        self.assertEqual(self.render(changed).splitlines()[-4:], out.splitlines()[-4:])
        self.assertIn("1, 2,\n        3, 4, 5, 6, 7, 8",
                      self.render("fn f(){let x=[1,2,\n3,4,5,6,7,8];}"))
        wide = ",".join(["1000000000000000000"]*12)
        lines = self.render("fn f(){let x=[" + wide + "];}").splitlines()
        self.assertLessEqual(max(map(len, lines)), 100)
        doubles = ",".join(str(i) + ".0" for i in range(9))
        self.assertIn("0.0, 1.0, 2.0", self.render("fn f(){let x=[" + doubles + "];}"))
        nested = self.render("fn f(){let x=[[" + nums + "],[" + nums + "]];}")
        self.assertEqual(nested.count("0, 1, 2, 3, 4, 5, 6, 7,\n"), 2)
        for barrier in ("f()", "x", "1 + 1", "1 /* note */", "-1"):
            with self.subTest(barrier):
                text = self.render("fn f(){let x=[0,1,2,3," + barrier + ",5,6,7,8];}")
                self.assertIn("0,\n        1,\n", text)
                self.assertIn(barrier, text)

    def test_brace_in_global_expression_is_not_a_declaration_boundary(self):
        src = ("var p=Point{1,2}.x;var q=Point{};const ok=if x {true} else {false};"
               "fn check(){}fn done(){}")
        self.assertEqual(self.render(src), """var p = Point { 1, 2 }.x;
var q = Point {};
const ok = if x { true } else { false };

fn check() {}

fn done() {}
""")
        self.assertEqual(self.render("var q=Point{}\n\n;"), "var q = Point {};\n")
        self.assertEqual(self.render("var a=X{}\n;var b=Y{};"), "var a = X {};\nvar b = Y {};\n")
        self.assertIn("{} // keep\n;", self.render("var q=Point{} // keep\n;"))
        self.assertIn("{}\n; // keep", self.render("var q=Point{}\n; // keep"))

    def test_cli_and_default(self):
        src = "fn f(){a;}"
        self.assertEqual(fmt(stdin=src), (0, "fn f() {\n    a;\n}\n", ""))
        self.assertEqual(fmt("--check", stdin=src), (1, "<stdin>\n", ""))
        self.assertEqual(fmt("--verify", stdin=src), (0, "", ""))
        self.assertEqual(fmt("--check", stdin=self.render(src)), (0, "", ""))
        for flags in [("--style",), ("--style", "fast"), ("--style", "opinionated"), ("--check", "--verify")]:
            self.assertEqual(fmt(*flags, stdin=src)[0], 2)

    def test_source_sensitive_layout(self):
        for call, src in [
            ('src_line', 'fn main(){print(src_line());}'),
            ('src_line', 'fn log(n:i64=src_line()){print(n);}\nfn main(){log();}'),
            ('embed_file', 'const C=embed_file("case.goose");fn main(){print(C.len);}'),
            ('embed_file', 'const F="case.goose";const C=embed_file(F);fn main(){print(C.len);}'),
        ]:
            with self.subTest(call=call), tempfile.TemporaryDirectory() as folder:
                path = Path(folder) / 'case.goose'
                path.write_text(src)
                for args in ([], ['--check'], ['--verify']):
                    code, out, err = fmt(*args, path)
                    self.assertEqual(code, 2)
                    if not args or args[0] != '--verify':
                        self.assertEqual(out, '')
                    self.assertIn(f'{path}:1:{src.index(call)+1}: error:', err)
                    self.assertIn(call, err)
                    self.assertEqual(path.read_text(), src)
        self.assertIn('print(src_line());', self.render('fn main(){\nprint(src_line());\n}\n'))
        self.assertIn('embed_file("data.bin")', self.render('const C=embed_file("data.bin");'))
        self.assertIn('"src_line()"', self.render('// src_line()\nfn f(){print("src_line()");}'))
        self.assertIn('es.src_line', self.render('fn f(){print(es.src_line);}'))

    def test_observers_in_another_input(self):
        for other, main, why in [
            ('const CODE:const u8[:]=embed_file("./main.goose");', 'fn main(){print(CODE);}', 'embed_file'),
            ('fn trace(n:i64=src_line()){print(n);}', 'fn main(){trace();}', 'src_line'),
        ]:
            with self.subTest(other=other), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                a, b = root / 'main.goose', root / 'observer.goose'
                a.write_text('import observer;\n' + main)
                b.write_text(other)
                original = a.read_bytes()
                for args in [(a, b), (b, a), (root,), (a.name, b.name)]:
                    code, _, err = fmt(*args, cwd=root)
                    self.assertEqual(code, 2)
                    self.assertIn(a.name + ':', err)
                    self.assertIn(why, err)
                    self.assertEqual(a.read_bytes(), original)

    def test_patch_round_trip(self):
        # Apply the bytes as a reviewer would. Test git's actual parser,
        # including quoted names, a removed BOM, CRLF and missing final LF.
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            sources = {
                'a.goose': b'\n\n\nfn same() {}\n\n',
                'two contexts 🪿.goose': b'fn f(){a;}\n' + b'// repeat\n' * 40 + b'fn g(){b;}',
                'case"quote.goose': b'\xef\xbb\xbffn f(){\r\nprint(0);\r\n}\r\n',
                'empty.goose': b'\r\n\r\n',
                'vertical.goose': b'fn f(){\n' + b'print(1,2,3,4,);\n' * 225 + b'}\n',
            }
            def review(*args):
                return subprocess.run([TOOL, 'fmt', '--diff', *args], cwd=root,
                                      capture_output=True, timeout=30)
            for name, data in sources.items():
                (root / name).write_bytes(data)
            patch = review('.', 'a.goose', './a.goose')
            self.assertEqual((patch.returncode, patch.stderr), (1, b''))
            self.assertEqual(review(*reversed(sources)).stdout, patch.stdout)
            self.assertEqual(patch.stdout.count(b'--- '), len(sources))
            self.assertIn(rb'\ No newline at end of file', patch.stdout)
            self.assertIn(b' fn same() {}\n', patch.stdout)
            self.assertNotIn(b'-fn same()', patch.stdout)
            self.assertEqual(patch.stdout.count(b'@@ -'), len(sources) + 1)
            for name, data in sources.items():
                self.assertEqual((root / name).read_bytes(), data)
            subprocess.run(['git', 'apply', '--whitespace=nowarn', '-'],
                           cwd=root, input=patch.stdout, check=True, timeout=30)
            for name, data in sources.items():
                expected = subprocess.check_output([TOOL, 'fmt', '-'], input=data)
                self.assertEqual((root / name).read_bytes(), expected)
            clean = review('.')
            self.assertEqual((clean.returncode, clean.stdout, clean.stderr), (0, b'', b''))

    def test_diff_refuses_partial_output(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            (root / 'a.goose').write_text('fn main(){}')
            (root / 'bad.goose').write_text('fn bad({')
            code, out, err = fmt('--diff', root)
            self.assertEqual((code, out), (2, ''))
            self.assertIn('bad.goose', err)
            self.assertEqual((root / 'a.goose').read_text(), 'fn main(){}')
        self.assertEqual(fmt('--diff', '--verify')[0], 2)
        code, out, err = fmt('--check', '--diff', '-', stdin='fn f(){}')
        self.assertEqual((code, err), (1, ''))
        self.assertTrue(out.startswith('--- a/<stdin>\n+++ b/<stdin>\n'))

    def test_file_and_error(self):
        with tempfile.TemporaryDirectory() as folder:
            p = Path(folder) / "x.goose"
            p.write_text("fn f(){a;}")
            self.assertEqual(fmt("--check", folder), (1, str(p)+"\n", ""))
            self.assertEqual(p.read_text(), "fn f(){a;}")
            self.assertEqual(fmt(folder), (0, "", ""))
            self.assertEqual(p.read_text(), "fn f() {\n    a;\n}\n")
            self.assertEqual(fmt("--check", folder), (0, "", ""))
            p.write_text("fn f( {")
            code, out, err = fmt(p)
            self.assertEqual((code, out), (2, ""))
            self.assertIn(str(p)+":1:", err)
            self.assertEqual(p.read_text(), "fn f( {")


if __name__ == "__main__":
    unittest.main()
