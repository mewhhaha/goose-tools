"""Matched direct Wasm/AOT samples. Run after ./build.sh from the repository root.

With no arguments, measure every warning rule and selected manual alternatives.
Pass a rule ID for all of its workloads or a label such as shift-right/short for one.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from bench.samples import ENV, GOOSEW, TOOL, WTIME, apply_edits, collect, run

WAT = os.environ.get("WASM2WAT")

# Isolate the same growable-buffer sizes and work in each pair. The generated
# harnesses are local, stand-alone programs. Never execute a corpus entry.
def right_shift(size, count, low):
    """Use exactly the CLI edit, including the fallback for a negative limit."""
    return ("""
fn shift(a:u8[>..]&, low:i64) -> i64 {
    var i = a.len - 1;
    while i > low { a[i] = a[i-1]; i -= 1; }
    return i;
}
fn main(){
    var data:u8[>..] = [];
    data.resize(SIZE, 7);
    var total=0;
    for n in REPEATS {
        let start = START;
        data[start] = n as! u8;
        total += shift(data, start);
        total += data[start+1];
    }
    for b in data { total += b; }
    print(total);
}
""".replace("SIZE", str(size)).replace("REPEATS", str(count)).replace("START", low),
            "while i > low { a[i] = a[i-1]; i -= 1; }",
            "while i > low { a[i] = a[i-1]; if low >= 0 { a[low + 1..i].move_from(a[low..i - 1]); i = low; } else { i -= 1; } }")


def record_shift(words, size=2048, count=1024):
    """Use the same indexed shift with a packed record of known width."""
    names = "abcdefghijklmnop"[:words]
    assert 1 <= words == len(names)
    return ("""
struct Record { FIELDS }
fn shift(items:Record[>..]&, low:i64) -> i64 {
    var i = items.len - 1;
    while i > low { items[i] = items[i-1]; i -= 1; }
    return i;
}
fn main(){
    var data:Record[>..] = [];
    data.resize(SIZE, Record {INITIAL});
    var total=0;
    for n in CALLS {
        let start=n%32;
        data[start].a=n;
        total += shift(data, start);
        total += data[start+1].a;
    }
    for x in data { total += SUM; }
    print(total);
}
""".replace("FIELDS", ", ".join(k + ":i64" for k in names))
        .replace("INITIAL", ",".join(str(i + 1) for i in range(words)))
        .replace("SUM", "+".join("x." + k for k in names))
        .replace("SIZE", str(size)).replace("CALLS", str(count)),
        "while i > low { items[i] = items[i-1]; i -= 1; }",
        "while i > low { items[i] = items[i-1]; if low >= 0 { items[low + 1..i].move_from(items[low..i - 1]); i = low; } else { i -= 1; } }")


def known_shift(width, grow, signed, count=2097152):
    """Single fixed upper index, two storage kinds and two limit forms."""
    init = "var a:u8[>..] = []; a.resize(66,7);" if grow else "var a:u8[66] = [7; 66];"
    body = "while i > low { a[i] = a[i-1]; i -= 1; }"
    if signed:
        edit = ("while i > low { a[i] = a[i-1]; if low >= 0 { "
                "a[low + 1..i].move_from(a[low..i - 1]); i = low; } else { i -= 1; } }")
    else:
        body = body.replace("low", "0")
        edit = "if i > 0 { a[i] = a[i-1]; a[1..i].move_from(a[0..i - 1]); i = 0; }"
    return (f"""fn move(low:i64) {{
    {init}
    var total=0;
    for n in {count} {{
        a[0] = n as! u8;
        var i = {width};
        {body}
        total += a[1];
        total += i;
    }}
    for v in a {{ total+=v; }}
    print(total);
}}
fn main() {{move(0);}}
""", body, edit)


def left_shift(size, count, start):
    return ("""
fn shift(data: u8[:], at: i64) {
    for i in at + 1..data.len { data[i - 1] = data[i]; }
}
fn main() {
    var data: u8[>..] = [];
    data.resize(SIZE, 7);
    var total = 0;
    for n in REPEATS {
        data[LAST] = (n+1) as! u8;
        shift(data[..], START);
        total += data[PREVIOUS];
    }
    for b in data { total += b; }
    print(total);
}
""".replace("SIZE", str(size)).replace("LAST", str(size - 1))
        .replace("PREVIOUS", str(size - 2)).replace("REPEATS", str(count)).replace("START", start),
        "for i in at + 1..data.len { data[i - 1] = data[i]; }",
        "if at + 1 < data.len { let i = at + 1; data[i - 1] = data[i]; data[i..data.len - 1].move_from(data[i + 1..]); }")


def limited_shift(width, kind, n=2097152):
    """Compare ranges and counts with a statically limited upper length."""
    capacity = width + 1
    assert width >= 1 and kind in ("range", "count", "offset")
    signature = f"data: u8[..{capacity}]&"
    call = "shift(data)"
    if kind == "offset":
        signature += ", at: i64"
        call = "shift(data, 0)"
        body = "for i in at + 1..data.len { data[i - 1] = data[i]; }"
        edit = ("if at + 1 < data.len { let i = at + 1; data[i - 1] = data[i]; "
                "data[i..data.len - 1].move_from(data[i + 1..]); }")
    else:
        body = ("for i in 1..data.len { data[i - 1] = data[i]; }" if kind == "range" else
                "for i in data.len - 1 { data[i] = data[i + 1]; }")
        edit = "if data.len > 1 { data[..data.len - 1].move_from(data[1..]); }"
    return (f"""fn shift({signature}) {{
    {body}
}}
fn main() {{
    var data: u8[..{capacity}] = [];
    data.resize({capacity}, 7);
    var total=0;
    for n in {n} {{
        data[{width}] = (n+1) as! u8;
        {call};
        total += data[{width-1}];
    }}
    for v in data {{ total+=v; }}
    print(total);
}}
""", body, edit)


def indexed_conversion(size, count):
    return ("""
fn main() {
    let start = 1;
    var dst: u16[>..] = [];
    var src: u8[>..] = [];
    src.resize(SIZE, 97);
    var total = 0;
    for n in REPEATS {
        dst.clear();
        dst.push(7);
        src[INDEX] = (n + 1) as! u8;
        for i in start..src.len { dst.push(src[i]); }
        for b in dst { total += b; }
    }
    print(total);
}
""".replace("SIZE", str(size)).replace("REPEATS", str(count))
         .replace("INDEX", "n" if count <= size else f"n%{size}"),
         "for i in start..src.len { dst.push(src[i]); }",
         "let base = dst.len; dst.resize(base + src.len - start, 0); "
         "for i in start..src.len { dst[base + i - start] = src[i]; }")


def query(first, second, result, replacement, *, suffix=False):
    """Change the last byte, or the first byte for a suffix, on alternating calls."""
    source = """
import std;
fn widen(value: u8) -> i64 { return value; }
fn read_pair(s: const u8[:], t: const u8[:], q: u8) -> i64 {
    let a = FIRST;
    let b = SECOND;
    return RESULT;
}
fn main() {
    var s: u8[>..] = [];
    var t: u8[>..] = [];
    s.resize(65536, 97);
    t.resize(65536, 97);
    var total = 0;
    for i in 96 {
        s[EDGE] = (96+i%2) as! u8;
        total += read_pair(s, t, 96);
    }
    print(total);
}
""".replace('FIRST', first).replace('SECOND', second).replace('RESULT', result)
    return (source.replace('EDGE', '0' if suffix else '65535'),
            f"let b = {second};", f"let b = {replacement};")


def tail(guard, old, new):
    source = """
fn release(data: u8[>..]&) {
    ACTION
}
fn main() {
    var s: u8[>..] = [];
    var total = 0;
    for i in 524288 {
        s.push(i as! u8);
        total += s[0];
        release(s);
        total += s.len;
    }
    print(total);
}
"""
    statement = f"data.{old};"
    if guard:
        statement = "if data.len > 0 { " + statement + " }"
    return (source.replace("ACTION", statement), old, new)


def scattered_word(size):
    """Same two lanes, with a different strided address window."""
    old = "b[0] + ((b[1] as u16) << 8)"
    code = """
fn word(b: const u8[:]) -> u16 {
    if b.len < 2 { return 0; }
    return READ;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(131080, 13);
    var total = 3;
    for it in 4194304 {
        let k = (it*89) & MASK;
        let v = word(data[k..]);
        total += (v&16383) as! i64;
    }
    print(total);
}
"""
    src = code.replace("READ",old).replace("MASK",str(size-1))
    return src, old, old.replace(" + ", " | ")


def load_word(op):
    """Observe the same unaligned 64-bit load, changing only the consumer."""
    old = "b[0]" + "".join(f" + ((b[{i}] as u64) << {8*i})" for i in range(1,8))
    return ("""
fn word(b: const u8[:]) -> u64 {
    if b.len < 8 { return 0; }
    return READ;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(8192, 13);
    var total = 0;
    for i in 2097152 {
        let v = word(data[61..]);
        total += (v % MOD) as! i64;
    }
    print(total);
}
""".replace("READ", old).replace("MOD", str(op)), old, old.replace(" + ", " | "))


def lookup_word(mask):
    """A runtime divisor several operations after the original index."""
    source, old, new = load_word(256)
    init = """var slot: u64[256] = [11; 256];
    for z in 256 { slot[z] = ((z + 17) * 81721) as u64; }
    var total = 0;"""
    op = "& 511" if mask else "/ ((i % 113 + 1) as u64)"
    return (source.replace("var total = 0;", init)
            .replace("v % 256", "slot[(v & 255) as! i64] " + op), old, new)


def load_consumer(same):
    """The same store and consumer in two calls. Only one holds the word."""
    source, old, new = load_word(256)
    storage = """
struct Cell { word: u64 }
fn set(x: u64, cell: Cell&) { cell.word = x; }
"""
    use = """
        set(v, loaded);
        set(i as u64, other);
        total += ((loaded.word % FIRST) + (other.word % SECOND)) as! i64;"""
    use = use.replace("FIRST", "251" if same else "256").replace("SECOND", "256" if same else "251")
    return (storage + source.replace("var total = 0;", "var total = 0; var loaded = Cell {0}; var other = Cell {0};")
            .replace("        total += (v % 256) as! i64;", use), old, new)


def load_through_view(offset):
    """Overlap in the caller even though the writer uses a different name."""
    old = "b[0] + (b[1] as u32)*256 + (b[2] as u32)*65536 + (b[3] as u32)*16777216"
    new = "b[0] | ((b[1] as u32) << 8) | ((b[2] as u32) << 16) | ((b[3] as u32) << 24)"
    return ("""
fn word(b: const u8[:]) -> u32 {
    if b.len < 4 { return 0; }
    return READ;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(64, 13);
    let view = data[1..];
    var total: u32 = 0;
    for i in 2097152 {
        view[OFFSET] = i as! u8;
        total ^= word(data[2..]);
        total ^= view[OFFSET];
    }
    print(total);
}
""".replace("READ", old).replace("OFFSET", str(offset)), old, new)


def load_returned(offset):
    """Project the same two ranges through separate direct returns."""
    src, old, new = load_through_view(offset)
    defs = """
fn writer(s: u8[:]) -> u8[:] { return s[1..]; }
fn reader(s: const u8[:]) -> const u8[:] { return s[2..]; }
"""
    return (defs + src.replace("data[1..]", "writer(data)")
            .replace("word(data[2..])", "word(reader(data))"), old, new)


def load_named(offset):
    """Return both views through local bindings and another call."""
    src, old, new = load_returned(offset)
    reader = """fn cut(s: const u8[:]) -> const u8[:] { return s[1..]; }
fn reader(s: const u8[:]) -> const u8[:] { let tail = cut(s); return cut(tail); }"""
    writer = "fn writer(s: u8[:]) -> u8[:] { let view = s[..]; return view[1..]; }"
    return (src.replace("fn reader(s: const u8[:]) -> const u8[:] { return s[2..]; }", reader)
            .replace("fn writer(s: u8[:]) -> u8[:] { return s[1..]; }", writer), old, new)


def load_window(offset):
    """Pass the two byte offsets to bounds-checked slice helpers."""
    src, old, new = load_through_view(offset)
    defs = """
fn writer(s: u8[:], lo: i64) -> u8[:] { return s[lo..]; }
fn cut(s: const u8[:], lo: i64, hi: i64) -> const u8[:] { return s[lo..hi]; }
fn reader(s: const u8[:], end: i64, start: i64) -> const u8[:] {
    let v = cut(s, start, end);
    return v[1..];
}
"""
    return (defs + src.replace("data[1..]", "writer(data,1)")
            .replace("word(data[2..])", "word(reader(data,32,1))"), old, new)


def narrow_views():
    """Disjoint intervals in the same growable array, both returned."""
    old = "b[0] + ((b[1] as u16) << 8)"
    return ("""
fn reader(b: const u8[:]) -> const u8[:] { return b[8..64]; }
fn writer(b: u8[:]) -> u8[:] { let x = b[2..]; return x[1..]; }
fn word(b: const u8[:]) -> u16 {
    if b.len < 2 { return 0; }
    return READ;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(8192,13);
    let dst = writer(data);
    let src = reader(data);
    var total = 0;
    for it in 4194305 {
        dst[4] = it as! u8;
        total += word(src) & 255;
        total += dst[4];
    }
    print(total);
}
""".replace("READ",old), old, old.replace(" + ", " | "))


def packed_word(index):
    """Two distinct inline byte arrays, optionally one page apart."""
    old = "b[0] + ((b[1] as u16) << 8)"
    new = "b[0] | ((b[1] as u16) << 8)"
    return ("""
struct Packet { a: u8[4096], b: u8[4096] }
struct Frame { tag: u8, pair: Packet }
fn word(b: const u8[:]) -> u16 {
    if b.len < 2 { return 0; }
    return READ;
}
fn main() {
    var p = Frame { tag: 3, pair: Packet { a: [9; 4096], b: [5; 4096] } };
    var total = 0;
    for i in 2097152 {
        p.pair.b[INDEX] = i as! u8;
        let x = word(p.pair.a[1..]);
        total += (x & 255) as! i64;
        total += p.pair.b[INDEX];
    }
    print(total);
}
""".replace("READ", old).replace("INDEX", str(index)), old, new)


def two_starts(reverse):
    # The boundary can fail on the first byte. The other start compares
    # all 128. Keep the two searches separate in these repeated cases.
    first, second, fix, seed = (
        ("rfind(s,t)", "ends_with(s,t)", "a >= 0 && a + t.len == s.len", "t[0]=98;")
        if reverse else ("find(s,t)", "starts_with(s,t)", "a == 0", ""))
    source = f"""
import std;
fn pair(s:const u8[:],t:const u8[:])->i64{{
    let a={first};
    let b={second};
    return a+(if b{{3}}else{{0}});
}}
fn main(){{
    var s:u8[>..]=[];s.resize(129,97);
    var t:u8[>..]=[];t.resize(128,97);
    var total=0;
    for it in 393216{{
        s[0]=98;{seed}
        total+=pair(s,t);
    }}
    print(total);
}}"""
    return source, "let b="+second, "let b="+fix


def early_match():
    source, old, new = query("position(s,q)", "contains(s,q)", HIT, "a >= 0")
    return (source.replace("in 96", "in 1048576")
            .replace("65536, 97", "64, 96")
            .replace("s[65535]", "s[63]"), old, new)


BOTH = "(if a { 1 } else { 0 }) + (if b { 3 } else { 0 })"
HIT = "a + (if b { 3 } else { 0 })"
NUMBER = "widen(a) + widen(b)"


def early_exit(byte):
    if byte:
        s, old, new = query("position(s,q) >= 0", "contains(s,q)", "if a && b { 1 } else { 0 }", "a")
    else:
        s, old, new = query("rfind(s,t)", "ends_with(s,t)", HIT, "a >= 0 && a + t.len == s.len")
    return (s.replace("in 96", "in 2097152").replace("s[65535]", "s[0]")
            .replace("s.resize(65536, 97)", "s.resize(2, 96)")
            .replace("t.resize(65536, 97)", "t.resize(5, 97)"), old, new)


def spent_fill(n):
    """Keep the live prefix and account for a push since the last pop."""
    old = f"for x in {n}{{s.push(71);}}"
    src = f"""
fn build(input:u16[{n}],k:i64)->i64{{
  var s:u16[>..]=[];s.resize({n+4},21);s.pop_n({n+1});s.push(1);
  {old}
  return s.len+s[k%{n}]+s[s.len-1];
}}
fn main(){{
    var t:u16[{n}]=[13;{n}];
    var total=0;
    for k in {3145728//n}{{
      t[k%{n}]=k as! u16;
      total+=build(t,k);
    }}
    print(total);
}}"""
    return src, old, f"s.resize(s.len + {n}, 71);"


def net_fill():
    src, old, new = spent_fill(64)
    return (src.replace("s.pop_n(65);s.push(1);",
                        "s.pop_n(32);s.push(1);s.pop_n(33);"), old, new)


def checked_space(copy, guarded=False):
    """Vary the live prefix and read both sides of the bulk operation."""
    old = "for x in data { a.push(x); }" if copy else "for i in 16 { a.push(5); }"
    src = f"""
fn add(a:u8[..]&,data:u8[16]){{
    assert(a.cap-a.len>17);
    a.append("az");
    {old}
}}
fn main(){{
    var t:u8[..]=[..20];
    var data:u8[16]=[12;16];
    var total=3;
    for it in 262144{{
        t.clear();
        t.push((it%127) as! u8);
        if it%2==1{{t.push(91);}}
        data[it%16]=(it%97) as! u8;
        add(t,data);
        total+=t[0]+t[t.len-1]+t.len;
    }}
    print(total);
}}"""
    if guarded:
        # Keep the same distribution of accepted and rejected prefixes.
        src = src.replace("assert(a.cap-a.len>17);", "if a.len+18>a.cap{return;}")
        src = src.replace("t.push(91);", "t.resize(3,91);")
    return src, old, "a.append(data);" if copy else "a.resize(a.len + 16, 5);"


def partial_append():
    old = "for x in input { out.push(x); }"
    src = f"""
fn join(input:u8[1024],i:i64)->i64 {{
    var out:u8[..]=[..1032];
    out.resize(8,19);
    {old}
    return out.len + out[7] + out[i%1024 + 8] + out[1031];
}}
fn main() {{
    var t:u8[1024]=[3;1024];
    var total=0;
    for i in 8192 {{
        t[i%1024]=i as! u8;
        total+=join(t,i);
    }}
    print(total);
}}
"""
    return src, old, "out.append(input);"


def frequent_hits(original, alternative):
    # Replacing the guard can grow even on a hit. Observe logical values
    # here. differential.py checks the difference in slot counts too.
    return ("""
import std;
import dictionary;
fn main() {
    var d = dictionary<i64,i64>{};
    for j in 5 { d.insert(j,3); }
    for i in 524288 { let k = i%5; ACTION }
    print(d.count,d.get(0));
}
""".replace("ACTION", original), original, alternative)


def scan_around_store(initial, stable=False):
    """Keep the gap identical. Hit immediately or inspect at least five bytes."""
    code = """
import std;
fn put(s: u8[:], c: u8) { s[0] = c; }
fn probe(z: u8[:], q: u8) -> i64 {
    let x: const u8[:] = z[4..68];
    let a = position(x, q);
    put(z, q);
    let b = position(x, q);
    return a + 3*b;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(80, 1);
    var total = 0;
    for it in 524288 {
        data[9] = (1 + it%2) as! u8;
        total += probe(data, TARGET);
        total += data[0];
    }
    print(total);
}
"""
    src = code.replace("TARGET", "1" if initial else "2")
    if stable:
        # Keep the varying write, just beyond the end of the search.
        src = src.replace("data[9]", "data[68]")
    return src, "let b = position(x, q);", "let b = a;"


def adjacent_max(length):
    """Change one of the first four bytes on each visit, with no store between calls."""
    source = """
import std;
fn widen(x: u8) -> i64 { return x; }
fn probe(z: u8[:], q: u8) -> i64 {
    let x: const u8[:] = z[4..END];
    let tail = z[1..];
    let a = max(x);
    let b = max(x);
    return widen(a) + 3*widen(b);
}
fn main() {
    var buf: u8[>..] = [];
    buf.resize(CAPACITY, 2);
    var total = 0;
    for it in 1048576 {
        buf[4+(it&3)] = ((it*1747+173)&255) as! u8;
        total += probe(buf, (1+it%2) as! u8);
        total += buf[0]+buf[1]+buf[2]+buf[3]+buf[END]+buf[AFTER];
    }
    print(total);
}
"""
    src = source.replace("END", str(length+4)).replace("AFTER", str(length+5))
    return src.replace("CAPACITY", str(length+14)), "let b = max(x);", "let b = a;"


def minimum_around_stores(length):
    """Keep the saved value live across two helpers. Vary the first comparison."""
    code = """
import std;
fn put(s: u8[:], c: u8) { s[0] = c; }
fn idx(s: u8[:], k: i64, c: u8) { s[k+1] = c; }
fn widen(x: u8) -> i64 { return x; }
fn probe(z: u8[:], q: u8) -> i64 {
    let x: const u8[:] = z[4..END];
    let tail = z[1..];
    let a = min(x);
    put(tail, q);
    idx(z, LAST, q);
    let b = min(x);
    return widen(a) + 3*widen(b);
}
fn main() {
    var buf: u8[>..] = [];
    buf.resize(64, 1);
    var total = 0;
    for it in 1048576 {
        buf[4] = (1 + it%2) as! u8;
        total += probe(buf, (1 + it%2) as! u8);
        total += buf[0] + buf[1] + buf[2] + buf[3] + buf[END] + buf[AFTER];
    }
    print(total);
}
"""
    src = code.replace("END", str(length+4)).replace("AFTER", str(length+5)).replace("LAST", str(length+3))
    return src, "let b = min(x);", "let b = a;"


def hash_around_stores(calls):
    helper = "fn stamp(a:u8[:],b:u8[:],q:u8){ a[0]=q; b[1]=q; }" if calls else ""
    stores = "stamp(data[1..],data[8193..],q);" if calls else "data[1]=q;\n    data[8194]=q;"
    return ("""
import std;
HELPER
fn pair(data:u8[:], q:u8) -> i64 {
    let v:const u8[:]=data[2..8194];
    let a=hash(v);
    STORES
    let b=hash(v);
    return ((a%257) as! i64) + ((b%239) as! i64);
}
fn main(){
    var data:u8[>..]=[];data.resize(8195,97);
    var total=0;
    for i in 4096 {
        data[2]=i as! u8;
        total+=pair(data,i as! u8);
        total+=data[1];
        total+=data[8194];
    }
    print(total);
}
""".replace("HELPER\n", helper+"\n" if helper else "").replace("STORES", stores),
            "let b=hash(v);", "let b=a;")


def returned_hash(width):
    """Same retained store, both hash results feed a remainder."""
    src, old, new = hash_around_stores(False)
    helper = """
fn cut(s:const u8[:],lo:i64,hi:i64)->const u8[:]{return s[lo..hi];}
fn drop(s:const u8[:],n:i64)->const u8[:]{return s[n..];}
"""
    src = (src.replace("fn pair(", helper+"fn pair(")
           .replace("let v:const u8[:]=data[2..8194];", "let v=drop(cut(data,1,8194),1);")
           .replace("8194",str(width+2)).replace("8195",str(width+3))
           .replace("for i in 4096", "for i in 131072"))
    return src, old, new


PAIRS = {
    "dictionary-seen/hits": frequent_hits(
        "if d.contains(k) {continue;} d.insert(k,3);", "if !d.insert(k,3) {continue;}"),
    "dictionary-insert-missing/hits": frequent_hits(
        "if !d.contains(k) {d.insert(k,3);}", "d.get_or_insert(k,3);"),
    "byte-pushes/pair": ("""
fn encode(dst: u8[>..]&) {
    dst.push(121); dst.push(122);
}
fn main() {
    var dst: u8[>..] = [];
    var total = 0;
    for i in 1048576 {
        dst.clear();
        encode(dst);
        total += dst.len + dst[0] + dst[1];
    }
    print(total);
}
""", "dst.push(121); dst.push(122);", "dst.append([121,122]);"),
    "bounded-fill/saved": ("""
fn fill(out:i64[>..]&,v:i64){
    out.pop_n(64);
    for i in 3..67{out.push(v);}
}
fn main(){
    var out:i64[>..]=[];out.resize(67,3);
    var total=3;
    for it in 131072{
        fill(out,it);
        total+=out[0]+out[out.len-1]+out.len;
    }
    print(total);
}""", "for i in 3..67{out.push(v);}", "out.resize(out.len + 64, v);"),
    "bounded-fill/rebound": ("""
struct View{v:const u8[:]}
fn fill(out:u8[..64]&,value:u8) {
    assert(out.cap-out.len>=64);
    for j in 64{out.push(value);}
}
fn main(){
    var a:u8[..64]=[];
    var b:u8[16]=[3;16];
    var c:u8[16]=[5;16];
    var total=3;
    for it in 131072{
        a.clear();
        let k=it%2;
        let h=[View{b[..]},View{c[..]}];
        c[it%16]=it as! u8;
        h[k].v=c[1..];
        fill(a,it as! u8);
        total+=a[it%64]+h[k].v[k]+a.len;
    }
    print(total);
}""", "for j in 64{out.push(value);}", "out.resize(out.len + 64, value);"),
    "bounded-fill/spent": spent_fill(65),
    "bounded-fill/net-pops": net_fill(),
    "bounded-fill/spent-short": spent_fill(9),
    "bounded-fill/asserted": checked_space(False),
    "bounded-append/asserted": checked_space(True),
    "bounded-fill/guarded": checked_space(False, guarded=True),
    "bounded-append/guarded": checked_space(True, guarded=True),
    "bounded-append/saved-slice": ("""
fn consume(s:const u8[:])->i64{
    let view:const u8[:]=s[3..19];
    var out:u8[..20]=[];out.clear();
    for i in view.len{out.push(view[i]);}
    return out.len+out[0]+out[out.len-1];
}
fn outer(s:const u8[:])->i64{return consume(s);}
fn main(){
    var s:u8[>..]=[];s.resize(25,2);
    var total=3;
    for it in 131072{s[18]=(it%83) as! u8;total+=outer(s);}
    print(total);
}""", "for i in view.len{out.push(view[i]);}", "out.append(view);"),
    "bounded-append/reclaim-slice": ("""
fn main(){
    var s:i64[>..]=[];s.resize(17,2);var out:i64[>..]=[];
    var total=3;
    for it in 131072{
        s[7]=it%83;let view:const i64[:]=s[0..8];
        out.resize(10,3);out.pop_n(8);
        for i in view.len{out.push(view[i]);}
        total+=out.len+out[0]+out[out.len-1];
    }
    print(total);
}""", "for i in view.len{out.push(view[i]);}", "out.append(view);"),
    # A bulk copy of seven words here has been slower on Linux Wasm.
    "bounded-append/short-words": ("""
fn update(out:i64[..11]&,data:i64[7]){
    assert(out.cap-out.len>=7);
    for x in data{out.push(x);}
}
fn main(){
    var t:i64[..11]=[];var data:i64[7]=[12;7];
    var total=3;
    for it in 262144{
        t.clear();
        t.push(it%127);
        if it%2==1{t.push(91);}
        data[it%7]=it%97;
        update(t,data);
        total+=t[0]+t[t.len-1]+t.len;
    }
    print(total);
}""", "for x in data{out.push(x);}", "out.append(data);"),
    "bounded-append/value-path": ("""
fn update(out:u16[..19]&,data:u16[16])->i64{
    let observed=&data;
    assert(out.cap-out.len>=16);
    for i in 0..data.len{out.push(data[i]);}
    return observed[0]+observed[15];
}
fn via(data:u16[16],dst:u16[..19]&)->i64{return update(dst,data);}
fn main(){
    var t:u16[..19]=[];
    var total=3;
    for it in 262144{
        t.clear();
        t.push((it%127) as! u16);
        if it%2==1{t.push(91);}
        total+=via([12;16],t);
        total+=t[0]+t[t.len-1]+t.len;
    }
    print(total);
}""", "for i in 0..data.len{out.push(data[i]);}", "out.append(data);"),
    "bounded-append/partial": partial_append(),
    "bounded-append/indexed": ("""
fn build(data:u16[17],round:i64)->i64{
    var a:u16[..18]=[];a.push(65535);
    for i in 0..data.len { a.push(data[i]); }
    return a.len+a[round%17+1]+a[17];
}
fn main(){
    var data:u16[17]=[431;17];var total=0;
    for it in 262144{
        data[it%17]=it as! u16;
        total+=build(data,it);
    }
    print(total);
}
""", "for i in 0..data.len { a.push(data[i]); }", "a.append(data);"),
    "wide-byte-load/narrow-choice": ("""
struct Holder { x: i64, y: i64 }
fn word(b: const u8[:]) -> u32 {
    if b.len < 2 { return 0; }
    return b[0] + ((b[1] as u32) << 8);
}
fn read(b: const u8[:], s: i64) -> i64 {
    let v = word(b);
    var h = Holder {s, s};
    if (v & 1) == 0 { h.x = s + 27; }
    return h.x % 128;
}
fn main() {
    var data: u8[>..] = [];
    data.append("SEED");
    var total = 0;
    for it in 8388608 { total += read(data[71+it%2..], it); }
    print(total);
}
""".replace("SEED", "ab"*128), "b[0] + ((b[1] as u32) << 8)", "b[0] | ((b[1] as u32) << 8)"),
    "wide-byte-load/remainder": load_word(251),
    "wide-byte-load/lookup-divide": lookup_word(False),
    "wide-byte-load/lookup-mask": lookup_word(True),
    "wide-byte-load/mask": load_word(256),
    "wide-byte-load/field-mask": load_consumer(False),
    "wide-byte-load/field-divide": load_consumer(True),
    "wide-byte-load/page-offset": ("""
fn word(b: const u8[:]) -> u16 {
    if b.len < 2 { return 0; }
    return b[0] + ((b[1] as u16) << 8);
}
fn put(z: u8[:], v: u8) { z[0] = v; }
fn main() {
    var b: u8[>..] = [];
    b.resize(16384,17);
    let tail = b[8191..];
    var total = 0;
    for i in 2097152 {
        put(tail, i as! u8);
        let x = word(b[4095..]);
        total += (x & 255) as! i64;
        total += tail[0];
    }
    print(total);
}
""", "b[0] + ((b[1] as u16) << 8)", "b[0] | ((b[1] as u16) << 8)"),
    "wide-byte-load/small-window": scattered_word(256),
    "wide-byte-load/scattered": scattered_word(131072),
    "wide-byte-load/view-overlap": load_through_view(1),
    "wide-byte-load/view-adjacent": load_through_view(5),
    "wide-byte-load/returned-overlap": load_returned(1),
    "wide-byte-load/returned-adjacent": load_returned(5),
    "wide-byte-load/named-overlap": load_named(1),
    "wide-byte-load/named-adjacent": load_named(5),
    "wide-byte-load/window-overlap": load_window(1),
    "wide-byte-load/window-adjacent": load_window(5),
    "wide-byte-load/paired-views": narrow_views(),
    "wide-byte-load/packed-page": packed_word(1),
    "wide-byte-load/packed-neighbor": packed_word(3),
    "reuse-membership/early": early_match(),
    "reuse-byte-test/early": early_exit(True),
    "reuse-suffix/too-long": early_exit(False),
    "duplicate-boundary/literals": ("""
import std;
fn widen(value:u8)->i64{return value;}
fn run(s:const u8[:],t:const u8[:],q:u8)->i64{
    let a=starts_with(s,t);
    let b=starts_with(s,t);
    return (if a { 1 } else { 0 }) + (if b { 3 } else { 0 });
}
fn main(){
    var s:u8[>..]=[];s.resize(1,0);
    var t:u8[>..]=[];t.resize(1,0);
    var total=3;
    for it in 1048576{
        total+=run("a","a",96);
    }
    print(total);
}
""", "let b=starts_with(s,t);", "let b=a;"),
    "duplicate-boundary/too-long": ("""
import std;
fn run(s:const u8[:],t:const u8[:])->i64{
    let prev=ends_with(s,t);let next=ends_with(s,t);
    return (if prev{1}else{0})+(if next{3}else{0});
}
fn main(){
    var total=3;
    for it in 493447{total+=run("aaaaaaaaaaaaaaaa","aaaaaaaaaaaaaaaaa");}
    print(total);
}
""", "let next=ends_with(s,t);", "let next=prev;"),
    "duplicate-boundary": query("starts_with(s,t)", "starts_with(s,t)", BOTH, "a"),
    "duplicate-reduction": query("min(s)", "min(s)", NUMBER, "a"),
    "duplicate-scan/early-store": scan_around_store(True),
    "duplicate-scan/late-store": scan_around_store(False),
    "duplicate-scan/stable-store": scan_around_store(False, stable=True),
    "duplicate-reduction/short-min": minimum_around_stores(7),
    "duplicate-reduction/short-max": adjacent_max(4),
    "duplicate-reduction/adjacent-max": adjacent_max(24),
    "duplicate-reduction/min-calls": minimum_around_stores(24),
    "duplicate-hash/forwarded": ("""
import std;
fn put(s:u8[:],i:i64,v:u8){s[i]=v;}
fn emit(v:u8,s:u8[:],i:i64){put(s[3..],i,v);}
fn relay(s:u8[:],i:i64,v:u8){emit(v,s[2..],i);}
fn update(z:u8[:],k:i64,q:u8)->i64{
    let key:const u8[:]=z[16..48];
    let a=hash(key);
    relay(z[2..],8*(k&9),q);
    let b=hash(key);
    return ((a%257) as! i64)+((b%239) as! i64);
}
fn main(){
    var z:u8[>..]=[];z.resize(80,83);
    var total=3;
    for it in 131072{
        z[16+it%32]=it as! u8;
        let k=it*37-113;
        total+=update(z,k,(it*17+2) as! u8);
        total+=z[7+8*(k&9)];
    }
    print(total);
}""", "let b=hash(key);", "let b=a;"),
    "duplicate-hash/subview": ("""
import std;
fn cut(s:const u8[:],lo:i64,hi:i64)->const u8[:]{return s[lo..hi];}
fn update(z:u8[:],q:u8)->i64{
    let base=cut(z,2,41);
    let left=base[4..36];
    let a=hash(left);
    z[5]=q;
    let tail=base[1..37];
    let right=tail[3..35];
    let b=hash(right);
    return ((a%257) as! i64)+((b%239) as! i64);
}
fn main(){
    var z:u8[>..]=[];z.resize(43,83);
    var total=3;
    for it in 131072{
        z[6+it%32]=it as! u8;
        total+=update(z,(it*17+2) as! u8);
        total+=z[5];
    }
    print(total);
}""", "let b=hash(right);", "let b=a;"),
    "duplicate-hash/tile": ("""
import std;
fn update(z:u8[:],r:i64,col:i64,q:u8)->i64{
    let key:const u8[:]=z[16..48];
    let a=hash(key);
    z[5+43*(r%3)+(col&7)]=q;
    let b=hash(key);
    return ((a%257) as! i64)+((b%239) as! i64);
}
fn main(){
    var z:u8[>..]=[];z.resize(99,83);
    var total=3;
    for it in 131072{
        z[16+it%32]=it as! u8;
        let r=it*37-113;
        let col=it*19-701;
        total+=update(z,r,col,(it*17+2) as! u8);
        total+=z[5+43*(r%3)+(col&7)];
    }
    print(total);
}""", "let b=hash(key);", "let b=a;"),
    "duplicate-hash/sparse": ("""
import std;
fn update(z:u8[:],k:i64,q:u8)->i64{
    let key:const u8[:]=z[16..48];
    let a=hash(key);
    z[7+8*(k&9)]=q;
    let b=hash(key);
    return ((a%257) as! i64)+((b%239) as! i64);
}
fn main(){
    var z:u8[>..]=[];z.resize(80,83);
    var total=3;
    for it in 131072{
        z[16+it%32]=it as! u8;
        let k=it*37-113;
        total+=update(z,k,(it*17+2) as! u8);
        total+=z[7+8*(k&9)];
    }
    print(total);
}""", "let b=hash(key);", "let b=a;"),
    "duplicate-hash/strided": ("""
import std;
fn update(z:u8[:],k:i64,q:u8)->i64{
    let key:const u8[:]=z[49..74];
    let a=hash(key);
    z[3*(k%17)]=q;
    let b=hash(key);
    return ((a%257) as! i64)+((b%239) as! i64);
}
fn main(){
    var z:u8[>..]=[];z.resize(80,83);
    var total=3;
    for it in 131072{
        z[49+it%25]=it as! u8;
        let k=it*37-113;
        total+=update(z,k,(it*17+2) as! u8);
        total+=z[3*(k%17)];
    }
    print(total);
}""", "let b=hash(key);", "let b=a;"),
    "duplicate-hash/disjoint": hash_around_stores(False),
    "duplicate-hash/calls": hash_around_stores(True),
    "duplicate-hash/window": returned_hash(32),
    "duplicate-hash/short-window": returned_hash(24),
    "duplicate-hash": query("hash(s)", "hash(s)", "widen(a as! u8) + widen(b as! u8)", "a"),
    "duplicate-comparison": query("compare(s,t)", "compare(s,t)", "a + b*3", "a"),
    "duplicate-membership": query("contains(s,q)", "contains(s,q)", BOTH, "a"),
    "duplicate-membership/selected-remainder": ("""
import std;
fn call(s: const u8[:], q: u8) -> i64 {
    let a = contains(s,q);
    let b = contains(s,q);
    return (if a {127}else{105})%257 + (if b {127}else{105})%241;
}
fn main() {
    var s: u8[>..] = [];
    s.resize(16,97);
    var total = 0;
    for i in 1048576 {
        s[0] = (97 + (i&1)) as! u8;
        total += call(s,97);
    }
    print(total);
}
""", "b = contains(s,q)", "b = a"),
    "reuse-membership": query("position(s,q)", "contains(s,q)", HIT, "a >= 0"),
    "reuse-prefix": query("find(s,t)", "starts_with(s,t)", HIT, "a == 0"),
    "reuse-suffix": query("rfind(s,t)", "ends_with(s,t)", HIT, "a >= 0 && a + t.len == s.len", suffix=True),
    "reverse-comparison": query("compare(s,t)", "compare(t,s)", "a + b*3", "-a"),
    "reuse-prefix-test": query("starts_with(s,t)", "find(s,t) != 0", BOTH, "!a"),
    "reuse-prefix-test/adjacent": ("""
import std;
fn pair(s:const u8[:],t:const u8[:])->i64{
    let a=find(s,t)==0;
    let b=starts_with(s,t);
    return (if a {1}else{0})+(if b {3}else{0});
}
fn main(){
    var buf:u8[>..]=[];buf.resize(159,97);
    var pat:u8[>..]=[];pat.resize(38,97);
    var total=0;
    for it in 393216{
        buf[3]=(98+it%2) as! u8;
        total+=pair(buf[2..152],buf[3..41]);
    }
    print(total);
}
""", "find(s,t)==0;\n    let b=starts_with(s,t)", "starts_with(s,t);\n    let b=a"),
    "reuse-byte-test": query("contains(s,q)", "position(s,q) < 0", BOTH, "!a"),
    "repeat-trim": ("""
import std;
fn length(s: const u8[:]) -> i64 {
    let clean = trim_start(trim(s));
    return clean.len;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(12, 97);
    var total = 0;
    for i in 393216 {
        data[0] = (32+i%2) as! u8;
        total += length(data);
    }
    print(total);
}
""", "trim_start(trim(s))", "trim(s)"),
    "repeat-trim/whitespace": ("""
import std;
fn cut(s:const u8[:])->i64{
    let v=trim_end(trim_end(s));
    return v.len;
}
fn main(){
    var data:u8[>..]=[];data.resize(9,32);
    var total=0;
    for it in 786432 {
        total+=cut(data)+it;
    }
    print(total);
}
""", "trim_end(trim_end(s))", "trim_end(s)"),
    "guarded-pop": ("""
fn release(data: u8[>..]&) {
    if data.len >= 4 { data.resize(data.len - 1); data.pop(); data.pop(); data.pop(); }
}
fn main() {
    var s: u8[>..] = [];
    var total = 0;
    for i in 524288 {
        s.resize(4,i as! u8);
        total += s[0];
        release(s);
        total += s.len;
    }
    print(total);
}
""", "resize(data.len - 1); data.pop(); data.pop(); data.pop();", "pop_n(4);"),
    "guarded-pop/rare": ("""
fn release(data: u8[>..]&) {
    if data.len >= 4 { data.pop(); data.pop(); data.pop(); data.pop(); }
}
fn main() {
    var s: u8[>..] = [];
    var total = 0;
    for i in 524288 {
        s.resize((i%32)*4/31,i as! u8);
        release(s);
        total += s.len + i;
    }
    print(total);
}
""", "pop(); data.pop(); data.pop(); data.pop();", "pop_n(4);"),
    "guarded-pop/single": tail(True, "resize(data.len - 1)", "pop_n(1)"),
    "resize-zero": ("""
fn main() {
    var data: u8[>..] = [];
    var total = 0;
    for i in 2097152 {
        data.clear(); data.resize(0);
        total += data.len + i;
    }
    print(total);
}
""", "clear(); data.resize(0);", "clear();"),
    "resize-zero/index": ("""
fn main(){
    var data:u8[>..]=[];var total=3;
    let values:i64[128]=[71;128];
    for it in 4194304{
        data.clear();data.resize(0);
        total+=values[(it+0)&127];
        total+=it*11+data.len;
    }
    print(data.len,total);
}
""", "clear();data.resize(0);", "clear();"),
    "resize-zero/expression": ("""
fn main(){
    var data:u8[>..]=[];var total=3;
    for it in 524288{
        data.clear();data.resize(0);
        total+=(it*13+data.len)+(it*15+data.len)+(it*17+data.len)+(it*19+data.len)
              +(it*21+data.len)+(it*23+data.len)+(it*25+data.len)+(it*27+data.len)
              +(it*29+data.len)+(it*31+data.len)+(it*33+data.len)+(it*35+data.len)
              +(it*37+data.len)+(it*39+data.len)+(it*41+data.len)+(it*43+data.len);
    }
    print(data.len,total);
}
""", "clear();data.resize(0);", "clear();"),
    "resize-zero/chain": ("""
fn main(){
    var data:u8[>..]=[];var total=3;
    for it in 1048576{
        data.clear();data.resize(0);
        total+=it*13+data.len;
        total+=it*15+data.len;
        total+=it*17+data.len;
        total+=it*19+data.len;
        total+=it*21+data.len;
        total+=it*23+data.len;
        total+=it*25+data.len;
        total+=it*27+data.len;
        total+=it*29+data.len;
        total+=it*31+data.len;
        total+=it*33+data.len;
    }
    print(total,data.len);
}
""", "clear();data.resize(0);", "clear();"),
    "resize-zero/refill": ("""
fn main(){
    var data:u32[>..]=[];var total=0;
    for it in 65536{
        for j in 67{data.push(it as! u32);}
        total+=data[66];
        data.clear(); data.resize(0);
        total+=data.len+it;
    }
    print(total);
}
""", "clear(); data.resize(0);", "clear();"),
    "resize-zero/one-byte": ("""
fn main() {
    var data: u8[>..] = [];
    var source: u8[1] = [7];
    var total = 0;
    for it in 1048576 {
        source[0] = it as! u8;
        data.append(source);
        total += data[0];
        data.clear(); data.resize(0);
        total += data.len + it;
    }
    print(total);
}
""", "clear(); data.resize(0);", "clear();"),
    "resize-zero/peer": ("""
fn main() {
    var data: i64[>..] = [];
    var source: i64[4] = [7; 4];
    var separate: i64[>..] = [];
    var total = 0;
    for it in 1048576 {
        source[0] = it;
        separate.clear();
        separate.append(source);
        total += separate[3];
        data.clear(); data.resize(0);
        total += data.len + it;
    }
    print(total);
}
""", "clear(); data.resize(0);", "clear();"),
    "resize-zero/dependent": ("""
fn main() {
    var data: u8[>..] = [];
    var total = 7;
    for it in 4194304 {
        data.clear(); data.resize(0);
        total += (total % 71) * 3 + it + data.len;
    }
    print(total);
}
""", "clear(); data.resize(0);", "clear();"),
    "resize-zero/independent": ("""
fn main() {
    var data: u8[>..] = [];
    var a = 3; var b = 4; var c = 5; var d = 6;
    var e = 7; var f = 8; var g = 9; var h = 10;
    var total = 7;
    for it in 1048576 {
        data.clear(); data.resize(0);
        a += it*13 + data.len;
        b += it*15 + data.len;
        c += it*17 + data.len;
        d += it*19 + data.len;
        e += it*21 + data.len;
        f += it*23 + data.len;
        g += it*25 + data.len;
        h += it*27 + data.len;
        total += it + data.len;
    }
    print(total, a, b, c, d, e, f, g, h);
}
""", "clear(); data.resize(0);", "clear();"),
    "resize-zero/feedback": ("""
fn main() {
    var data: u8[>..] = [];
    var total = 7;
    for it in 2796202 {
        data.clear(); data.resize(0);
        total += (total % 512) ^ it;
        total += (total % 1024) ^ it;
        total += (total % 2048) ^ it;
        total += it + data.len;
    }
    print(total);
}
""", "clear(); data.resize(0);", "clear();"),
    "resize-zero/conditional": ("""
fn main() {
    var data: u8[>..] = [];
    var total = 7;
    for it in 8388608 {
        if it % 1024 == 0 { data.clear(); data.resize(0); }
        total += it + data.len;
    }
    print(total);
}
""", "clear(); data.resize(0);", "clear();"),
    "resize-zero/fresh": ("""
fn main() {
    var total = 0;
    for i in 2097152 {
        var a: u8[>..] = []; a.resize(0);
        total += a.len + i;
    }
    print(total);
}
""", "var a: u8[>..] = []; a.resize(0);", "var a: u8[>..] = [];"),
    "resize-zero/nonempty": tail(False, "resize(0)", "clear()"),
    "shift-right": right_shift(131072, 64, "n * 3"),
    "shift-right/short": right_shift(33, 262144, "31 - n%4"),
    "shift-right/records": record_shift(2),
    "shift-right/wide": record_shift(3),
    "counted-pop": ("""
fn tail(a:u8[>..]&) {
    for k in 4..a.len {a.pop();}
}
fn main(){
    var a:u8[>..]=[];
    var sum=0;
    for i in 64 {
        a.resize(65536,i as! u8);
        tail(a);
        sum+=a.len+a[3];
    }
    print(sum);
}
""", "for k in 4..a.len {a.pop();}", "if a.len > 4 {a.resize(4);}"),
    "wide-byte-load": ("""
fn word(b: const u8[:]) -> u32 {
    if b.len < 4 { return 0; }
    return b[0] + (b[1] as u32)*256 + (b[2] as u32)*65536 + (b[3] as u32)*16777216;
}
fn main() {
    var data:u8[>..] = [];
    data.resize(4194307, 13);
    var total:u32 = 0;
    for i in 4194304 {
        total ^= word(data[i..]);
        data[i] = i as! u8;
    }
    print(total);
}
""", "b[0] + (b[1] as u32)*256 + (b[2] as u32)*65536 + (b[3] as u32)*16777216",
         "b[0] | ((b[1] as u32) << 8) | ((b[2] as u32) << 16) | ((b[3] as u32) << 24)"),
    "invariant-value": ("""
import std;
fn score(s: const u8[:], t: const u8[:]) -> i64 {
    var total = 0;
    for i in 64 { total += find(s,t) + i; }
    return total;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(65536, 97);
    var total = 0;
    for n in 4 {
        data[65535] = (98 + n) as! u8;
        total += score(data, "b");
    }
    print(total);
}
""", "for i in 64 { total += find(s,t) + i; }",
         "{ let cached_query = find(s,t); for i in 64 { total += cached_query + i; } }"),
    "invariant-guard": ("""
import std;
fn tally(s: const u8[:], q: u8) -> i64 {
    var total = 0;
    for i in 64 { if contains(s,q) { total += i; } }
    return total;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(65536, 1);
    var total = 0;
    for n in 4 {
        data[65535] = (n+1) as! u8;
        total += tally(data, 2);
    }
    print(total);
}
""", "for i in 64 { if contains(s,q) {", "if contains(s,q) { for i in 64 {"),
    "shift-left/offset": left_shift(131072, 64, "n * 3"),
    "shift-left/offset-short": left_shift(33, 262144, "31 - n%4"),
    "shift-left": ("""
fn main() {
    var data: u8[>..] = [];
    data.resize(131072, 7);
    var total = 0;
    for n in 64 {
        data[131071] = (n+1) as! u8;
        for i in 1..data.len { data[i - 1] = data[i]; }
        total += data[131070];
    }
    for b in data { total += b; }
    print(total);
}
""", "for i in 1..data.len { data[i - 1] = data[i]; }",
         "if data.len > 1 { data[..data.len - 1].move_from(data[1..]); }"),
    "prefix-test": ("""
import std;
fn match_at_start(s: const u8[:], t: const u8[:]) -> bool {
    return find(s,t) == 0;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(262144,97);
    data[262143] = 98;
    var total = 0;
    for i in 96 {
        data[4] = (i%3+97) as! u8;
        if match_at_start(data,"ba") { total += i; }
    }
    print(total);
}
""", "find(s,t) == 0", "t.len == 0 || (t.len <= s.len && s[0] == t[0] && s[..t.len] == t)"),
    "prefix-test/unknown": ("""
import std;
fn match_at_start(s: const u8[:], t: const u8[:]) -> bool {
    return find(s,t) == 0;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(262144,97);
    data[262143] = 98;
    var total = 0;
    for i in 96 {
        data[1] = (i%3+97) as! u8;
        if match_at_start(data,"ab") { total += i; }
    }
    print(total);
}
""", "find(s,t) == 0", "t.len == 0 || (t.len <= s.len && s[0] == t[0] && s[..t.len] == t)"),
    "prefix-test/early": ("""
import std;
fn match_at_start(s: const u8[:], t: const u8[:]) -> bool {
    return find(s,t) == 0;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(17,97);
    var tag: u8[>..] = [];
    tag.resize(16,97);
    var total = 0;
    for i in 1048576 {
        data[16] = (i%3+97) as! u8;
        if match_at_start(data,tag) { total += i; }
    }
    print(total);
}
""", "find(s,t) == 0", "t.len == 0 || (t.len <= s.len && s[0] == t[0] && s[..t.len] == t)"),
    "duplicate-hash/tiny-remainder": ("""
import std;
fn trial(a: const u8[:]) -> u64 {
    let x = hash(a);
    let y = hash(a);
    return x%257 + y%257;
}
fn main() {
    var a: u8[>..] = [];
    a.resize(1,97);
    var total: u64 = 0;
    for i in 1048576 { total += trial(a); }
    print(total);
}
""", "y = hash(a)", "y = x"),
    "bounded-fill": ("""
fn main() {
    var data: u8[..4096] = [];
    var total = 0;
    for round in 2048 {
        data.clear();
        for i in 4096 { data.push(193); }
        total += data[round] + data.len;
    }
    for b in data { total += b; }
    print(total);
}
""", "for i in 4096 { data.push(193); }", "data.resize(4096, 193);"),
    "bounded-append": ("""
fn build(input: u8[4096], round: i64) -> i64 {
    var data: u8[..4096] = [];
    for c in input { data.push(c); }
    return data.len + data[round] + data[4095];
}
fn main() {
    var input: u8[4096] = [3;4096];
    var total = 0;
    for i in 2048 {
        input[i] = i as! u8;
        total += build(input,i);
    }
    print(total);
}
""", "for c in input { data.push(c); }", "data.append(input);"),
    "bounded-truncate": ("""
fn main() {
    var a:u8[>..] = [];
    var total = 0;
    for round in 64 {
        a.resize(131072, 1);
        while a.len > 8 { a.pop(); }
        total += a.len + a[7];
    }
    print(total);
}
""", "while a.len > 8 { a.pop(); }", "if a.len > 8 { a.resize(8); }"),
    "bounded-truncate/single": ("""
fn main() {
    var a:u8[>..] = [];
    a.resize(8, 1);
    var total = 0;
    for round in 1048576 {
        a.push(round as! u8);
        while a.len > 8 { a.pop(); }
        total += a.len + a[7];
    }
    print(total);
}
""", "while a.len > 8 { a.pop(); }", "if a.len > 8 { a.resize(8); }"),
    "drain-loop": ("""
fn main() {
    var a:u8[>..] = [];
    var total = 0;
    for round in 64 {
        a.resize(131072, 1);
        total += a[round];
        while a.len > 0 { a.pop(); }
        total += a.len;
    }
    print(total);
}
""", "while a.len > 0 { a.pop(); }", "if a.len > 0 { a.clear(); }"),
    "remove-loop": ("""
import std;
import dictionary;
fn main() {
    var d = dictionary<i64,i64>{};
    var total = 0;
    for n in 32 {
        for i in 4096 { d.insert(i,n+i); }
        var k = 0;
        while d.contains(k) { d.remove(k); k+=1; }
        total += k + d.count;
    }
    print(total,d.count);
}
""", "while d.contains(k) { d.remove(k);", "loop { if !d.remove(k) { break; }"),
    "remove-loop/setup": ("""
import std;
import dictionary;
fn main(){
    var d=dictionary<i64,i64>{};
    var total=3;
    for it in 512{
        for j in 512{d.insert(j,it+j);}
        var k=508;
        while d.contains(k) { d.remove(k); k+=1; }
        total+=k+d.count+it;
    }
    print(total,d.count);
}""", "while d.contains(k) { d.remove(k);", "loop { if !d.remove(k) { break; }"),
    "remove-once/caller-loop": ("""
import std;
import dictionary;
fn erase(d:dictionary<i64,i64>&,k:i64,it:i64){
    d.insert(k,it);
    if d.contains(k) { d.remove(k); }
}
fn main(){
    var d=dictionary<i64,i64>{};
    var total=3;
    for it in 16384{
        let k=it%128;
        for j in 32{d.insert(j,it+j);}
        erase(d,k,it);
        total+=d.count+it;
    }
    print(total,d.count);
}""", "if d.contains(k) { d.remove(k); }", "d.remove(k);"),
    "remove-once/scalars": ("""
import std;
import dictionary;
fn main(){
    var d=dictionary<i64,i64>{};
    var v=3;
    for it in 524288{
        let k=it%128;
        d.insert(k,it);
        if d.contains(k) { d.remove(k); }
        v+=(v+0)%117;
        v+=(v+1)%117;
        v+=(v+2)%117;
        v+=(v+3)%117;
    }
    print(d.count,v);
}""", "if d.contains(k) { d.remove(k); }", "d.remove(k);"),
    "remove-once": ("""
import std;
import dictionary;
fn main() {
    var d = dictionary<i64,i64>{};
    var total = 0;
    for n in 262144 {
        let k = n % 128;
        d.insert(k, n);
        if d.contains(k) { d.remove(k); }
        total += d.count + n;
    }
    print(total, d.count);
}
""", "if d.contains(k) { d.remove(k); }", "d.remove(k);"),
    "remove-once/mixed": ("""
import std;
import dictionary;
fn erase(d: dictionary<i64,i64>&, k: i64) {
    if d.contains(k) { d.remove(k); }
    return;
}
fn main() {
    var d = dictionary<i64,i64>{};
    var total = 0;
    for n in 32 {
        for i in 4096 { d.insert(i,n+i); }
        for i in 8192 { erase(d,(31*i)%8192); }
        total += d.count;
    }
    print(total,d.count);
}
""", "if d.contains(k) { d.remove(k); }", "d.remove(k);"),
    "loop-membership": ("""
import std;
fn tally(s: const u8[:], q: u8, n: i64) -> i64 {
    var total = 0;
    for i in n { if contains(s,q) { total += i; } }
    return total;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(262144,1);
    data[262143] = 2;
    print(tally(data,2,64),tally(data,3,64),tally(data,2,0));
}
""", "for i in n { if contains(s,q) { total += i; } }",
         "if n > 0 && contains(s,q) { for i in n { total += i; } }"),
    "packed-bytes/big-endian": ("""
fn encode(dst: u8[>..]&, v: i64) {
    for k in 4 { dst.push(((v >> (24 - 8*k)) & 255) as! u8); }
}
fn main() {
    var dst: u8[>..] = [];
    for n in 1048576 { encode(dst, n * 4097); }
    var total = 0;
    for c, i in dst { total += c * (i % 5 + 1); }
    print(total);
}
""", "for k in 4 { dst.push(((v >> (24 - 8*k)) & 255) as! u8); }",
         "dst.append([(v>>24) as! u8,(v>>16) as! u8,(v>>8) as! u8,v as! u8]);"),
    "dictionary-upsert": ("""
import std;
import dictionary;
fn put(d: dictionary<i64,i64>&, key: i64, v: i64) {
    if d.contains(key) { d.update(key,v) { it = v; }; } else { d.insert(key,v); }
}
fn main() {
    var d = dictionary<i64,i64>{};
    for i in 524288 { put(d,(i*17)%8192,i); }
    print(d.count,d.get(0),d.get(1001));
}
""", "if d.contains(key) { d.update(key,v) { it = v; }; } else { d.insert(key,v); }",
         "d.insert(key,v);"),
    "indexed-conversion": indexed_conversion(131072, 48),
    "indexed-conversion/short": indexed_conversion(21, 327680),
    "packed-bytes": ("""
fn main() {
    var dst: u8[>..] = [];
    for n in 1048576 {
        for i in 4 { dst.push((n >> (8*i)) as! u8); }
    }
    var total = 0;
    for c in dst { total += c; }
    print(total);
}
""", "for i in 4 { dst.push((n >> (8*i)) as! u8); }",
         "dst.append([n as! u8,(n>>8) as! u8,(n>>16) as! u8,(n>>24) as! u8]);"),
    "byte-pushes": ("""
fn encode(dst: u8[>..]&, v: u32) {
    dst.push(v as! u8);
    dst.push((v >> 8) as! u8);
    dst.push((v >> 16) as! u8);
    dst.push((v >> 24) as! u8);
}
fn main() {
    var dst: u8[>..] = [];
    for n in 1048576 { encode(dst, (n * 4097) as! u32); }
    var total = 0;
    for c in dst { total += c; }
    print(total, dst.len);
}
""", """dst.push(v as! u8);
    dst.push((v >> 8) as! u8);
    dst.push((v >> 16) as! u8);
    dst.push((v >> 24) as! u8);""",
         "dst.append([v as! u8,(v>>8) as! u8,(v>>16) as! u8,(v>>24) as! u8]);"),
    "first-byte-test": ("""
import std;
fn check(s: const u8[:], q: u8) -> bool {
    let hit = position(s, q) == 0;
    return hit;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(262144,1);
    data[262143] = 2;
    var n = 0;
    for i in 96 {
        data[9] = (i % 3) as! u8;
        if check(data,2) { n += i; }
    }
    print(n,check("abcdef",2));
}
""", "let hit = position(s, q) == 0;", "let hit = s.len > 0 && s[0] == q;"),
    # A hit at one end need not be cheap to find from the other.
    "reuse-suffix/literal": ("""
import std;
fn pair(s:const u8[:],t:const u8[:])->i64{
    let a=rfind(s,t);
    let b=ends_with(s,t);
    return a+(if b {3}else{0});
}
fn main(){
    var buf:u8[>..]=[];buf.resize(122,97);
    var pat:u8[>..]=[];pat.resize(1,97);
    var total=0;
    for it in 393216{
        total+=pair("TEXT","b");
    }
    print(total);
}
""".replace("TEXT", "a" * 111 + "ba"), "let b=ends_with(s,t);", "let b=a >= 0 && a + t.len == s.len;"),
    "reuse-suffix/overlap": ("""
import std;
fn widen(value: u8) -> i64 { return value; }
fn read_pair(s: const u8[:], t: const u8[:], q: u8) -> i64 {
    let a = rfind(s,t);
    let b = ends_with(s,t);
    return a + (if b { 3 } else { 0 });
}
fn main(){
    var buf:u8[>..]=[];buf.resize(122,97);
    var total=0;
    for it in 131072 {
        buf[7]=(95+it%4) as! u8;
        total+=read_pair(buf[2..115],buf[4..13],96);
    }
    print(total);
}
""", "let b = ends_with(s,t);", "let b = a >= 0 && a + t.len == s.len;"),
    "reuse-prefix/two-starts": two_starts(False),
    "reuse-suffix/two-starts": two_starts(True),
    "reuse-prefix/distant": ("""
import std;
fn pair(s:const u8[:],t:const u8[:])->i64{
    let a=find(s,t);
    let b=starts_with(s,t);
    return a+(if b {3}else{0});
}
fn main(){
    var buf:u8[>..]=[];buf.resize(122,97);
    var pat:u8[>..]=[];pat.resize(9,97);
    var total=0;
    for it in 40329{
        buf[106]=(98+it%2) as! u8;pat[0]=98;
        total+=pair(buf[2..115],pat);
    }
    print(total);
}
""", "let b=starts_with(s,t);", "let b=a == 0;"),
    "reuse-search-hit": ("""
import std;
fn scan(s: const u8[:], t: const u8[:]) -> i64 {
    let first = find(s,t);
    let known = first >= 0;
    let hit = rfind(s,t) >= 0;
    return if hit && known { first } else { -1 };
}
fn main() {
    var data: u8[>..] = [];
    data.resize(10,97);
    var total = 0;
    for i in 524288 {
        data[4] = (96+i%3) as! u8;
        total += scan(data,"aaaaaaaaaa");
    }
    print(total);
}
""", "let hit = rfind(s,t) >= 0;", "let hit = first >= 0;"),
    "reuse-search-hit/long": ("""
import std;
fn scan(s: const u8[:], t: const u8[:]) -> i64 {
    let first = find(s,t);
    let known = first >= 0;
    let hit = rfind(s,t) >= 0;
    return if hit && known { first } else { -1 };
}
fn main() {
    var data: u8[>..] = [];
    data.resize(262144,97);
    var total = 0;
    for i in 48 {
        data[i] = 98;
        total += scan(data,"no");
        total += scan(data,"ba");
    }
    print(total);
}
""", "let hit = rfind(s,t) >= 0;", "let hit = first >= 0;"),
    "duplicate-scan/unread-branch": ("""
import std;
fn read(x: const u8[:], q: u8, s: i64) -> i64 {
    let a = position(x,q);
    let b = position(x,q);
    var u = s;
    if a == 0 { u = s+27; }
    var v = s;
    if b >= 0 { v = s+54; }
    return s;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(256,2);
    var total = 0;
    for it in 524288 {
        data[0] = (2+it%2) as! u8;
        total += read(data[0..8],3,it);
    }
    print(total);
}
""", "let b = position(x,q);", "let b = a;"),
    "duplicate-scan/empty-needle": ("""import std;
fn run(s:const u8[:],t:const u8[:])->i64{let a=rfind(s,t);let b=rfind(s,t);return a+b*3;}

fn main(){
    var s:u8[>..]=[];s.resize(64,0);
    var t:u8[>..]=[];t.resize(0,0);
    var total=3;
    for it in 131072{total+=run(s,t);}
    print(total);
}""", "let b=rfind(s,t);", "let b=a;"),
    "duplicate-scan/two-literals": ("""import std;
fn run(s:const u8[:],t:const u8[:])->i64{let a=rfind(s,t);let b=rfind(s,t);return a+b*3;}

fn main(){
    var s:u8[>..]=[];s.resize(0,0);
    var t:u8[>..]=[];t.resize(1,0);
    var total=3;
    for it in 786432{total+=run("","a");}
    print(total);
}""", "let b=rfind(s,t);", "let b=a;"),
    "duplicate-scan/reverse": ("""import std;
fn run(s:const u8[:],t:const u8[:])->i64{let a=rfind(s,t);let b=rfind(s,t);return a+b*3;}

fn main(){
    var s:u8[>..]=[];s.resize(16,0);
    var t:u8[>..]=[];t.resize(1,0);
    var total=3;
    for it in 524288{s[15]=(it%2) as! u8;t[0]=((it+1)%2) as! u8;total+=run(s,t);}
    print(total);
}""", "let b=rfind(s,t);", "let b=a;"),
    "duplicate-scan/two-targets": ("""import std;
fn run(s:const u8[:],q:u8)->i64{let a=position(s,q);let b=position(s,q);return a+b*3;}
fn main(){
    var s:u8[>..]=[];s.resize(127,0);
    var total=3;
    for it in 115591{total+=run(s,1);total+=run(s,0);}
    print(total);
}""", "let b=position(s,q);", "let b=a;"),
    "duplicate-scan/changing-key": ("""import std;
fn run(s:const u8[:],q:u8)->i64{
    let a=position(s,q);let b=position(s,q);
    return a+b*3;
}
fn main(){
    var s:u8[>..]=[];s.resize(16,0);
    var t:u8[>..]=[];t.resize(16,0);
    var total=3;
    for it in 917504{s[15]=(it%2) as! u8;total+=run(s,((it+1)%2) as! u8);}
    print(total);
}""", "let b=position(s,q);", "let b=a;"),
    "duplicate-scan/fixed-key": ("""import std;
fn run(s:const u8[:],t:const u8[:],q:u8)->i64{
    let a=position(s,q);let b=position(s,q);
    return a+b*3;
}
fn main(){
    var s:u8[>..]=[];s.resize(17,0);
    var t:u8[>..]=[];t.resize(17,0);
    var total=3;
    for it in 917504{s[16]=(it%2) as! u8;total+=run(s[..16],t,1);}
    print(total);
}""", "let b=position(s,q);", "let b=a;"),
    "duplicate-scan/branch-mask": ("""
import std;
fn read(x: const u8[:], q: u8, s: i64) -> i64 {
    let a = position(x,q);
    let b = position(x,q);
    var u = s;
    if a == 0 { u = s+27; }
    var v = s;
    if b >= 0 { v = s+54; }
    return u%128 + v%256;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(256,2);
    var total = 0;
    for it in 524288 {
        data[0] = (2+it%2) as! u8;
        total += read(data[0..8],3,it);
    }
    print(total);
}
""", "let b = position(x,q);", "let b = a;"),
    "duplicate-scan": ("""
import std;
fn scan(s: const u8[:], t: const u8[:]) -> i64 {
    let first = find(s,t);
    let same = find(s,t);
    return first + same;
}
fn main() {
    var data: u8[>..] = [];
    data.resize(262144,97);
    var total = 0;
    for i in 48 {
        data[i] = 98;
        total += scan(data,"no");
    }
    print(total);
}
""", "let same = find(s,t);", "let same = first;"),
    "sort-extremum": ("""
import std;
fn highest(src: u32[>..]&) -> u32 {
    var a = copy(src);
    sort(a);
    let hi = a[a.len - 1];
    return hi;
}
fn main() {
    var src: u32[>..] = [];
    var state: u32 = 1234567;
    for i in 65536 {
        state = state * 1664525 + 1013904223;
        src.push(state);
    }
    var sum: u64 = 0;
    for i in 8 {
        src[i] = i as! u32;
        sum += highest(src);
    }
    print(sum);
}
""", "var a = copy(src);\n    sort(a);\n    let hi = a[a.len - 1];", "let hi = max(src);"),
    "fill-loop": ("""
fn fill_pixels(dst: u8[>..]&) {
    for i in 1440000 { dst.push(255); }
}
fn main() {
    var pixels: u8[>..] = [];
    var total = 0;
    for frame in 8 {
        pixels.clear();
        pixels.push(frame as! u8);
        fill_pixels(pixels);
        total += pixels.len + pixels[0] + pixels[frame + 1] + pixels[1440000];
    }
    for x in pixels { total += x; }
    print(total);
}
""", "for i in 1440000 { dst.push(255); }", "dst.resize(dst.len + 1440000, 255);"),
    "indexed-append": ("""
fn extend(dst: u8[>..]&, src: const u8[:]) {
    for i in src.len { dst.push(src[i]); }
}
fn main() {
    var src: u8[>..] = [];
    src.resize(262144, 9);
    var dst: u8[>..] = [];
    var total = 0;
    for k in 24 {
        dst.clear();
        src[k] = k as! u8;
        extend(dst, src);
        total += dst.len + dst[k];
    }
    for x in dst { total += x; }
    print(total);
}
""", "for i in src.len { dst.push(src[i]); }", "dst.append(src);"),
}


# Keep measured counterexamples in the same runner. These alternatives
# are supplied by the test only. The CLI must withhold every one.
CONTROLS = {
    "duplicate-scan/empty-needle", "duplicate-scan/two-literals",
    "duplicate-scan/branch-mask", "duplicate-scan/changing-key", "duplicate-scan/two-targets",
    "duplicate-boundary/literals", "duplicate-boundary/too-long",
    "reuse-prefix/two-starts", "reuse-suffix/two-starts",
    "repeat-trim/whitespace", "reuse-suffix/literal", "reuse-suffix/overlap", "reuse-prefix/distant", "reuse-search-hit/long",
    "resize-zero/fresh", "resize-zero/refill", "resize-zero/one-byte", "resize-zero/peer",
    "resize-zero/index", "resize-zero/expression",
    "resize-zero/chain", "resize-zero/dependent", "resize-zero/feedback", "resize-zero/conditional", "resize-zero/independent",
    "duplicate-membership/selected-remainder", "duplicate-scan/unread-branch", "duplicate-scan/late-store",
    "duplicate-reduction/short-min", "duplicate-reduction/short-max", "duplicate-scan/early-store",
    "wide-byte-load/page-offset", "wide-byte-load/narrow-choice", "wide-byte-load/scattered",
    "prefix-test/unknown", "prefix-test/early", "duplicate-hash/tiny-remainder",
    "duplicate-hash/short-window",
    "wide-byte-load/lookup-divide", "wide-byte-load/field-divide", "reuse-byte-test/early", "reuse-suffix/too-long",
    "wide-byte-load/remainder", "wide-byte-load/view-overlap", "wide-byte-load/returned-overlap",
    "wide-byte-load/named-overlap", "wide-byte-load/window-overlap",
    "wide-byte-load/paired-views", "wide-byte-load/packed-page",
    "reuse-membership/early",
    "guarded-pop/rare", "guarded-pop/single", "resize-zero/nonempty", "shift-right/short",
    "shift-right/wide", "shift-left/offset-short", "bounded-truncate/single",
    "remove-loop/setup", "remove-once/caller-loop", "remove-once/mixed", "remove-once/scalars",
    "bounded-fill/spent-short", "bounded-append/short-words",
}


def store_control():
    """Manually compare the excluded order. Both versions must be lint-clean."""
    source, old, new = PAIRS["wide-byte-load"]
    store = "data[i] = i as! u8;"
    load = "total ^= word(data[i..]);"
    gap = "\n        "
    assert source.count(load + gap + store) == 1
    return source.replace(load + gap + store, store + gap + load), old, new


def compile_one(path, source, opt, rule, expected=None, *, report=None):
    src = path.with_suffix(".goose")
    wasm = path.with_suffix(".wasm")
    elf = path.with_suffix(".elf")
    src.write_bytes(source)
    raw, errors = run([TOOL, "lint", "--advice", "--json", src], (0, 1))
    rows = json.loads(raw)
    assert not errors and [r["rule"] for r in rows] == ([rule] if rule else []), rows
    if report is not None:
        report["category"] = ("withheld" if not rows else
                              "cli" if rows[0]["severity"] == "warning" else "manual")
        if rows:
            report["evidence"] = rows[0]["evidence"]
        else:
            raw, errors = run([TOOL, "lint", "--json", "--explain-skipped", src])
            skipped = json.loads(raw)
            assert not errors and all(r["severity"] == "advice" and "fix" not in r for r in skipped)
            report["skipped"] = [r["evidence"]["skipped"] for r in skipped]
    if rows and rows[0]["severity"] == "warning":
        assert "fix" in rows[0], (rule, "benchmark requires an actual CLI edit")
        edited = apply_edits(source, [rows[0]["fix"]])
        assert edited == expected, (rule, "measured rewrite differs from the CLI")
    run([GOOSEW, src, "--target", "wasm-direct", "--wasm-bundled-host",
         "--wasm-names", opt, "-o", wasm])
    run([WTIME, wasm, "--backend", "x64", "-o", elf])
    if WAT:
        wat = run([WAT, "--enable-all", wasm])[0]
        print(path.name, opt, "loop/copy/fill", len(re.findall(rb"\bloop\s+;;", wat)),
              wat.count(b"memory.copy"), wat.count(b"memory.fill"), file=sys.stderr)
    return elf


def gain_issues(report):
    """Treat a tie or inconsistent order as insufficient evidence.

    Each order needs its own majority in both metrics. A long pause
    in one sample cannot buy a pass on the other observations.
    """
    if report["category"] != "cli":
        return None
    issues = []
    for metric, series in (("elapsed", report), ("cpu", report["cpu"])):
        rows = series["samples_ms"]
        assert len(rows) == report["rounds"] and len(rows) >= 32 and len(rows) % 2 == 0
        for offset, order in enumerate(("original-first", "edited-first")):
            pairs = rows[offset::2]
            wins = sum(b < a for a, b in pairs)
            if 2*wins <= len(pairs):
                issues.append(dict(metric=metric, order=order, wins=wins, pairs=len(pairs)))
    return issues


def compare(pair, report, rounds, machine, *, require_gain=False):
    stats, wanted = collect(pair, rounds)
    report.update(stdout=wanted[0].decode().strip(), **stats)
    if require_gain:
        issues = gain_issues(report)
        if issues is not None:
            report["gain_issues"] = issues
    if machine:
        print(json.dumps(report), flush=True)
    else:
        print(report["label"], report["category"], report["profile"], "stdout", report["stdout"],
              "median ms", [v[1] for v in report["quartiles_ms"]],
              "paired % (Q1, median, Q3)", report["paired_percent"],
              "faster pairs", report["wins"], "of", rounds,
              "paired CPU %", report["cpu"]["paired_percent"], flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    rules = {key.partition("/")[0] for key in PAIRS}
    parser.add_argument("workload", nargs="?", choices=sorted(PAIRS.keys() | rules))
    parser.add_argument("--rounds", type=int, default=9,
                        help="Alternating pairs per build after three warmup pairs (default 9).")
    parser.add_argument("--json", action="store_true",
                        help="One JSON record per workload and build, including elapsed and child CPU times.")
    parser.add_argument("--require-gain", action="store_true",
                        help="Require a majority of faster pairs in each order and metric for every "
                             "CLI edit in both profiles. Needs an even --rounds of at least 32.")
    controls = parser.add_mutually_exclusive_group()
    controls.add_argument("--store-control", action="store_true",
                          help="Measure the excluded write-before-read order for wide-byte-load.")
    controls.add_argument("--record-words", type=int, choices=range(1, 17), metavar="N",
                          help="Measure shift-right on records with 1 to 16 i64 fields.")
    controls.add_argument("--known-bytes", type=int, choices=range(1, 66), metavar="N",
                          help="Measure a limited shift-left or a known shift-right of 1 to 65 bytes.")
    args = parser.parse_args()
    if args.rounds < 2:
        parser.error("--rounds must be at least 2")
    if args.require_gain and (args.rounds < 32 or args.rounds % 2):
        parser.error("--require-gain needs an even --rounds of at least 32")
    selected = args.workload
    workloads = PAIRS
    excluded = False
    if args.known_bytes and selected == "shift-left":
        excluded = args.known_bytes < 64
        workloads = {
            f"shift-left/{args.known_bytes}/{kind}": limited_shift(args.known_bytes, kind)
            for kind in ("range", "count", "offset")
        }
    elif args.known_bytes or args.record_words:
        if selected != "shift-right":
            parser.error("--record-words requires shift-right" if args.record_words else
                         "--known-bytes requires shift-left or shift-right")
        if args.record_words:
            excluded = args.record_words > 2
            workloads = {f"shift-right/{args.record_words * 8}-byte-record": record_shift(args.record_words)}
        else:
            excluded = args.known_bytes < 32
            workloads = {
                f"shift-right/{args.known_bytes}/{kind}/{limit}": known_shift(args.known_bytes, grow, signed)
                for kind, grow in (("fixed", False), ("growable", True))
                for limit, signed in (("zero", False), ("signed", True))
            }
    if args.store_control:
        if selected != "wide-byte-load":
            parser.error("--store-control requires wide-byte-load")
        workloads = {selected + "/store-control": store_control()}
        excluded = True
    checked = 0
    failed = []
    with tempfile.TemporaryDirectory(dir="build") as directory:
        root = Path(directory).resolve()
        for label, (source, old, new) in workloads.items():
            rule = label.partition("/")[0]
            if selected and selected not in (label, rule):
                continue
            assert source.count(old) == 1
            for opt in ("-O0", "-O2"):
                control = excluded or label in CONTROLS
                expected_rule = None if control else rule
                replacement = source.replace(old, new).encode()
                report = dict(label=label, profile=opt,
                              source=hashlib.sha256(source.encode()).hexdigest(),
                              after=hashlib.sha256(replacement).hexdigest())
                original = compile_one(root / "before", source.encode(), opt, expected_rule,
                                       replacement, report=report)
                proposed = compile_one(root / "after", replacement, opt, None)
                compare([original, proposed], report, args.rounds, args.json, require_gain=args.require_gain)
                if "gain_issues" in report:
                    checked += 1
                    if report["gain_issues"]:
                        failed.append((label, opt, report["gain_issues"]))
    if args.require_gain and not checked:
        parser.error("--require-gain needs at least one measured CLI edit")
    for label, opt, issues in failed:
        for i in issues:
            print(f"{label} {opt} gain unconfirmed for {i['metric']} {i['order']} "
                  f"({i['wins']}/{i['pairs']} faster)", file=sys.stderr)
    if failed:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
