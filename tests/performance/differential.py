"""Run controlled examples only. Rewrites here are examples, never CLI fixes."""
import json
from pathlib import Path
import re
import tempfile
from measure import GOOSEW, WTIME, TOOL, WAT, run

# Each pair sees identical inputs. These successful executions cannot
# establish equivalence for arbitrary user programs.
PRE = """import std;
import dictionary;
fn helper(d:const dictionary<i64,i64>&,k:i64,other:i64)->i64 {
    let x=d.get(k); if x {return x;} return other;
}
fn sample(s: const u8[:], t: const u8[:], n: i64, q: u8) {
    var values: u8[>..] = [];
    values.append(s);
    var dst: u8[>..] = [];
"""
POST = """
    print(dst);
}
fn main() {
    sample("ab cd", "ef", 2, 97);
    sample("xx", "xy", 1, 120);
}
"""
LARGER = """
    print(dst);
}
fn main() {
    sample("abcdefghijk0 abcdefghijk123", "xy", 18, 120);
    sample("zyxwvutsrqponmlkjihgfedcba", "hi", 16, 97);
}
"""
# Retain the original short-input and same-storage experiments, including
# their manual alternatives, and check why lint declines them.
VETOES = {
    "short-copy": ("offset-append", "indexed-append", "push-loop"),
    "short-fill": ("multiple-fills", "fill-loop", "bulk-push"),
    "short-conversion": ("indexed-conversion", "convert-push"),
    "early-hit": ("first-byte-search", "prefix-search"),
    "possible-overlap": ("resize-tail-copy",),
}

CASES = {
    "loop-query-guard": (
        "var k = 0; for i in n { if rfind(s,t)>=0 { k += i; } } print(k);",
        "var k = 0; if n>0 && rfind(s,t)>=0 { for i in n { k += i; } } print(k);"),
    "loop-membership": (
        "var k = 0; for i in n { if contains(s,q) { k += i; } } print(k);",
        "var k = 0; if n > 0 && contains(s,q) { for i in n { k += i; } } print(k);"),
    "loop-boundary": (
        "var k = 0; for i in n { if starts_with(s,t) { k += i; } } print(k);",
        "var k = 0; if n > 0 && starts_with(s,t) { for i in n { k += i; } } print(k);"),
    "map-length": ("print((map(s) { it ^ 1 }).len);", "print(s.len);"),
    "map-index": ("print((map(s) { it ^ 1 })[1]);", "print(s[1] ^ 1);"),
    "map-reduction": ("print(sum(map(s) { it & 15 }));",
                      "var acc: u8 = 0; for x in s { acc += x & 15; } print(acc);"),
    "map-iteration": ("for x in (map(s) { it ^ 1 }) { print(x); }", "for x in s { print(x ^ 1); }"),
    "map-search": ("print(position(map(s) { it | 1 },q));", "print((find_index(s) { (it | 1) == q }));"),
    "append-map": ("dst.append(map(s) { it ^ 1 });", "for x in s { dst.push(x ^ 1); }"),
    "filter-existence": ("print((filter(s) { it > 0 }).len > 0);", "print((any(s) { it > 0 }));"),
    "filter-all": ("print((filter(s) { it > 0 }).len == s.len);", "print((all(s) { it > 0 }));"),
    "word-existence": ("print(words(s).len == 0);", "print((all(s) { is_space(it) }));"),
    "split-existence": ("print(split(s,q).len > 1);", "print(contains(s,q));"),
    "packed-bytes": ("for i in 4 { dst.push((n >> (8*i)) as! u8); }",
                     "dst.append([n as! u8,(n>>8) as! u8,(n>>16) as! u8,(n>>24) as! u8]);"),
    "literal-byte-loop": ("for c in [137,80,78,71,13,10,26,10] { dst.push(c as u8); }",
                          "dst.append([137,80,78,71,13,10,26,10]);"),
    "offset-append": ("for i in n { let c = s[1+i]; dst.push(c); }", "dst.append(s[1..1+n]);"),
    "multiple-fills": ("for i in n { values.push(q); dst.push(0); } print(values);",
                       "values.resize(values.len + n,q); dst.resize(n,0); print(values);"),
    "resize-tail": ("values.resize(values.len - 1); print(values);", "values.pop_n(1); print(values);"),
    "indexed-conversion": ("var a: u16[>..] = []; for i in 1..s.len { a.push(s[i]); } print(a);",
                           "var a: u16[>..] = []; a.resize(s.len - 1,0); "
                           "for i in 1..s.len { a[i-1] = s[i]; } print(a);"),
    "convert-push": ("var a: u32[>..] = []; for c in s { a.push(c); } print(a);",
                     "var a: u32[>..] = []; a.resize(s.len,0); for c,i in s { a[i] = c; } print(a);"),
    "resize-push": ("values.resize(values.len + 1,q); print(values);", "values.push(q); print(values);"),
    "repeat-sort": ("sort(values); sort(values); print(values);", "sort(values); print(values);"),
    "double-reverse": ("reverse(values); reverse(values); print(values);", "print(values);"),
    "repeat-case": ("to_upper(values); to_upper(values); print(values);", "to_upper(values); print(values);"),
    "overwritten-fill": ("fill(values,0); fill(values,q); print(values);", "fill(values,q); print(values);"),
    "repeat-dedup": ("dedup(values); dedup(values); print(values);", "dedup(values); print(values);"),
    "bulk-push": ("push_n(dst,q,n);", "dst.resize(n,q);"),
    "repeat-heap": ("make_heap(values); make_heap(values); print(values);", "make_heap(values); print(values);"),
    "heap-extremum": ("var h = copy(values); make_heap(h); let v = h[0]; print(v);", "print(min(values));"),
    "sort-extremum": ("var a = copy(values); stable_sort(a); let v = a[a.len-1]; print(v);", "print(max(values));"),
    "loop-hash": ("var h: u64 = 0; for i in n { h ^= hash(s); } print(h);",
                  "var h: u64 = 0; if n > 0 { let x = hash(s); for i in n { h ^= x; } } print(h);"),
    "loop-reduction": ("var h: u8 = 0; for i in n { h += sum(s); } print(h);",
                       "var h: u8 = 0; if n > 0 { let x = sum(s); for i in n { h += x; } } print(h);"),
    "first-byte-search": ("print(position(s,q) == 0);", "print(s.len > 0 && s[0] == q);"),
    "dictionary-reserve": (
        "var d = dictionary<i64,i64>{}; for i in 32 { d.insert(i,i); } print(d.count);",
        "var d = dictionary<i64,i64>{}; d.reserve(32); for i in 32 { d.insert(i,i); } print(d.count);"),
    "dictionary-get": (
        "var d = dictionary<i64,i64>{}; d.insert(1,2); if d.contains(n) { let p = d.get(n); if p { print(p); } }",
        "var d = dictionary<i64,i64>{}; d.insert(1,2); let p = d.get(n); if p { print(p); }"),
    "dictionary-seen": (
        "var d=dictionary<i64,bool>{}; for i in 12 { let k=i%4; if d.contains(k) {continue;} "
        "d.insert(k,true); print(k); } print(d.count);",
        "var d=dictionary<i64,bool>{}; for i in 12 { let k=i%4; if !d.insert(k,true) {continue;} "
        "print(k); } print(d.count);"),
    "dictionary-helper": (
        "var d=dictionary<i64,i64>{}; d.insert(1,2); if d.contains(n) {let x=helper(d,n,0);print(x);}",
        "var d=dictionary<i64,i64>{}; d.insert(1,2); let x=d.get(n); if x {let y:i64=x;print(y);}"),
    "dictionary-accumulate": (
        "var d=dictionary<i64,i64>{}; d.insert(1,2); var x=n; let prev=d.get(n); "
        "if prev{x+=prev;} d.insert(n,x);print(d.count,d.get(n));",
        "var d=dictionary<i64,i64>{}; d.insert(1,2); d.update(n,0){it+=n;};print(d.count,d.get(n));"),
    "dictionary-remove": (
        "var d = dictionary<i64,i64>{}; d.insert(1,2); if d.contains(n) { d.remove(n); print(n); } print(d.count);",
        "var d = dictionary<i64,i64>{}; d.insert(1,2); if d.remove(n) { print(n); } print(d.count);"),
    "dictionary-insert-missing": (
        "var d = dictionary<i64,i64>{}; d.insert(1,2); if !d.contains(n) { d.insert(n,3); } print(d.count,d.get(n));",
        "var d = dictionary<i64,i64>{}; d.insert(1,2); d.get_or_insert(n,3); print(d.count,d.get(n));"),
    "dictionary-upsert": (
        "var d = dictionary<i64,i64>{}; d.insert(1,2); if d.contains(n) { d.update(n,3) { it = 3; }; } "
        "else { d.insert(n,3); } print(d.count,d.get(n));",
        "var d = dictionary<i64,i64>{}; d.insert(1,2); d.insert(n,3); print(d.count,d.get(n));"),
    "dictionary-replace": (
        "var d = dictionary<i64,i64>{}; d.insert(1,2); if d.contains(n) { d.insert(n,3); } print(d.get(n));",
        "var d = dictionary<i64,i64>{}; d.insert(1,2); let p = d.get(n); if p { p = 3; } print(d.get(n));"),
    "resize-copy": ("dst.resize(n,0); for i in n { dst[i] = s[i]; }", "dst.append(s[..n]);"),
    "resize-fill": ("dst.resize(n,0); for i in n { dst[i] = 3; }", "dst.resize(n,3);"),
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
    "offset-shift": ("for i in n+2..values.len { values[i-2] = values[i]; } print(values);",
                     "if values.len>n+2 { values[n..values.len-2].move_from(values[n+2..]); } print(values);"),
    "truncate-loop": ("while values.len > n { values.pop(); } print(values);",
                      "if values.len > n { values.pop_n(values.len - n); } print(values);"),
    "resize-tail-copy": ("""let base = values.len;
        values.resize(base + n,0);
        values[base..base+n].copy_from(s[..n]);
        print(values);""", "values.append(s[..n]); print(values);"),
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
    "loop-scan": ("var k = 0; for i in n { k += find(s,t); } print(k);",
                  "var k = 0; if n > 0 { let hit = find(s,t); for i in n { k += hit; } } print(k);"),
    "unproven-loop-index": (
        """var table: i64[>..] = [];
fn sum_order(order: const i64[:]) -> i64 {
    var total = 0;
    for idx in order { total += table[idx]; }
    return total;
}
fn main() {
    table.push(10); table.push(20); table.push(30);
    let order: i64[3] = [0, 2, 1];
    print(sum_order(order));
}
""",
        """var table: i64[>..] = [];
fn sum_order(order: const (u32 in table)[:]) -> i64 {
    var total = 0;
    for idx in order { total += table[idx]; }
    return total;
}
fn main() {
    table.push(10); table.push(20); table.push(30);
    let order: (u32 in table)[3] = [0 as u32 in table, 2 as u32 in table, 1 as u32 in table];
    print(sum_order(order));
}
"""),
    "checkfree-blocker": (
        """var table: i64[>..] = [];
fn sum_pair(a: u32 in table, b: i64, n: i64) -> i64 {
    var total = 0;
    for i in n { total += table[a] + table[b]; }
    return total;
}
fn main() {
    table.push(10); table.push(20); table.push(30);
    let a = 0 as u32 in table;
    print(sum_pair(a, 2, 16));
}
""",
        """var table: i64[>..] = [];
checkfree fn sum_pair(a: u32 in table, b: u32 in table, n: i64) -> i64 {
    var total = 0;
    for i in n { total += table[a] + table[b]; }
    return total;
}
fn main() {
    table.push(10); table.push(20); table.push(30);
    let a = 0 as u32 in table;
    let b = 2 as u32 in table;
    print(sum_pair(a, b, 16));
}
"""),
    "large-value-param": (
        """struct Big { id: i64, bytes: u8[64] }
fn score(b: Big, step: i64) -> i64 {
    var s = b.id;
    for i in 64 { s += b.bytes[i] * step; }
    return s;
}
fn main() {
    var a = Big { id: 7, bytes: [3; 64] };
    var b = Big { id: 9, bytes: [5; 64] };
    var t = 0;
    for i in 8 {
        a.bytes[0] = i as! u8;
        b.bytes[0] = (i + 1) as! u8;
        t += score(a, i) + score(b, i + 1);
    }
    print(t);
}
""",
        """struct Big { id: i64, bytes: u8[64] }
fn score(b: const Big&, step: i64) -> i64 {
    var s = b.id;
    for i in 64 { s += b.bytes[i] * step; }
    return s;
}
fn main() {
    var a = Big { id: 7, bytes: [3; 64] };
    var b = Big { id: 9, bytes: [5; 64] };
    var t = 0;
    for i in 8 {
        a.bytes[0] = i as! u8;
        b.bytes[0] = (i + 1) as! u8;
        t += score(a, i) + score(b, i + 1);
    }
    print(t);
}
"""),
    "struct-padding-hole": (
        """struct Padded { a: u8, pad 7, b: i64, c: u8, pad 7 }
fn main() {
    var items: Padded[>..] = [];
    for i in 16 {
        items.push(Padded { a: i as! u8, b: i * 3, c: (i + 1) as! u8 });
    }
    let dup = copy(items);
    var t = 0;
    for p in dup { t += p.a + p.b + p.c; }
    print(t);
}
""",
        """struct Padded { b: i64, a: u8, c: u8, pad 6 }
fn main() {
    var items: Padded[>..] = [];
    for i in 16 {
        items.push(Padded { b: i * 3, a: i as! u8, c: (i + 1) as! u8 });
    }
    let dup = copy(items);
    var t = 0;
    for p in dup { t += p.a + p.b + p.c; }
    print(t);
}
"""),
    "variable-layout-field": (
        """struct Entry { id: i64, name: u8[] }
fn main() {
    var items: Entry[>..] = [];
    items.push(Entry { id: 1, name: [65, 66] });
    items.push(Entry { id: 2, name: [67] });
    var total = 0;
    for e in items { total += e.id + e.name.len; }
    print(total);
}
""",
        """struct Entry { id: i64, name: u8[..8] }
fn main() {
    var items: Entry[>..] = [];
    items.push(Entry { id: 1, name: [65, 66] });
    items.push(Entry { id: 2, name: [67] });
    var total = 0;
    for e in items { total += e.id + e.name.len; }
    print(total);
}
"""),
    "loop-scratch-buffer": (
        """import std;
fn run(s: const u8[:], n: i64) -> i64 {
    var k = 0;
    for i in n {
        var tmp: u8[>..] = [];
        format(tmp, i, s);
        k += tmp.len;
    }
    return k;
}
fn main() { print(run("ab cd", 8)); }
""",
        """import std;
fn run(s: const u8[:], n: i64) -> i64 {
    var k = 0;
    var tmp: u8[>..] = [];
    for i in n {
        tmp.clear();
        format(tmp, i, s);
        k += tmp.len;
    }
    return k;
}
fn main() { print(run("ab cd", 8)); }
"""),
    "loop-regex-compile": (
        """import regex;
fn run(text: const u8[:], n: i64) -> i64 {
    var hits = 0;
    for i in n {
        let re = regex::compile("[0-9]+");
        if regex::matches(re, text) { hits += i + 1; }
    }
    return hits;
}
fn main() { print(run("a12b", 4)); }
""",
        """import regex;
fn run(text: const u8[:], n: i64) -> i64 {
    var hits = 0;
    let re = regex::compile("[0-9]+");
    for i in n {
        if regex::matches(re, text) { hits += i + 1; }
    }
    return hits;
}
fn main() { print(run("a12b", 4)); }
"""),
    "loop-json-parse": (
        """import json;
fn run(raw: const u8[:], n: i64) -> i64 {
    var total = 0;
    for i in n {
        var doc: json::Node[>..] = [];
        var dec: u8[>..] = [];
        let root, err = json::parse(raw, doc, dec);
        if root && err.len == 0 {
            let v, ok = json::as_i64(json::member(root, "a"));
            if ok { total += v + i; }
        }
    }
    return total;
}
fn main() { print(run("{\\"a\\":5}", 4)); }
""",
        """import json;
fn run(raw: const u8[:], n: i64) -> i64 {
    var doc: json::Node[>..] = [];
    var dec: u8[>..] = [];
    var total = 0;
    let root, err = json::parse(raw, doc, dec);
    if root && err.len == 0 {
        let v, ok = json::as_i64(json::member(root, "a"));
        if ok {
            for i in n { total += v + i; }
        }
    }
    return total;
}
fn main() { print(run("{\\"a\\":5}", 4)); }
"""),
    "loop-csv-parse": (
        """import csv;
fn run(raw: const u8[:], n: i64) -> i64 {
    var total = 0;
    for i in n {
        let ok = csv::each_record(raw) { fields => total += fields.len; };
        if ok { total += i; }
    }
    return total;
}
fn main() { print(run("1,2\\n3,4", 4)); }
""",
        """import csv;
fn run(raw: const u8[:], n: i64) -> i64 {
    var per = 0;
    let ok = csv::each_record(raw) { fields => per += fields.len; };
    var total = 0;
    for i in n {
        total += per;
        if ok { total += i; }
    }
    return total;
}
fn main() { print(run("1,2\\n3,4", 4)); }
"""),
    "loop-pool-churn": (
        """import slice_pool;
fn run(n: i64) -> i64 {
    var sp = slice_pool<u8> {};
    var total = 0;
    for i in n {
        let buf = alloc_slice(sp, 16);
        buf[0] = i as! u8;
        total += buf[0];
        free_slice(sp, buf);
    }
    return total;
}
fn main() { print(run(4)); }
""",
        """import slice_pool;
fn run(n: i64) -> i64 {
    var sp = slice_pool<u8> {};
    var total = 0;
    let buf = alloc_slice(sp, 16);
    for i in n {
        buf[0] = i as! u8;
        total += buf[0];
    }
    free_slice(sp, buf);
    return total;
}
fn main() { print(run(4)); }
"""),
    "loop-invariant-div": (
        """fn run(n: i64, limit: i64, denom: i64) -> i64 {
    var total = 0;
    for i in n { total += (limit / denom) + i; }
    return total;
}
fn main() { print(run(6, 42, 5)); }
""",
        """fn run(n: i64, limit: i64, denom: i64) -> i64 {
    var total = 0;
    if n > 0 {
        let q = limit / denom;
        for i in n { total += q + i; }
    }
    return total;
}
fn main() { print(run(6, 42, 5)); }
"""),
    "signed-pow2-div": (
        """fn run(xs: const i64[:]) -> i64 {
    var total = 0;
    for x in xs { total += x / 8; }
    return total;
}
fn main() {
    let xs: i64[4] = [16, 24, 32, 48];
    print(run(xs));
}
""",
        """fn run(xs: const i64[:]) -> i64 {
    var total = 0;
    for x in xs { total += ((x as! u64) >> 3) as! i64; }
    return total;
}
fn main() {
    let xs: i64[4] = [16, 24, 32, 48];
    print(run(xs));
}
"""),
    "loop-defer-unwind": (
        """fn run(n: i64, skip: i64) -> i64 {
    var total = 0;
    var buf: u8[>..] = [];
    for i in n {
        defer { buf.clear(); }
        buf.push(i as! u8);
        if i == skip { continue; }
        if i > skip + 3 { break; }
        total += buf[0] + i;
    }
    return total;
}
fn main() { print(run(12, 3)); }
""",
        """fn run(n: i64, skip: i64) -> i64 {
    var total = 0;
    var buf: u8[>..] = [];
    for i in n {
        buf.clear();
        buf.push(i as! u8);
        if i == skip { continue; }
        if i > skip + 3 { break; }
        total += buf[0] + i;
    }
    buf.clear();
    return total;
}
fn main() { print(run(12, 3)); }
"""),
    "coro-yield-live-frame": (
        """coro fn gen(n: i64) yield i64 {
    var scratch: u8[128] = [0; 128];
    scratch[0] = n as! u8;
    yield 1;
    yield scratch[0];
}
fn main() {
    var g = gen { n: 5, .. };
    let a, _ = g.resume();
    let b, _ = g.resume();
    print(a, b);
}
""",
        """coro fn gen(n: i64) yield i64 {
    var scratch: u8[128] = [0; 128];
    scratch[0] = n as! u8;
    let saved: i64 = scratch[0];
    yield 1;
    yield saved;
}
fn main() {
    var g = gen { n: 5, .. };
    let a, _ = g.resume();
    let b, _ = g.resume();
    print(a, b);
}
"""),
}

STANDALONE = {
    "unproven-loop-index",
    "checkfree-blocker",
    "large-value-param",
    "struct-padding-hole",
    "variable-layout-field",
    "loop-scratch-buffer",
    "loop-regex-compile",
    "loop-json-parse",
    "loop-csv-parse",
    "loop-pool-churn",
    "loop-invariant-div",
    "signed-pow2-div",
    "loop-defer-unwind",
    "coro-yield-live-frame",
}


def assemble(code, post):
    return code if post is None else PRE + code + post


def execute(root, source, opt, expect, reason=None):
    path = root / "case.goose"
    wasm = root / "case.wasm"
    elf = root / "case.elf"
    path.write_text(source)
    before, err = run([TOOL, "lint", "--advice", "--json", path], (0, 1))
    found = [row["rule"] for row in json.loads(before)]
    assert not err and found == ([expect] if expect and not reason else []), (expect, found, err)
    if reason:
        why, err = run([TOOL, "lint", "--advice", "--explain-skipped", "--json", path])
        row, = json.loads(why)
        assert not err and row["rule"] == expect and "fix" not in row, (row, err)
        assert row["evidence"]["skipped"] == reason, row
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


def scenarios():
    vetoes = {rule: reason for reason, rules in VETOES.items() for rule in rules}
    assert vetoes.keys() <= CASES.keys()
    for rule, (original, alternative) in CASES.items():
        if rule in STANDALONE:
            yield rule, original, alternative, None, None
            continue
        yield rule, original, alternative, LARGER if rule in vetoes else POST, None
        if rule in vetoes:
            if rule == "resize-tail-copy":
                original = original.replace("copy_from(s[", "copy_from(values[")
                alternative = alternative.replace("append(s[", "append(values[")
            yield rule, original, alternative, POST, vetoes[rule]


def check_growth(root, opt):
    # At five entries in eight slots, dict_room grows the table even
    # when the subsequent probe hits. These manual changes can alter
    # observable behavior despite leaving the same key/value pairs.
    for rule, original, alternative, sizes in [
        ("dictionary-seen", "if d.contains(k){continue;} d.insert(k,3);",
         "if !d.insert(k,3){continue;}", (8, 16)),
        ("dictionary-insert-missing", "if !d.contains(k){d.insert(k,3);}",
         "d.get_or_insert(k,3);", (8, 16)),
        ("dictionary-replace", "if d.contains(k){d.insert(k,3);}",
         "let slot=d.get(k); if slot{slot=3;}", (16, 8)),
    ]:
        program = """import std;
import dictionary;
fn main(){
    var d = dictionary<i64,i64>{};
    for j in 5 {d.insert(j,3);}
    for i in 8 {let k=i%5; ACTION}
    for j in 5 {let x=d.get(j);if x {assert(x==3);} else {assert(false);}}
    print(d.count," ",d.slots.len);
}
"""
        a, _ = execute(root, program.replace("ACTION", original), opt, rule)
        b, _ = execute(root, program.replace("ACTION", alternative), opt, None)
        assert not a[1] and not b[1]
        assert [x[0].strip() for x in (a, b)] == [f"5 {n}".encode() for n in sizes], (rule, a, b)
        print(opt, rule, "slot counts differ as expected", sizes, flush=True)


def main():
    with tempfile.TemporaryDirectory(dir="build") as directory:
        root = Path(directory).resolve()
        print("WAT counts are whole-module loop, memory.copy, memory.fill, i32.store, lines")
        for opt in ("-O0", "-O2"):
            for rule, original, alternative, post, reason in scenarios():
                a, stats_a = execute(root, assemble(original, post), opt, rule, reason)
                b, stats_b = execute(root, assemble(alternative, post), opt, None)
                assert a == b and a[0] and not a[1], (rule, a, b)
                print(opt, rule, reason or "advice", stats_a, stats_b, "matched", flush=True)
            check_growth(root, opt)


if __name__ == "__main__":
    main()
