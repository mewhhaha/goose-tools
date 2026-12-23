"""Layout cases from upstream test/format.py (Apache-2.0, see THIRD_PARTY.md):
name, input, and the expected output, or None where it equals the input."""

GOLDEN = [
    ("spacing",
     "fn  f(a:i64,b :i64)->i64{a+b}\n",
     "fn f(a: i64, b: i64) -> i64 { a + b }\n"),
    ("unary and binary operators",
     "fn f(a: i64) -> i64 { let b = a- -a; let c = -a*-1; let d = !(a>0); let e = a& &b; a-b }\n",
     "fn f(a: i64) -> i64 { let b = a - -a; let c = -a * -1; let d = !(a > 0); let e = a & &b; a - b }\n"),
    ("generics and comparisons",
     "struct Pair<A,B>{a:A,b:B}\n"
     "fn f<T>(x:T)->bool{let p=Pair<i64,Foo<Bar<i64>>>{1,g<i64>(2)};x<y&&y>z}\n",
     "struct Pair<A, B> { a: A, b: B }\n"
     "fn f<T>(x: T) -> bool { let p = Pair<i64, Foo<Bar<i64>>> { 1, g<i64>(2) }; x < y && y > z }\n"),
    ("UFCS type arguments and field comparisons",
     "fn f() -> bool { let n = x.f<i64,Foo<Bar<i64>>>(1).g<u8>(); x.y<z||z>x.y }\n",
     "fn f() -> bool { let n = x.f<i64, Foo<Bar<i64>>>(1).g<u8>(); x.y < z || z > x.y }\n"),
    ("generic variant constants",
     "fn f() { let a = Opt<u8>.None; let b = Opt<u8>.Some{1}; if a==Opt<Opt<u8>>.None{} }\n",
     "fn f() { let a = Opt<u8>.None; let b = Opt<u8>.Some { 1 }; if a == Opt<Opt<u8>>.None {} }\n"),
    ("types",
     "fn f(p: Node&<u32 in pool>, q: u8 [ : ], r: i32 [ > .. < ], s: Shape .. ?, t: u8[ ..16 ]) "
     "{ let x = y as ! u8; let z = w [1 ..] [.. ^1]; }\n",
     "fn f(p: Node&<u32 in pool>, q: u8[:], r: i32[>..<], s: Shape..?, t: u8[..16]) "
     "{ let x = y as! u8; let z = w[1..][..^1]; }\n"),
    ("root structs and component paths",
     "root  struct State<T>{items:T[>..],scratch:i64[>..<]}\n"
     "var pool=State<Node>{[],[]};\n"
     "fn f(p:Node&<u32 in pool . items>,i:u32 in pool.items){let root=pool.items[i];}\n",
     "root struct State<T> { items: T[>..], scratch: i64[>..<] }\n"
     "var pool = State<Node> { [], [] };\n"
     "fn f(p: Node&<u32 in pool.items>, i: u32 in pool.items) { let root = pool.items[i]; }\n"),
    ("imports, const for, initializers and qualified names",
     "import .a.b;\n"
     "fn f() { const for <k,v> in fields<P> { print(k); } let p = P{x:1,..}; let q = ::a + ns :: b; "
     "for i in 0 .. n {} }\n",
     "import .a.b;\n"
     "fn f() { const for <k, v> in fields<P> { print(k); } let p = P { x: 1, .. }; let q = ::a + ns::b; "
     "for i in 0..n {} }\n"),
    ("closures and match arms",
     "fn f() { xs.each(){x=>print(x)}; let n = match k {1=>2,-1 .. 4=>3,_=>3}; }\n",
     "fn f() { xs.each() { x => print(x) }; let n = match k { 1 => 2, -1..4 => 3, _ => 3 }; }\n"),
    ("yield, an operator in a coroutine and a name outside one",
     "coro fn c(n:i64)->i64 yield i64 resume E{let a=yield(n+1)as(A,B);yield[n,2][0];yield -n;"
     "yield;(yield n)+1}\n"
     "fn f(){yield (1);}\n",
     "coro fn c(n: i64) -> i64 yield i64 resume E { let a = yield (n + 1) as (A, B); yield [n, 2][0]; yield -n; "
     "yield; (yield n) + 1 }\n"
     "fn f() { yield(1); }\n"),
    ("trailing commas added",
     "struct P {\n    x: i64,\n    y: i64\n}\n"
     "enum E {\n    A,\n    B { v: i64 }\n}\n"
     "fn f(a: i64,\n     b: i64) {\n"
     "    let p = P {\n        x: 1,\n        y: 2\n    };\n"
     "    g(\n        1,\n        2 // two\n    );\n"
     "    let xs = [\n        1,\n        2\n    ];\n"
     "    let n = match a {\n        1 => 2,\n        _ => { 3 }\n    };\n"
     "}\n",
     "struct P {\n    x: i64,\n    y: i64,\n}\n"
     "enum E {\n    A,\n    B { v: i64 },\n}\n"
     "fn f(a: i64,\n     b: i64) {\n"
     "    let p = P {\n        x: 1,\n        y: 2,\n    };\n"
     "    g(\n        1,\n        2, // two\n    );\n"
     "    let xs = [\n        1,\n        2,\n    ];\n"
     "    let n = match a {\n        1 => 2,\n        _ => { 3 },\n    };\n"
     "}\n"),
    ("trailing commas not added",
     "fn f() {\n"
     "    let p = P {\n        x: 1,\n        ..\n    };\n"
     "    let z = [\n        0; 8\n    ];\n"
     "    let w = (\n        1\n    );\n"
     "    let n = match a {\n        _ => return 5\n    };\n"
     "    loop {\n        match a {\n            _ => break\n        }\n    }\n"
     "    let v = a\n        + b;\n"
     "}\n",
     None),
    ("indentation from tabs and stray columns",
     "fn f() {\n\tlet x = 1;\n  \tif x {\n  print(x);\n      }\n}\n",
     "fn f() {\n    let x = 1;\n    if x {\n        print(x);\n    }\n}\n"),
    ("aligned continuations move with their brackets",
     "  fn f() {\n      let x = foo(a,\n                  b);\n      bar(1,\n          2)\n  }\n",
     "fn f() {\n    let x = foo(a,\n                b);\n    bar(1,\n        2)\n}\n"),
    ("continuations",
     "fn f() -> bool {\n    if a ||\n       b {\n        return c &&\n    d;\n    }\n"
     "    let p = if a { 1 }\n            else { 2 };\n    true\n}\n",
     "fn f() -> bool {\n    if a ||\n       b {\n        return c &&\n        d;\n    }\n"
     "    let p = if a { 1 }\n            else { 2 };\n    true\n}\n"),
    ("a chain continued at its statement's indentation",
     "fn f() -> bool {\n    let x = a +\n    b +\n    c;\n    x > 1 &&\n    x < 9 &&\n        x != 5\n}\n",
     None),
    ("bodies after wrapped headers and conditions",
     "fn f(a: i64,\n     b: i64) {\n  a;\n}\n"
     "fn g() {\n    if a &&\n       b {\n            c;\n    }\n}\n"
     "fn h()\n{\n    a;\n}\n",
     "fn f(a: i64,\n     b: i64) {\n    a;\n}\n"
     "fn g() {\n    if a &&\n       b {\n        c;\n    }\n}\n"
     "fn h()\n{\n    a;\n}\n"),
    ("closing brackets together",
     "fn f() {\n  g(P {\n            x: 1,\n          })\n}\n",
     "fn f() {\n    g(P {\n        x: 1,\n    })\n}\n"),
    ("blank lines",
     "\n\nfn f() {\n\n    a();\n\n\n    b();\n\n}\n\n\nfn g() {}\n\n\n",
     "fn f() {\n    a();\n\n    b();\n}\n\nfn g() {}\n"),
    ("line breaks and trailing whitespace",
     "fn f() {   \r\n    a();  \r\n}",
     "fn f() {\n    a();\n}\n"),
    ("byte order mark",
     "﻿fn f() {}\n",
     "fn f() {}\n"),
    ("empty file", "\n\n", ""),
    ("comment-only file", "  // one\n\n\n// two  \n", "// one\n\n// two\n"),
    ("trailing comment moves with its line",
     "fn f() {\n      let x = 1;   // one\n  let y=2; // two\n}\n",
     "fn f() {\n    let x = 1;   // one\n    let y = 2; // two\n}\n"),
    ("aligned trailing comments stay aligned",
     "fn f() {\n    a=b+c;  // one\n    d = e;  // two\n}\n",
     "fn f() {\n    a = b + c; // one\n    d = e;     // two\n}\n"),
    ("ragged trailing comments stay ragged",
     "fn f() {\n    a = 1; // one\n    bb = 2;  // two\n}\n",
     None),
    ("a blank line ends an aligned run",
     "fn f() {\n    a=b+c;  // one\n\n    d = e;  // two\n}\n",
     "fn f() {\n    a = b + c; // one\n\n    d = e;  // two\n}\n"),
    ("block comments",
     "fn f() {\n  /* one\n     two */\n  a(/*x*/1, /* y */ 2);\n}\n",
     "fn f() {\n    /* one\n       two */\n    a(/*x*/1, /* y */ 2);\n}\n"),
    ("multi-line string moves with its line",
     'fn f() {\n  let s = """\n    text\n      \n    more\n    """;\n}\n',
     'fn f() {\n    let s = """\n      text\n        \n      more\n      """;\n}\n'),
    ("a table of declarations lines up",
     "const QUIC_FRAME_PADDING: u64 = 0x00;\nconst QUIC_FRAME_PING: u64 = 0x01;\n"
     "const QUIC_FRAME_ACK:  u64 = 0x02;\nconst QUIC_FRAME_ACK_ECN: u64 = 0x03;\n"
     "\nconst A: u8 = 1; // a\nconst BBBB: u64 = 2; // b\nconst C: Foo<i64> = 3;\n"
     "struct P {\n    x: i64,\n    longer: u8, // c\n    z: Foo<T>,\n}\n"
     "fn f() {\n    let p = P {\n        x: 1,\n        longer: 2,\n    };\n"
     "    let a: i64 = 1;\n    let bbb: i64 = 1;\n    var c: i64 = 1;\n}\n",
     "const QUIC_FRAME_PADDING: u64 = 0x00;\nconst QUIC_FRAME_PING:    u64 = 0x01;\n"
     "const QUIC_FRAME_ACK:     u64 = 0x02;\nconst QUIC_FRAME_ACK_ECN: u64 = 0x03;\n"
     "\nconst A:    u8       = 1; // a\nconst BBBB: u64      = 2; // b\nconst C:    Foo<i64> = 3;\n"
     "struct P {\n    x:      i64,\n    longer: u8, // c\n    z:      Foo<T>,\n}\n"
     "fn f() {\n    let p = P {\n        x:      1,\n        longer: 2,\n    };\n"
     "    let a:   i64 = 1;\n    let bbb: i64 = 1;\n    var c: i64 = 1;\n}\n"),
    ("a table of statements after semicolons",
     "let a = 1;      let b = 2;\nlet cc = 3;     let d = 4;\n",
     None),
]
