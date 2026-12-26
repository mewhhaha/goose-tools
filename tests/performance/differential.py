"""Run controlled examples only. Rewrites here are examples, never CLI fixes."""
import json
from pathlib import Path
import re
import tempfile
from measure import GOOSEW, WTIME, TOOL, WAT, run

# All pairs see both inputs. They are chosen for these programs' success
# paths and do not establish equivalence for arbitrary user programs.
PRE = """import std;
fn sample(s: const u8[:], t: const u8[:], n: i64) {
    var values: u8[>..] = [];
    values.append(s);
    var dst: u8[>..] = [];
"""
POST = """
    print(dst);
}
fn main() {
    sample("ab cd", "ef", 2);
    sample("xx", "xy", 1);
}
"""
CASES = {
    "append-copy": ("dst.append(copy(values));", "dst.append(values);"),
    "copy-index": ("print(copy(values)[0]);", "print(values[0]);"),
    "copy-search": ("print(position(copy(values), 'd'));", "print(position(values, 'd'));"),
    "copy-iteration": ("for x in copy(values) { print(x); }", "for x in values { print(x); }"),
    "word-first": ("print(words(s)[0]);", """let a = trim_start(s); var k = 0;
        while k < a.len && !is_space(a[k]) { k += 1; } print(a[..k]);"""),
    "filter-count": ("print((filter(s) { it > 0 }).len);", "print((count(s) { it > 0 }));"),
    "count-existence": ("print((count(s) { it > 0 }) > 0);", "print((any(s) { it > 0 }));"),
    "filter-iteration": ("for x in (filter(s) { it > 0 }) { print(x); }",
                         "for x in s { if x > 0 { print(x); } }"),
    "filter-first": ("print((filter(s) { it > 0 })[0]);",
                     "for x in s { if x > 0 { print(x); break; } }"),
    "nested-concat": ("let a = concat(concat(s,t), s); print(a);",
                      "var a: u8[>..] = []; a.append(s); a.append(t); a.append(s); print(a);"),
    "concat-index": ("print(concat(s,t)[n]);", "print(if n < s.len { s[n] } else { t[n - s.len] });"),
    "concat-iteration": ("for x in concat(s,t) { print(x); }",
                         "for x in s { print(x); } for x in t { print(x); }"),
    "concat-reduction": ("print(sum(concat(s,t)));",
                         "var acc: u8 = 0; for x in s { acc += x; } for x in t { acc += x; } print(acc);"),
    "copy-reduction": ("print(sum(copy(values)));", "print(sum(values));"),
    "append-str": ("dst.append(str(n));", "format(dst,n);"),
    "print-str": ("print(str(n));", "print(n);"),
    "nested-format": ("format(dst,str(n));", "format(dst,n);"),
    "copy-slice-length": ("print(copy(values)[0..n].len);", "print(values[0..n].len);"),
    "count-all": ("print((count(s) { it > 0 }) == s.len);", "print((all(s) { it > 0 }));"),
    "filter-reduction": ("print(sum(filter(s) { it > 0 }));",
                         "var acc: u8 = 0; for x in s { if x > 0 { acc += x; } } print(acc);"),
    "concat-search": ("print(position(concat(s,t),'b'));", """var hit = position(s,'b');
        if hit < 0 { let k = position(t,'b'); if k >= 0 { hit = k + s.len; } } print(hit);"""),
    "print-copy": ("print(copy(values));", "print(values);"),
    "print-concat": ("print(concat(s,t));", "print(s,t);"),
    "append-filter": ("dst.append(filter(s) { it > 0 });", "for x in s { if x > 0 { dst.push(x); } }"),
    "byte-pushes": ("dst.push(0x20); dst.push(0x21); dst.push(0x22);", "dst.append([0x20,0x21,0x22]);"),
    "literal-appends": ('dst.append("x"); dst.append("yz");', 'dst.append("xyz");'),
    "contiguous-appends": ("dst.append(s[..n]); dst.append(s[n..]);", "dst.append(s);"),
    "pop-loop": ("for i in n { values.pop(); } print(values);", "values.pop_n(n); print(values);"),
    "drain-loop": ("while values.len > 0 { values.pop(); } print(values);", "values.clear(); print(values);"),
    "indexed-append": ("for i in s.len { dst.push(s[i]); }", "dst.append(s);"),
    "push-loop": ("for x in s { dst.push(x); }", "dst.append(s);"),
    "fill-loop": ("for i in n { dst.push(1); }", "dst.resize(n,1);"),
    "concat-length": ("print(concat(s,t).len);", "print(s.len + t.len);"),
    "copy-length": ("print(copy(values).len);", "print(values.len);"),
    "append-concat": ("dst.append(concat(s,t));", "dst.append(s); dst.append(t);"),
    "prefix-search": ("print(find(s,t) == 0);", "print(starts_with(s,t));"),
    "split-first": ("print(split(s,' ')[0]);", "let x, _, _ = split_once(s,' '); print(x);"),
    "word-count": ("print(words(s).len);", "var k = 0; each_word(s) { k += 1; }; print(k);"),
    "split-count": ("print(split(s,' ').len);", "var k = 0; each_split(s,' ') { k += 1; }; print(k);"),
    "word-iteration": ("for x in words(s) { print(x); }", "each_word(s) { print(it); };"),
    "split-iteration": ("for x in split(s,' ') { print(x); }", "each_split(s,' ') { print(it); };"),
    "front-removal": ("for i in n { remove_at(values,0); } print(values);", "print(values[n..]);"),
    "front-insertion": ("for i in n { insert_at(values,0,'a'); } print(values);",
                        "dst.resize(n,'a'); dst.append(s); print(dst); dst.clear();"),
    "repeat-trim": ("print(trim_start(trim(s)));", "print(trim(s));"),
    "loop-scan": ("var k = 0; for i in n { k += find(s,t); } print(k);",
                  "var k = 0; if n > 0 { let hit = find(s,t); for i in n { k += hit; } } print(k);"),
}


def execute(root, src, opt, expect):
    path = root / "case.goose"
    wasm = root / "case.wasm"
    elf = root / "case.elf"
    path.write_text(PRE + src + POST)
    before, err = run([TOOL, "lint", "--advice", "--json", path], (0, 1))
    found = [row["rule"] for row in json.loads(before)]
    assert not err and found == ([expect] if expect else []), (expect, found, err)
    run([GOOSEW, path, "--target", "wasm-direct", "--wasm-bundled-host",
         "--wasm-names", opt, "-o", wasm])
    run([WTIME, wasm, "--backend", "x64", "-o", elf])
    if WAT:
        wat = run([WAT, "--enable-all", wasm])[0]
        stats = (len(re.findall(rb"\bloop\s+;;", wat)), wat.count(b"memory.copy"),
                 wat.count(b"memory.fill"), wat.count(b"i32.store"), len(wat.splitlines()))
    else:
        stats = ()
    return run([elf]), stats


def main():
    with tempfile.TemporaryDirectory(dir="build") as directory:
        root = Path(directory).resolve()
        print("WAT counts are whole-module loop, memory.copy, memory.fill, i32.store, lines")
        for opt in ("-O0", "-O2"):
            for rule, (original, alternative) in CASES.items():
                a, stats_a = execute(root, original, opt, rule)
                b, stats_b = execute(root, alternative, opt, None)
                assert a == b and a[0] and not a[1], (rule, a, b)
                print(opt, rule, stats_a, stats_b, "matched", flush=True)


if __name__ == "__main__":
    main()
