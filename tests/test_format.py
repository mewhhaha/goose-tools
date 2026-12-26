"""The formatter: project layout cases, the command line, and hard input."""
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from format_cases import GOLDEN

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "bin/goose-tools"
MESSY, TIDY = "fn f(){a;}\n", "fn f() {\n    a;\n}\n"


def fmt(*args, stdin="", cwd=None):
    data = stdin if isinstance(stdin, bytes) else stdin.encode()
    r = subprocess.run([TOOL, "fmt", *args], input=data, capture_output=True, cwd=cwd, timeout=60)
    return r.returncode, r.stdout.decode("utf-8", "replace"), r.stderr.decode("utf-8", "replace")


class Layout(unittest.TestCase):
    def test_golden(self):
        for name, source, want in GOLDEN:
            with self.subTest(name):
                want = source if want is None else want
                self.assertEqual(fmt(stdin=source), (0, want, ""))
                self.assertEqual(fmt(stdin=want), (0, want, ""))

    def test_range_after_cast(self):
        # goosew accepts this; upstream reads the type as `i64..` and fails.
        source = "fn f(a: u8[:], n: u32) -> u8[:] { return a[n as i64..n as i64 + 1]; }\n"
        want = "fn f(a: u8[:], n: u32) -> u8[:] {\n    return a[n as i64..n as i64 + 1];\n}\n"
        self.assertEqual(fmt(stdin=source), (0, want, ""))

    def test_deep_brackets(self):
        depth = 1000
        code, out, _ = fmt(stdin="fn f() -> i64 {\n" + "(\n" * depth + "1\n" + ")\n" * depth + "}\n")
        self.assertEqual(code, 0)
        self.assertLessEqual(max(len(s) - len(s.lstrip(" ")) for s in out.splitlines()), 256)
        self.assertEqual(fmt(stdin=out)[:2], (0, out))

    def test_deep_blocks(self):
        code, out, err = fmt(stdin="fn main() { " + "{" * 1900 + "}" * 1900 + " }\n")
        self.assertEqual((code, err), (0, ""))
        self.assertLess(len(out), 2 * 1900 * 272 + 4096)

    def test_too_deep(self):
        # The parser recurses, so it stops before its stack does.
        for opening, closing in ["{}", "()", "[]", ("return ", ""), ("!", ""), ("f(", ")"), ("if a {", "}")]:
            with self.subTest(opening):
                code, _, err = fmt(stdin="fn main() { " + opening * 50000 + closing * 50000 + " }\n")
                self.assertEqual(code, 2)
                self.assertIn("nested too deeply", err)

    def test_many_errors(self):
        code, _, err = fmt(stdin="fn main(x: " + "const " * 20000 + "i64) {}\n")
        self.assertEqual(code, 2)
        self.assertLess(len(err), 20000)

    def test_large_stdin(self):
        source = "".join(f"fn g{i}() -> i64 {{ return {i}; }}\n" for i in range(20000))
        code, out, _ = fmt(stdin=source)
        want = "\n".join(f"fn g{i}() -> i64 {{\n    return {i};\n}}\n" for i in range(20000))
        self.assertEqual(code, 0)
        self.assertEqual(out, want)


class CommandLine(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.root = Path(self.dir.name).resolve()
        self.addCleanup(self.dir.cleanup)

    def write(self, name, text):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(text.encode())
        return path

    def listed(self, out):
        return [Path(p).relative_to(self.root).as_posix() for p in out.splitlines()]

    def test_in_place(self):
        path = self.write("one.goose", MESSY)
        path.chmod(0o640)
        self.assertEqual(fmt(path), (0, "", ""))
        self.assertEqual(path.read_text(), TIDY)
        self.assertEqual(path.stat().st_mode & 0o777, 0o640)
        self.assertEqual(os.listdir(self.root), ["one.goose"])
        os.utime(path, (10**9, 10**9))
        self.assertEqual(fmt(path), (0, "", ""))
        self.assertEqual(path.stat().st_mtime, 10**9)

    def test_leaves_links(self):
        # The sandbox does not write through a symbolic link.
        path = self.write("real.goose", MESSY)
        link = self.root / "link.goose"
        link.symlink_to("real.goose")
        code, _, err = fmt(link)
        self.assertEqual(code, 2)
        self.assertIn("cannot write", err)
        self.assertTrue(link.is_symlink())
        self.assertEqual(path.read_text(), MESSY)

    def test_leftover_copy_is_kept(self):
        path = self.write("one.goose", MESSY)
        saved = self.write("one.goose.goose-tools-old", "the only copy")
        code, _, err = fmt(path)
        self.assertEqual(code, 2)
        self.assertIn("interrupted", err)
        self.assertEqual((path.read_text(), saved.read_text()), (MESSY, "the only copy"))

    @unittest.skipIf(os.geteuid() == 0, "root can write a read-only file")
    def test_read_only(self):
        path = self.write("one.goose", MESSY)
        path.chmod(0o400)
        code, _, err = fmt(path)
        self.assertEqual(code, 2)
        self.assertIn("cannot write", err)
        self.assertEqual(path.read_text(), MESSY)
        self.assertEqual(os.listdir(self.root), ["one.goose"])

    def test_check(self):
        tidy, messy = self.write("a.goose", TIDY), self.write("b.goose", MESSY)
        self.assertEqual(fmt("--check", tidy, messy), (1, f"{messy}\n", ""))
        self.assertEqual(messy.read_text(), MESSY)
        self.assertEqual(fmt("--check", tidy), (0, "", ""))

    def test_walk(self):
        for name in ["b.goose", "a/c.goose", ".hidden/d.goose", "build/e.goose", "notes.txt"]:
            self.write(name, MESSY)
        self.write("build/CMakeCache.txt", "")
        code, out, _ = fmt("--check", self.root)
        self.assertEqual((code, self.listed(out)), (1, ["a/c.goose", "b.goose"]))
        code, out, _ = fmt("--check", self.root / ".hidden")
        self.assertEqual((code, self.listed(out)), (1, [".hidden/d.goose"]))

    def test_walk_ends_at_link_loops(self):
        self.write("a/a/a/f.goose", MESSY)
        self.write("d/g.goose", MESSY)
        (self.root / "loop").symlink_to(".")
        (self.root / "d/up").symlink_to("../a")
        code, out, _ = fmt("--check", self.root)
        self.assertEqual(code, 1)
        self.assertEqual(self.listed(out), ["a/a/a/f.goose", "d/g.goose", "d/up/a/a/f.goose"])

    def test_parent_paths(self):
        path = self.write("a/f.goose", MESSY)
        (self.root / "b").mkdir()
        self.assertEqual(fmt("../a/f.goose", cwd=self.root / "b"), (0, "", ""))
        self.assertEqual(path.read_text(), TIDY)
        path.write_text(MESSY)
        self.assertEqual(fmt("--check", "..", cwd=self.root / "b"), (1, f"{path}\n", ""))

    def test_unknown_working_directory(self):
        # Without $PWD, ".." must not come to mean "/".
        elf = ROOT / "build/goose-tools.elf"
        r = subprocess.run([elf, "--allow-files", "/", "--", "fmt", "--check", ".."],
                           cwd=self.root, capture_output=True, timeout=10)
        self.assertEqual((r.returncode, r.stdout), (2, b""))
        self.assertIn(b"working directory is unknown", r.stderr)

    def test_errors_leave_files(self):
        bad, good = self.write("bad.goose", "fn f( {\n"), self.write("good.goose", MESSY)
        self.assertEqual(fmt("--check", self.root)[0], 2)
        code, _, err = fmt(self.root)
        self.assertEqual(code, 2)
        self.assertIn("bad.goose:1:7: error:", err)
        self.assertEqual((bad.read_text(), good.read_text()), ("fn f( {\n", TIDY))
        for name, text, why in [("nul", "fn f(){a;}\0\nfn g() {}\n", "NUL character"),
                                ("cr", "fn f(){}\r\r\n", "carriage return")]:
            path = self.write(name + ".goose", text)
            code, _, err = fmt(path)
            self.assertEqual((code, path.read_bytes()), (2, text.encode()))
            self.assertIn(why, err)

    def test_stdin(self):
        for args in [[], ["-"]]:
            self.assertEqual(fmt(*args, stdin=MESSY), (0, TIDY, ""))
        self.assertEqual(fmt("--check", stdin=MESSY), (1, "<stdin>\n", ""))
        self.assertEqual(fmt("--check", stdin=TIDY), (0, "", ""))
        code, out, err = fmt(stdin="fn f( {\n")
        self.assertEqual((code, out), (2, ""))
        self.assertIn("<stdin>:1:7: error:", err)

    def test_usage(self):
        path = self.write("f.goose", MESSY)
        for args, why in [(["-", path], "no other files"), (["--nosuch"], "--nosuch"),
                          (["--check", "--verify", path], "not both"),
                          ([self.root / "nosuch.goose"], "cannot open")]:
            code, _, err = fmt(*args)
            self.assertEqual(code, 2)
            self.assertIn(why, err)
        self.assertEqual(fmt("--verify", path)[:2], (0, "goose-tools fmt --verify: 1 file(s) verified, 0 skipped\n"))
        self.assertEqual(path.read_text(), MESSY)
        self.assertIn("Exit status", fmt("--help")[1])


if __name__ == "__main__":
    unittest.main()
