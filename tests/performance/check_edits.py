"""Re-check and execute every published JSON edit on our own fixtures."""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from measure import ENV, GOOSEW, WTIME, TOOL, WAT, run
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from test_performance import COSTS, EDITS, edit, span
from test_costs import enclosing_values



def fix_rows(path):
    out, err = run([TOOL, "lint", "--json", path], (0, 1))
    assert not err
    return [r for r in json.loads(out) if "fix" in r]


def fixes(path):
    return [r["fix"] for r in fix_rows(path)]


def execute(path, opt):
    wasm, elf = path.with_suffix(".wasm"), path.with_suffix(".elf")
    run([GOOSEW, path, "--check"])
    run([GOOSEW, path, "--target", "wasm-direct", "--wasm-bundled-host",
         "--wasm-names", opt, "-o", wasm])
    run([WTIME, wasm, "--backend", "x64", "-o", elf])
    stats = ()
    if WAT:
        wat = run([WAT, "--enable-all", wasm])[0]
        stats = (len(re.findall(rb"\bloop\s+;;", wat)),
                 len(re.findall(rb"\bcall \$(?:find|rfind|position|hash|compare|__goose_operation\w+)\b", wat)))
    result = subprocess.run([elf], timeout=30, capture_output=True, env=ENV)
    return (result.returncode, result.stdout, result.stderr), stats


def checked_prefix(path, src, witness, count):
    """Reuse exact CLI ranges on a byte-identical function in a stress test.

    The alternative main reaches short inputs, aliasing or traps the cost
    screen must exclude. This does not bypass a check in the product.
    """
    prefix = witness.split(b"fn main(")[0].rstrip()
    assert prefix and src.startswith(prefix), (src[:100], prefix[:100])
    path.write_bytes(witness)
    options = fixes(path)
    assert len(options) == count
    for option in options:
        _, end = span(witness, option["range"])
        assert end <= len(prefix)
    return options


def manual_controls(src, replacements):
    """Standalone negative controls for withheld alternatives. No CLI edit."""
    options = []
    for old, new in replacements:
        assert src.count(old) == 1
        lo = src.index(old)
        line = src[:lo].count(b"\n")
        col = lo - src[:lo].rfind(b"\n") - 1
        options.append({"range": {"start": {"line": line, "character": col},
                                  "end": {"line": line, "character": col + len(old)}},
                        "newText": new})
    return options


def check(path, label, src, count, trap, *, witness=None, controls=()):
    for opt in ("-O0", "-O2"):
        path.write_bytes(src)
        offered = fixes(path)
        if witness:
            options = checked_prefix(path, src, witness, count)
            assert all(f in options for f in offered), (label, offered)
            assert len(offered) < count, (label, "expected a cost veto", offered)
            path.write_bytes(src)
        elif controls:
            assert not offered, (label, offered)
            options = manual_controls(src, controls)
        else:
            options = offered
        assert len(options) == count, (label, options)
        baseline, stats = execute(path, opt)
        if trap:
            expected = trap if isinstance(trap, bytes) else b"assert"
            assert baseline[0] != 0 and expected in baseline[2].lower(), baseline
        else:
            assert baseline[0] == 0 and baseline[1] and not baseline[2], baseline
        for subset in [[f] for f in options] + ([options] if count > 1 else []):
            path.write_bytes(edit(src, subset))
            remaining = len([f for f in offered if f not in subset])
            assert len(fixes(path)) == remaining, (label, remaining, subset)
            result, after = execute(path, opt)
            assert result == baseline, (opt, label, subset, result, baseline)
        print(opt, label, len(offered), "CLI edits,", count - len(offered), "controls, matched",
              "trap" if trap else "output", "WAT loops/selected calls", stats, after, flush=True)


def check_kept_boundary(path):
    # The first edit covers both adjacent initializers, preserving the
    # comment, trailing semicolons and original CRLF between them.
    body = b"""import std;
fn run(s:const u8[:],t:const u8[:]){
    let a=find(s,t)==0; // keep
    let b=starts_with(s,t);
    print(a,b);
    let c=find(s,t)!=0;
    let d=starts_with(s,t);
    print(c,d);
}
""".replace(b"\n", b"\r\n")
    program = body + br"""fn main(){
    run("\x00ab","\0");run("a\xff","\xff");run("zz","b");
    run("01234567890123456789","9");run("aaaaaaaa","aa");
    var v:u8[>..]=[];v.resize(113,97);v[0]=42;
    run(v[..113],v[1..39]);run(v[..113],v[..38]);
}
"""
    check(path, "keep-boundary", program, 2, False)
    check(path, "keep-boundary/exits", body + b"""fn main(){
    run("","");run("a","");run("","a");run("a","abc");
}
""", 2, False, witness=program)


def check_composed(path):
    # The number of initial pushes establishes a later removal count.
    # Check each edit on its own and check all three in one patch.
    source = b"""fn main(){
    var data:u8[>..]=[];
    var source:u8[19]=[3;19];
    for it in 4{
        source[1]=it as! u8;
        data.clear();
        data.resize(0);
        data.resize(32,2);
        data.clear();
        ACTION
        print(data[1],data[data.len-1],data.len);
        while data.len>0{data.pop();}
        print(data.len);
    }
}"""
    for mode, body in [("fill", b"for i in 16{data.push(97);}"),
                       ("copy", b"for c in source{data.push(c);}")]:
        busy = source.replace(b"ACTION",body)
        # With the reset inside the loop, repeated writes exclude just
        # that edit. With the reset outside, all three can be tried.
        check(path, "composed-refill-"+mode, busy, 2, False)
        reset = b"        data.clear();\n        data.resize(0);\n"
        assert busy.count(reset) == 1
        moved = busy.replace(reset, b"").replace(b"    for it in 4", reset + b"    for it in 4")
        check(path, "composed-"+mode, moved, 3, False)


def check_runtime_controls(path):
    # Eight manual changes keep the output on this input. Lint withholds
    # all eight. Sharing the remaining hash would change a printed value.
    src = COSTS.with_name("runtime_controls.goose").read_bytes()
    check(path, "runtime-cost-vetoes", src, 8, False, controls=[
        (b"find(s, t) == 0", "t.len == 0 || (t.len <= s.len && s[0] == t[0] && s[..t.len] == t)"),
        (b"let b = hash(s);", "let b = a;"),
        (b"position(s, q) == 0", "s.len > 0 && s[0] == q"),
        (b"ends_with(s, t)", "a >= 0 && a + t.len == s.len"),
        (b"starts_with(s, t)", "a == 0"),
        (b"trim_end(trim_end(s))", "trim_end(s)"),
        (b"b[0] + ((b[1] as u16) << 8)", "b[0] | ((b[1] as u16) << 8)"),
        (b"fresh.resize(0);", ""),
    ])
    stale_hash(path, src, b"let b = hash(key);", b"let b = a;", "overlapping-store")
    packed = COSTS.with_name("packed_fields.goose").read_bytes()
    stale_hash(path, packed, b"let d = hash(v);", b"let d = c;", "nested-field")
    window = COSTS.with_name("hash_window.goose").read_bytes()
    stale_hash(path, window, b"let d = hash(key);", b"let d = c;", "returned-window")
    masked = COSTS.with_name("masked_store.goose").read_bytes()
    stale_hash(path, masked, b"let f = hash(key);", b"let f = e;", "masked-overlap")
    # The disjoint assignment can still trap. Its original index and
    # position must survive substituting the *later* hash.
    short = masked.replace(b"data[8..]", b"data[8..15]")
    assert short != masked
    check(path, "masked-bounds", short, 3, b"index")
    strided = COSTS.with_name("strided_store.goose").read_bytes()
    stale_hash(path, strided, b"let f = hash(key);", b"let f = e;", "strided-overlap")
    short = strided.replace(b"data[0..16]", b"data[0..15]")
    assert short != strided
    check(path, "strided-bounds", short, 3, b"index")
    # A reassigned holder is separate even when its index is dynamic.
    # An out-of-bounds assignment must still trap before the fill.
    holder = COSTS.with_name("rebound_fields.goose").read_bytes()
    short = holder.replace(b"update(1);", b"update(2);")
    assert short != holder
    check(path, "holder-index", short, 1, b"index")
    views = COSTS.with_name("returned_subview.goose").read_bytes()
    stale_hash(path, views, b"let f = hash(other);", b"let f = e;", "subview-overlap")
    # Keep both the helper and the subview checks. Only the second
    # input is too short to create the requested view.
    check(path, "subview-bounds", b"""import std;
fn tail(s:const u8[:])->const u8[:]{return s[1..];}
fn read(s:const u8[:]){
    let saved=tail(s);print(saved.len);
    let x=saved[3..28];let a=hash(x);
    let middle=saved[1..];let y=middle[2..27];let b=hash(y);
    print(a,b);
}
fn main(){var x:u8[29]=[7;29];read(x);read(x[..28]);}
""", 1, b"slice")
    tiled = COSTS.with_name("tiled_store.goose").read_bytes()
    stale_hash(path, tiled, b"let f = hash(key);", b"let f = e;", "tiled-overlap")
    # Reach the helper once, then pass an empty row. The store must
    # retain its own bounds check and all preceding output.
    short = tiled.replace(b"data[2 + 64 * (row & 3)..]", b"data[2 + 64 * (row & 3)..194]")
    assert short != tiled
    check(path, "tiled-bounds", short, 3, b"index")
    sparse = COSTS.with_name("sparse_store.goose").read_bytes()
    stale_hash(path, sparse, b"let f = hash(key);", b"let f = e;", "sparse-overlap")
    short = sparse.replace(b"data[7..]", b"data[7..79]")
    assert short != sparse
    check(path, "sparse-bounds", short, 3, b"index")
    forwarding = COSTS.with_name("forward_store.goose").read_bytes()
    stale_hash(path, forwarding, b"let f = hash(key);", b"let f = e;", "forwarded-overlap")
    short = forwarding.replace(b"data[3..]", b"data[3..15]")
    assert short != forwarding
    check(path, "forwarded-bounds", short, 3, b"index")
    # Reaching a bound view establishes its extent. A shorter second
    # input must fail at the very same declaration, after printing.
    check(path, "slice-append-bounds", b"""fn add(data:const u8[:]){
    print(data.len);var out:u8[..8]=[];
    let view:const u8[:]=data[2..10];
    for i in view.len{out.push(view[i]);}
    print(out);
}
fn main(){add("abcdefghijkl");add("abcdefghi");}
""", 1, b"slice")
    # Keep evaluation of a saved operand at its declaration. Once
    # successful, then trapping, with visible output before the trap.
    check(path, "saved-fill-operand", b"""fn paint(n:i64) {
    var values: i64[2] = [8, 3];
    print(n);
    let saved = values[n];
    var pixels: i64[..16] = [];
    for k in 5..21 { pixels.push(saved); }
    print(pixels);
}
fn main() { paint(1); paint(2); }
""", 1, b"index")
    # Enter the fill, then fail the capacity assertion before the
    # second loop. Match output, trap text and the operation that fails.
    guarded = COSTS.with_name("asserted.goose").read_bytes()
    small = guarded.replace(b"[..38]", b"[..33]")
    assert guarded != small
    check(path, "asserted-capacity", small, 4, b"assert")
    # Reaching the body establishes room, conditional on the original
    # pop succeeding. One invocation succeeds and the next traps.
    check(path, "branch-pop", b"""fn fill(out: u8[..]&) {
    if out.cap - out.len >= 15 {
        out.pop_n(1);
        for i in 16 { out.push(5); }
    }
}
fn main() {
    var a: u8[..] = [..16];
    a.push(9);
    fill(a);
    print(a);
    a.clear();
    fill(a);
}
""", 1, b"pop")
    paired = COSTS.with_name("value_paths.goose").read_bytes()
    short = paired.replace(b"[7, 8, 9]", b"[7, 8, 9, 10]")
    assert paired != short
    check(path, "second-caller-full", short, 2, b"assert")


def stale_hash(path, src, old, bad, label):
    # Confirm that this input distinguishes a stale read even when the
    # hand-written substitution still passes the compiler.
    assert src.count(old) == 1
    for opt in ("-O0", "-O2"):
        path.write_bytes(src)
        before, _ = execute(path, opt)
        path.write_bytes(src.replace(old, bad))
        stale, _ = execute(path, opt)
        assert before[0] == stale[0] == 0 and not before[2] and not stale[2]
        assert before[1] != stale[1], (opt, before, stale)
        print(opt, label, "control changed output as expected", flush=True)


def check_enclosing_values(path):
    # All originals must compile. Compare with the real compiler on
    # a manual candidate even when the CLI declines to recommend it.
    total = vetoes = 0
    for name, source, allowed, offer in enclosing_values():
        path.write_text(source)
        run([GOOSEW, path, "--check"])
        assert source.count("for i in n{out.push(42);}") == 1
        path.write_text(source.replace("for i in n{out.push(42);}", "out.resize(out.len+n,42);"))
        out = subprocess.run([GOOSEW, path, "--check"], capture_output=True, timeout=30, env=ENV)
        assert (out.returncode == 0) == allowed and (allowed or not offer), (name, out)
        if not allowed:
            assert b"array shrink invalidates" in out.stdout + out.stderr, (name, out)
            vetoes += 1
        total += 1
    print("lifetime controls", total, "compiler vetoes", vetoes, flush=True)


def check_gain_inputs(path):
    # Exercise the actual stdin, compilation, timing and edit plumbing, without
    # a speed threshold in CI. The small run is for output agreement only.
    source = (COSTS.parent / "benchmarks/copies.goose").read_bytes()
    path.write_bytes(source.replace(b"32768", b"16"))
    inputs = [path.with_name(name) for name in ("cold", "busy")]
    for item, data in zip(inputs, (b"\0", b"x")):
        item.write_bytes(data)
    original = path.read_bytes()
    command = [TOOL, "verify-gain", path.name, "--json"]
    for item in inputs:
        command.extend(["--input", item.name])
    result = subprocess.run(command, cwd=path.parent, env=ENV, capture_output=True, timeout=180)
    assert result.returncode in (0, 1) and not result.stderr, result.stderr[:500]
    report = json.loads(result.stdout)
    assert report["passed"] == (result.returncode == 0)
    assert len(report["edits"]) == 2
    assert report["contexts"] == "all" and len(report["checks"]) == 20
    for row in report["checks"]:
        assert len(row["groups"]) == 4
        assert row["identical"] == []
        for kind in ("wasm", "elf"):
            a, b = row["before_"+kind], row["after_"+kind]
            assert len(a) == len(b) == 64 and a != b
        for group in row["groups"]:
            assert len(group["halves"]) == 2
            assert sum(h["pairs"] for h in group["halves"]) == group["pairs"]
            if group["passed"]:
                assert all(h["passed"] for h in group["halves"])
                a, b = group["p90_ms"]
                assert 0 < b <= a
    assert len({i["stdout_sha256"] for i in report["inputs"]}) == 2
    assert path.read_bytes() == original and [p.read_bytes() for p in inputs] == [b"\0", b"x"]
    assert all(r["before"] != r["after"] for r in report["checks"])
    print("gain checks", len(report["checks"]), "matched two stdin cases", flush=True)


def main():
    with tempfile.TemporaryDirectory(dir="build") as directory:
        path = Path(directory).resolve() / "case.goose"
        check_gain_inputs(path)
        check_enclosing_values(path)
        check_runtime_controls(path)
        check_composed(path)
        check_kept_boundary(path)
        for name, count in EDITS.items():
            check(path, name, COSTS.with_name(name + ".goose").read_bytes(), count, False)
        # Retain exact matches, early misses and a NUL in the original
        # fixture even though those calls no longer pass the cost gate.
        # Reuse the checked edits with earlier inputs that can take
        # more search steps. The cost ceiling does not prove equivalence.
        relations = COSTS.with_name("relations.goose").read_bytes()
        prior = relations.split(b"fn main()")[0] + rb"""fn main() {
    answer("ababa", "aba", 'q');
    answer("abcde", "b", 'e');
    answer("abcde", "abc", 'e');
    answer("cbaad", "ad", 'z');
    answer("abcx\0", "\0", 0);
    answer("a\0bzz", "a\0b", 'x');
    answer("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzx", "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzy", 'y');
}
"""
        check(path, "relations-wide", prior, EDITS["relations"], False, witness=relations)
        heads = COSTS.with_name("heads.goose").read_bytes()
        prior = heads.split(b"fn main()")[0] + rb"""fn main() {
    answer("ababa", "aba", 'x');
    answer("baaaa", "a", 'x');
    answer("abcde", "abcd", 'e');
    answer("abcd\0b", "\0", 0);
    answer("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab", "aaaaaaaaaab", 'b');
}
"""
        check(path, "heads-early", prior, EDITS["heads"], False, witness=heads)
        # Every pair of zero/one byte sequences through length four,
        # with both values and a third absent needle. Reuse the same
        # program and printed observations for all 31 * 31 * 3 cases.
        exhaustive = b"""
fn sequence(n: i64) -> u8[>..] {
    var i = n;
    var out: u8[>..] = [];
    while i > 1 {
        out.push((i & 1) as! u8);
        i = i >> 1;
    }
    return out;
}
fn main() {
    for i in 1..32 {
        let s = sequence(i);
        for j in 1..32 {
            let t = sequence(j);
            for k in 3 {
                answer(s, t, k as! u8);
            }
        }
    }
}
"""
        for name in ("relations", "searches", "hoist", "heads"):
            count = EDITS[name]
            prefix = COSTS.with_name(name + ".goose").read_bytes().split(b"fn main()")[0]
            witness = COSTS.with_name(name + ".goose").read_bytes() if name != "hoist" else None
            check(path, name + "-binary-2883", prefix + exhaustive, count, False, witness=witness)
        # Exhaust the two-byte domain. Use the same values unaligned,
        # at the ends of wider loads and on both sides of the top bit.
        words = COSTS.with_name("words.goose").read_bytes().split(b"fn main()")[0]
        check(path, "byte-words-65536", words + b"""
fn main() {
    var d = State {};
    var b:u8[8]=[0;8];
    var c:u8[5]=[0;5];
    var total:u64=0;
    for n in 65536 {
        c[1] = n as! u8;
        c[2] = (n>>8) as! u8;
        c[3] = 255-c[1];
        c[4] = 255-c[2];
        let s=c[1..];
        small(s[..2],true,d);
        assert(d.size==n);
        assert(pair(s)==n);
        assert(owner(s)==0);
        assert(word(s)==n+(65535-n)*65536);
        assert(wide(s)==word(s));
        for i in 4 {b[i]=s[i];b[i+4]=s[i];}
        let x=wide(s) as u64;
        assert(joined(b)==x+(x<<32));
        total^=joined(b);
    }
    print(total,src_line());
}
""", EDITS["words"], False, witness=COSTS.with_name("words.goose").read_bytes())
        # Observe both the overlapping view and its full owner, including
        # the untouched prefix, suffix and short inputs. The slice builtin
        # has to win over an ordinary function with the same spelling.
        overlap = b"""
fn move_from(dst:i64[:],src:i64[:]) {print("wrong overload",dst.len,src.len);}
fn trial(a:i64[:]) {
    for i in 3..a.len {a[i-2]=a[i];}
    for v in a { print(v); }
    for i in a.len-4 {a[i]=a[i+4];}
    for v in a { print(v); }
    print(src_line());
}
fn main(){
    var a:i64[>..] = [];
    for n in 65 {
        a.clear();
        for j in n+2 { a.push(j*17-9); }
        trial(a[1..n+1]);
        print(a);
    }
}
"""
        witness = overlap.split(b"fn main(")[0] + b"fn main(){var a:i64[>..]=[];a.resize(128,0);trial(a[..]);}"
        check(path, "shift-overlap", overlap, 2, False, witness=witness)
        # Peeling the first checked assignment keeps the original failures.
        # Compare all owner bytes around the overlapping subslice, including
        # empty views, a singleton move, a longer suffix and a zero-trip start.
        suffix = b"""
fn trial(s:u8[:], at:i64) {
    for j in at + 1..s.len {
        s[j-1] = s[j];
    }
    print(src_line());
}
"""
        forward = suffix + b"fn main(){var a:u8[>..]=[];a.resize(128,0);trial(a[..],2);}"
        check(path, "shift-offset", suffix + b"""
fn main(){
    var a:u8[>..] = [];
    for n in 65 {
        for k in n+3 {
            a.clear();
            for j in n+2 { a.push((j*13+1) as! u8); }
            trial(a[1..n+1],k);
            print(a);
        }
    }
    trial(a[..],9223372036854775806);
    print(a);
}
""", 1, False, witness=forward)
        for k in ("-1", "-2", "9223372036854775807", "-9223372036854775807-1"):
            check(path, "shift-trap-" + k, suffix + ("""
fn main(){
    var a:u8[>..] = [];
    a.append("sentinel");
    trial(a[..],%s);
}
""" % k).encode(), 1, b"array index out of bounds", witness=forward)
        # Every legal pair of initial and final indices through length 48.
        # Compare the entire array, both boundary values and the final counter.
        backward = b"""
fn move_from(dst:i64[:],src:i64[:]) {print("wrong overload",dst.len,src.len);}
fn trial(a:i64[>..]&, high:i64, low:i64) {
    var i=high;
    while i>low {
        a[i]=a[i-1];
        i-=1;
    }
    print(a,i,low,src_line());
}
"""
        descending = backward + b"fn main(){var a:i64[>..]=[];a.resize(128,0);trial(a,110,3);}"
        check(path, "shift-right-indices", backward + b"""
fn main(){
    var a:i64[>..]=[];
    for n in 49 {
        for high in n+1 {
            for low in n+1 {
                a.clear();
                for j in n { a.push(j*13+1); }
                trial(a,high-1,low);
            }
        }
    }
    trial(a,-1,-1);
    trial(a,9223372036854775807,9223372036854775807);
}
""", 1, False, witness=descending)
        # Negative limits must retain all original stores leading up to
        # the failed read. A bad initial destination must still trap first.
        for high,low in [("7","-1"), ("7","-9223372036854775807-1"), ("8","1"),
                         ("9223372036854775807","0"), ("-1","-2")]:
            check(path, "right-trap-" + high + "-" + low, backward + ("""
fn main(){
    var a:i64[>..]=[];
    for j in 8 { a.push(j+100); }
    print(a,src_line());
    trial(a,%s,%s);
}
""" % (high,low)).encode(), 1, b"array index out of bounds", witness=descending)
        # The store may fail, and the original failure must precede the edit.
        for mode,body in [
            ("self", "a[3]=9; a.pop();a.pop();a.pop();a.pop();"),
            ("sibling", "a.resize(4,9);let x=a[3];b[x]=9;a.pop();a.pop();a.pop();a.pop();"),
        ]:
            check(path, "failed-store-" + mode, ("""
fn main(){
    var a:i64[>..] = [];
    var b:i64[>..] = [];
    a.push(9);
    b.push(5);
    %s
    print(a,b);
}
""" % body).encode(), 1, b"array index out of bounds")
        # Keep line observability and outer bindings intact on both forms.
        check(path, "hoist-scope", b"""
import std;
fn run(s:const u8[:],q:u8) {
    let cached_query = 97;
    var n=0;
    for i in 8 {
        n+=position(s,q);
    }
    var count=0;
    for i in 8 { if !contains(s,q) { count+=i; } }
    print(n, count, cached_query, src_line());
}
fn main(){run("",1);run("xyz", 'y');}
""", 2, False)
        # Even when pop_n fails the edit must not execute a write first.
        check(path, "pop-underflow", b"""
fn main() {
    var a:u8[>..] = [];
    a.pop_n(16);
    for i in 16 { a.push(0); }
    print(a);
}
""", 1, b"pop from an empty array")
        # Collisions, hits, misses and re-insertion. Observe every slot,
        # not just the count, to detect changes in backward-shift deletion.
        check(path, "remove-collisions", b"""
import std;
import dictionary;
fn trial(skip:bool) {
    var d = dictionary<i64,i64> {};
    var keys:i64[>..] = [];
    for i in 4096 {
        if (hash(i) & 127) == 0 {d.insert(i,i+1);keys.push(i);}
    }
    assert(keys.len >= 16);
    for pass in 2 {
        for k, i in keys {
            if i % 2 == 0 {
                if d.contains(k) { let _o = d.remove(k); }
            } else if skip { print(i); }
            else if d.contains(k) { d.remove(k); }
            print(pass,k,d.count,d.slots.len);
            for slot in d.slots { print(slot.key,slot.val,slot.tag); }
        }
        d.insert(keys[0],pass);
    }
}
fn main(){trial(true);trial(false);}
""", 2, False, controls=[
            (b"if d.contains(k) { let _o = d.remove(k); }", "d.remove(k);"),
            (b"if d.contains(k) { d.remove(k); }", "{ d.remove(k); }"),
        ])
        trims = br"""
import std;
fn trial(s:const u8[:]) {
    print(trim(trim(s)),trim_start(trim(s)),trim_end(trim(s)),
          trim_start(trim_start(s)),trim_end(trim_end(s)));
}
"""
        short = trims + br"""fn main(){
    trial("");trial(" ");trial("a");trial("\0");trial("x \t \r");
    trial("\r\t\n ");trial("\x80 \xff");trial("  a\0b  ");
}
"""
        check(path, "trim-views", short, 5, False)
        check(path, "trim-views/long", trims + br"""fn main(){
    trial("");trial(" ");trial("a");trial("\0");trial("x \t \r");
    trial("\r\t\n \x0b\x0c");trial("\x80 \xff");trial("   a\0b  ");
}
""", 5, False, witness=short)
        check(path, "failed-read", b"""
fn top(a:i64[>..]&) {
    let v=a[3];
    a.pop();a.pop();a.pop();a.pop();
    print(v);
}
fn main(){var a:i64[>..] = []; print("before"); top(a);}
""", 1, b"index out of bounds")
        # The safe substitution must still execute the checked call.
        # The store traps on the unchanged zero-length suffix.
        check(path, "trapping-store-call", b"""
import std;
fn put(s:u8[:]) { s[0]=42; }
fn run(s:u8[:]){
    let x:const u8[:]=s[..32];
    let a=hash(x);
    put(s[32..]);
    let b=hash(x);
    print(a,b);
}
fn main(){var data:u8[32]=[1;32];print("before");run(data);}
""", 1, b"index out of bounds")
        # The free-space proof is conditional on both pops succeeding.
        # Neither the first pop nor the intervening push can disappear.
        check(path, "trapping-pop-credit", b"""
fn append(a:u8[>..]&){
    a.pop_n(8);a.push(3);a.pop_n(9);
    for i in 16{a.push(7);}
    print(a);
}
fn main(){
    var a:u8[>..]=[];a.resize(14,9);
    print("before");append(a);
}
""", 1, b"pop from an empty array")
        check(path, "trapping-view-chain", b"""
fn cut(s:const u8[:])->const u8[:]{return s[2..];}
fn at(s:const u8[:])->const u8[:]{let x=cut(s);return cut(x);}
fn word(b:const u8[:])->u32{
    if b.len<4{return 0;}
    return b[0]+((b[1] as u32)<<8)+((b[2] as u32)<<16)+((b[3] as u32)<<24);
}
fn main(){
    var a:u8[16]=[3;16];
    print(word(at(a)));
    print(word(at(a[..3])));
}
""", 1, b"bounds")
        check(path, "trapping-window", b"""
fn cut(s:const u8[:],lo:i64,hi:i64)->const u8[:]{return s[lo..hi];}
fn sub(s:const u8[:],end:i64,n:i64)->const u8[:]{return cut(s,n,end)[2..];}
fn word(b:const u8[:])->u32{
    if b.len<4{return 0;}
    return b[0]+((b[1] as u32)<<8)+((b[2] as u32)<<16)+((b[3] as u32)<<24);
}
fn main(){
    var a:u8[32]=[3;32];
    print(word(sub(a,24,5)));
    print(word(sub(a[..23],24,5)));
}
""", 1, b"bounds")
        check(path, "trapping-hash-window", b"""
import std;
fn cut(s:const u8[:],lo:i64,hi:i64)->const u8[:]{return s[lo..hi];}
fn trial(a:u8[:],n:i64){
    let x=cut(a,4,36);
    let first=hash(x);
    a[36]=7;
    let last=hash(x);
    print(first,last,n);
}
fn main(){
    var a:u8[37]=[3;37];
    trial(a,1);
    trial(a[..36],2);
}
""", 1, b"bounds")
        check(path, "trapping-alias-bound", b"""
import std;
fn trial(a:const u8[:]){
    let first=hash(a);
    let part=a[2..7];
    let last=hash(a);
    print(first,last,part.len);
}
fn main(){trial("abcdefgh");trial("abc");}
""", 1, b"bounds")
        for fn in ("min", "max"):
            src = f'''import std;
fn sample(s: const u8[:]) {{
    print("before");
    let a = {fn}(s);
    let b = {fn}(s);
    print(a,b);
}}
fn main() {{ sample(""); }}
'''
            witness = src.replace('sample("")', 'sample("0123456789abcdef")')
            check(path, fn, src.encode(), 1, True, witness=witness.encode())
        check(path, "nested", b'''import std;
fn sample(s: const u8[:], t: const u8[:], n: i64) {
    for i in n {
        if i > 0 {
            let a = find(s,t);
            let b = find(s,t);
            print(a,b);
        }
    }
}
fn main() { sample("","",0); sample("abc","c",3); }
''', 1, False)


if __name__ == "__main__":
    main()
