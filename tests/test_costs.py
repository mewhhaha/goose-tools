"""Exercise ownership and cost vetoes through the installed command."""
import json
from pathlib import Path
import tempfile
import unittest

from test_lint import lint
from test_performance import edit, span


def word_cases():
    word = "fn word(b:const u8[:])->i64{if b.len<4{return 0;}return b[0]+(b[1] as i64)*256+(b[2] as i64)*65536+(b[3] as i64)*16777216;}\n"
    buf = "var a:u8[>..]=[];a.resize(128,0);"
    other = "var b:u8[>..]=[];b.resize(128,0);"
    for label, should, body in [
        ("alias-rebind", 0, "var v=b[..];v=a[..];v[0]=1; print(word(a));"),
        ("alias-assign", 0, "var v=b[..];v.=a[..];v[0]=1; print(word(a));"),
        ("alias-borrow", 0, "let v=b[..];let r=&v;r=a[..];v[0]=1; print(word(a));"),
        ("alias-chain", 0, "let v=b[..];let r=&a[0];r=v[1]; print(word(a));"),
        ("alias-loop", 0, "for &c in a {c=9;} print(word(a));"),
        ("alias-default", 1, "var v=b[..];v[0]=1; print(word(a));"),
        ("alias-copy", 0, "let c:u8[4]=[0;4];a[..4].move_from(c); print(word(a));"),
        ("alias-defers", 0, "{defer {a[0]=1;}} print(word(a));"),
        ("alias-nest", 0, "let c=if a.len==0{0}else{ a[1]=1; 0 };print(c); print(word(a));"),
        ("direct", 0, "a[3]=9;print(word(a));"),
        ("first-disjoint", 1, "a[4]=9;print(word(a));"),
        ("gap", 0, "a[1]=7;let k=1;print(k);print(word(a));"),
        ("alias", 0, "let v=a[2..];v[1]=5;print(word(a));"),
        ("alias-nested", 0, "let v=a[1..];let m=v[1..];m[1]=7;print(word(a));"),
        ("alias-shift", 1, "let v=a[2..];v[2]=5;print(word(a));"),
        ("alias-other", 1, "let v=b[2..];v[1]=5;print(word(a));"),
        ("read-alias", 0, "a[2]=1;let v=a[2..];print(word(v));"),
        ("two-alias", 0, "let v=a[2..];let w=a[3..];w[1]=2;print(word(v));"),
        ("two-alias-before", 1, "let v=a[2..];let w=a[1..];w[0]=2;print(word(v));"),
        ("two-alias-after", 1, "let v=a[2..];let w=a[3..];w[3]=2;print(word(v));"),
        ("ref", 0, "let x=&a[2];x=1;print(word(a));"),
        ("ref-safe", 1, "let x=&a[8];x=1;print(word(a));"),
        ("ref-owner", 0, "let x=&a;x[2]=9;print(word(a));"),
        ("ref-owner-safe", 1, "let x=&a;x[7]=9;print(word(a));"),
        ("rebind", 0, "var x=b[..];x=a[..];x[2]=1;print(word(a));"),
        ("shadow", 1, "let x=a[..];if a.len>9 {let x=b[..];x[0]=9;}print(word(x));"),
        ("branch", 0, "if b.len>1 {a[0]=9;}print(word(a));"),
        ("cold", 1, "if false {a[0]=9;}print(word(a));"),
        ("callback", 0, "for i in 12 {a[i]=1;print(word(a[i..]));}"),
        ("carried", 0, "for i in 12 {print(word(a[i..]));a[i+4]=3;}"),
        ("read-first", 1, "for i in 12 {print(word(a[i..]));a[i]=3;}"),
        ("write-first", 1, "for i in 12 {a[i]=3;print(word(a[i+1..]));}"),
        ("read-ahead", 1, "for i in 12 {a[i]=3;print(word(a[16..]));}"),
        ("read-behind", 0, "for i in 12 {a[i]=3;print(word(a[..]));}"),
        ("loop-write", 0, "for i in 12 {a[i]=3;}print(word(a[4..]));"),
        ("loop-separate", 1, "for i in 12 {a[i]=3;}print(word(a[12..]));"),
        ("post-loop", 0, "for i in 12 {print(word(a));a[0]=3;}"),
        ("phi", 0, "let v=if a.len>0{a[..]}else{b[..]};v[3]=2;print(word(a));"),
        ("from-end", 0, "a[^127..][0]=2;print(word(a));"),
        ("second-read", 0, "a[1]=7;print(word(b));print(word(a));"),
        ("post-only", 1, "print(word(a));a[0]=3;"),
        ("append", 0, "var c:u8[>..]=[];c.append(a[..4]);print(word(c));"),
        ("partial", 0, "var c:u8[>..]=[];c.push(10);c.resize(128,0);print(word(c));"),
        ("unknown", 0, "a[b[0]]=9;print(word(a));"),
        ("table", 0, "var v:u8[:][1]=[a[..]];v[0][1]=3;print(word(a));"),
        ("table2", 0, "let v:const u8[:][1]=[a[..]];a[0]=42;print(word(v[0]));"),
        ("table3", 0, "let v=[a[..]];v[0][1]=3;print(word(a));"),
        ("table4", 0, "var v:u8[:][>..]=[];v.push(a[..]);v[0][1]=3;print(word(a));"),
        ("fixed", 1, "let c:u8[8]=[3;8];print(word(c));"),
        ("fixed2", 0, "let c:u8[2]=[3,4];print(word(c));"),
        ("dynamic", 0, "let q=a[0];let c:u8[8]=[3,q,5,6,7,8,9,10];print(word(c));"),
        ("dynfill", 0, "let q=a[0];let c:u8[8]=[q;8];print(word(c));"),
        ("fillBig", 0, "let q=a[0];let c:u8[1024]=[q;1024];print(word(c));"),
        ("stable", 1, "let v=a[..];print(word(a),word(v));"),
    ]:
        yield label, should, word + "fn main(){" + buf + other + body + "}\n"
    for label, should, helper, call in [
        ("indirect-write", 0, "fn put(b:u8[:],idx:i64){b[idx]=3;}","put(a,3);print(word(a));"),
        ("indirect-other", 1, "fn put(b:u8[:],idx:i64){b[idx]=3;}","put(b,3);print(word(a));"),
        ("indirect-disjoint", 1, "fn put(b:u8[:],idx:i64){b[idx]=3;}","put(a,4);print(word(a));"),
        ("deep", 0, "fn put(b:u8[:],idx:i64){b[idx]=3;}fn go(b:u8[:]){put(b[2..],1);}","go(a);print(word(a));"),
        ("mut-ref", 0, "fn put(b:u8&){b=3;}","put(a[2]);print(word(a));"),
        ("returned-view", 0, "fn view(b:u8[:])->u8[:]{return b[2..];}","let v=view(a);v[0]=3;print(word(a));"),
        ("two-params", 0, "fn go(a:u8[:], b:const u8[:]) {a[0]=1;print(word(b));}","go(a,a);"),
        ("two-params-safe", 1, "fn go(a:u8[:],b:const u8[:]){a[0]=1;print(word(b));}","go(a,b);"),
        ("two-params-fields", 1, "struct P {a:u8[8],b:u8[8]} fn go(p:P&){p.a[0]=9;print(word(p.b));}","var p=P{a:[0;8],b:[0;8]};go(p);"),
        ("same-field", 0, "struct P {a:u8[8],b:u8[8]} fn go(p:P&){p.a[0]=9;print(word(p.a));}","var p=P{a:[0;8],b:[0;8]};go(p);"),
        ("field-views", 0, "struct P {a:u8[:],b:const u8[:]} fn go(p:P&){p.a[0]=9;print(word(p.b));}","var p=P{a:a[..],b:a[..]};go(p);"),
        ("chain-write", 0, "fn go(s:const u8[:]){print(word(s[2..]));}fn next(s:const u8[:]){go(s[1..]);}","a[6]=9;next(a);"),
        ("chain-safe", 1, "fn go(s:const u8[:]){print(word(s[2..]));}fn next(s:const u8[:]){go(s[1..]);}","a[7]=9;next(a);"),
        ("parameter-escape", 0, "fn indirect(f:fn(const u8[:])->i64,x:u8[:]){x[0]=1;print(f(x));}","indirect(word,a);print(word(b));"),
        ("fill-write", 0, "fn put(s:u8[:])->u8{s[1]=7;return 0;}","let c:u8[8]=[put(a);8];print(c.len,word(a));"),
        ("fill-other", 1, "fn put(s:u8[:])->u8{s[1]=7;return 0;}","let c:u8[8]=[put(b);8];print(c.len,word(a));"),
        ("capacity-write", 0, "fn put(s:u8[:])->i64{s[1]=7;return 8;}","var c:u8[>..]=[..put(a)];print(c.len,word(a));"),
        ("capacity-other", 1, "fn put(s:u8[:])->i64{s[1]=7;return 8;}","var c:u8[>..]=[..put(b)];print(c.len,word(a));"),
        ("record-write", 0, "struct Box{v:u8} fn put(s:u8[:])->u8{s[1]=7;return 0;}","let c=Box{v:put(a)};print(c.v,word(a));"),
        ("record-other", 1, "struct Box{v:u8} fn put(s:u8[:])->u8{s[1]=7;return 0;}","let c=Box{v:put(b)};print(c.v,word(a));"),
        ("sibling", 0, "fn put(s:u8[:])->i64{s[1]=7;return 0;}","print(put(a),word(a));"),
        ("recurse", 0, "recursive fn go(a:u8[:],n:i64){if n>0{go(a,n-1);}else{print(word(a));}}","go(a,2);"),
    ]:
        yield label, should, word + helper + "\nfn main(){" + buf + other + call + "}\n"


def enclosing_values():
    """Expected result of a hand-written resize, separately from CLI policy."""
    base = """struct Hold{v:const u8[:]}
fn take(s:const u8[:],t:i64){print(s,t);}
fn inverse(t:i64,s:const u8[:]){print(s,t);}
fn pass(h:Hold,n:i64){print(h.v,n);}
fn read(r:u8&,n:i64){print(r,n);}
fn value(r:u8,n:i64){print(r,n);}
fn view(a:u8[>..]&)->const u8[:]{return a[..];}
fn grow(out:u8[>..]&,n:i64)->i64{for i in n{out.push(42);} return out.len;}
fn main(){var a:u8[>..]=[];a.resize(32,0);var b:u8[>..]=[];b.resize(32,1); BODY print(a.len);}
"""
    for label, body, compiler_accepts, offer in [
        ("other", "take(b[..],grow(a,24));", True, True),
        ("same", "take(a[..],grow(a,24));", False, False),
        ("later", "inverse(grow(a,24),a[..]);", True, True),
        ("held", "pass(Hold{a[..]},grow(a,24));", False, False),
        ("ref", "read(a[0],grow(a,24));", False, False),
        ("ref2", "read(b[0],grow(a,24));", True, True),
        ("val", "value(a[0],grow(a,24));", True, True),
        ("twice", "value(a[0],grow(a,24)+grow(a,3));", True, True),
        ("lhs", "a[0]=grow(a,24) as! u8;", False, False),
        ("append", "a.push(grow(a,24) as! u8);", True, False),
        ("first", "print(a[..],grow(a,24));", False, False),
        ("nested", "take(view(a),grow(a,24));", False, False),
        ("return", "let t=if a.len>0{grow(a,24)}else{0};print(t);", True, True),
        ("condition", "if grow(a,24)>0{print(a.len);}", True, True),
        ("defer", "defer {take(a[..],0);} print(grow(a,24));", True, True),
        ("two-live", "for i in 2 { take(a[1..],grow(a,24)); }", False, False),
        ("borrow-loop", "for v in a { print(v,grow(a,24)); }", True, False),
        ("intern", "let idx=0;print(grow(a,24),a[idx]);", True, True),
        ("rhsloop", "for j in grow(a,24){print(j);}", True, True),
        ("expr", "print(a.len+grow(a,24));", True, True),
    ]:
        yield label, base.replace("BODY",body), compiler_accepts, offer

    # Compare last-use cases to the compiler too. A successful manual
    # change alone is insufficient to offer advice for an escaping view.
    base = """struct Hold{view:const u8[:]}
fn fill(out:u8[>..]&,n:i64){for i in n{out.push(42);}}
fn consume(x:const u8[:]){print(x.len);}
fn tail(x:const u8[:])->const u8[:]{return x[1..];}
fn identity(x:const u8[:])->const u8[:]{return x;}
fn pick(x:const u8[:])->const u8[:]{let y=tail(x);return tail(y);}
fn score(s:const u8[:])->i64{if s.len<2{return 0;}return (s[0] as i64)*3+s[1];}
fn step(out:u8[>..]&)->i64 {fill(out,24);return 123;}
fn main(){var a:u8[>..]=[];a.resize(64,0);var b:u8[>..]=[];b.resize(64,0);
BODY print(a.len);}"""
    for label, body, compiler_accepts, offer in [
        ("last", "let v=a[1..3];print(v);fill(a,24);", True, True),
        ("last-len", "let v=a[1..3];print(v.len);fill(a,24);", True, True),
        ("last-scalar", "let v=a[1..3];let x=v[0];fill(a,24);print(x);", True, True),
        ("later-read", "let v=a[..];print(v);fill(a,24);print(v);", False, False),
        ("through", "let v=a[..];let w=v;fill(a,24);print(w);", False, False),
        ("nested", "let v=a[..];print(v);if a.len>1{fill(a,24);}", True, True),
        ("never", "let v=a[..];fill(a,24);", True, True),
        ("carried", "let v=a[..];for i in 2 {print(v);fill(a,24);}", False, False),
        ("carried-new", "for i in 2 {let v=a[..];print(v);fill(a,24);}", True, True),
        ("alias-later", "let v=a[..];print(v);let w=a[..];fill(a,24);print(w);", False, False),
        ("defer", "let v=a[..];defer {print(v);}fill(a,24);", False, False),
        ("defer-same", "let v=a[..];defer {print(v.len);}fill(a,24);", False, False),
        ("closure", "let v=a[..];fn p(){print(v);}fill(a,24);p();", False, False),
        ("held", "let v=a[..];let h=Hold{v};fill(a,24);print(h.view.len);", False, False),
        ("record", "let v=a[..];let h=Hold{v};print(h.view.len);fill(a,24);", True, True),
        ("returned", "let v=a[..];let w=tail(v);print(w.len);fill(a,24);", True, True),
        ("return-live", "let v=a[..];let w=tail(v);fill(a,24);print(w);", False, False),
        ("local", "let v=a[..];let w=pick(v);let x=score(w);fill(a,24);print(x);", True, True),
        ("local-active", "let v=a[..];let w=pick(v);fill(a,24);print(w);", False, False),
        ("local-defer", "let v=a[..];let w=pick(v);defer{print(w[0]+1);}fill(a,24);", False, False),
        ("local-arg", "let v=a[..];print(pick(v),step(a));", False, False),
        ("local-ref", "let v=a[..];let w=pick(v);let q=&w[0];print(w[1]+2);fill(a,24);print(q);", False, False),
        ("local-mix", "let v=a[..];let w=pick(v);let x=w[0]+w[1];fill(a,24);print(x);", True, True),
        ("local-peer", "let v=b[..];let w=pick(v);fill(a,24);print(w);", True, True),
        ("local-repeat", "let v=a[..];let w=pick(v);for j in 2{print(w[1]+1);fill(a,24);}", False, False),
        ("record-return", "let v=a[..];let h=Hold{tail(v)};print(h.view);fill(a,24);", True, True),
        ("record-after", "let v=a[..];let h=Hold{tail(v)};fill(a,24);print(h.view);", False, False),
        ("subref", "let v=a[..];let q=&v[0];fill(a,24);print(q);", False, False),
        ("element", "let q=&a[0];print(q);fill(a,24);", True, True),
        ("same-statement", "let v=a[..];print(v,step(a));", False, False),
        ("returned-arg", "let v=a[..];print(identity(v),step(a));", False, False),
        ("separate-arg", "let v=b[..];print(identity(v),step(a));", True, True),
        ("borrowed-tail", "let w=tail(a);defer{print(w);}fill(a,24);", False, False),
        ("separate-tail", "let w=tail(b);defer{print(w);}fill(a,24);", True, True),
        ("different", "let v=b[..];print(v);fill(a,24);print(v);", True, True),
        ("future", "let v=a[..];fill(a,24);if a.len>1{print(v);}", False, False),
        ("length-chain", "let v=a[..];let x=v.len;fill(a,24);print(x);", True, True),
        ("passed", "let v=a[..];consume(v);fill(a,24);", True, True),
        ("prior-in-other", "let v=a[..];if a.len>1{print(v);}fill(a,24);", True, True),
        ("within-branch", "let v=a[..];if a.len>1{print(v);fill(a,24);}", True, True),
        ("through-local", "let v=a[..];let w=v;print(w);fill(a,24);", True, True),
    ]:
        yield "use-"+label, base.replace("BODY", body), compiler_accepts, offer

    # Resolve each actual argument together with its destination. A
    # permutation across two calls need not alias within either call.
    base = """fn fill(out:u8[>..]&,data:const u8[:],n:i64){WORK}
fn relay(a:u8[>..]&,b:const u8[:]){fill(a,b,24);}
fn main(){var a:u8[>..]=[];a.resize(64,0);var b:u8[>..]=[];b.resize(64,0);
BODY print(a.len,b.len);}"""
    op = "for i in n{out.push(42);}"
    for source, prefix, aliases in [
        ("a", "", True), ("b", "", False), ("b[..]", "", False),
        ("x", "let x=a[..];", True), ("y", "let y=b[..];", False),
        ('"text"', "", False), ("local[..]", "let local:u8[8]=[3;8];", False),
    ]:
        for use, body in [
            ("unused", op), ("last-use", "print(data);"+op),
            ("later", op+"print(data);"), ("relay", op+"print(data);"),
            ("deferred", "defer {print(data);}"+op),
        ]:
            call = f"relay(a,{source});" if use == "relay" else f"fill(a,{source},24);"
            allowed = not aliases or use in ("unused", "last-use")
            # Passing a named loan to a helper is still a local barrier.
            offer = allowed and source != "x"
            yield f"actual-{source}-{use}", base.replace("WORK", body).replace("BODY", prefix+call), allowed, offer

    for suffix in ("", "relay(b,b);"):
        src = base.replace("WORK", op+"print(data);").replace("BODY", "relay(a,b);relay(b,a);"+suffix)
        yield "permutation-"+suffix, src, not suffix, not suffix

    base = """fn fill(out:u8[>..]&,data:const u8[:],n:i64){
for v in data{for i in n{out.push(42);}print(v);}}
fn relay(b:u8[>..]&,view:const u8[:]){fill(b,view,24);}
fn main(){var a:u8[>..]=[];a.resize(64,0);var b:u8[>..]=[];b.resize(64,0);
BODY print(a.len,b.len);}"""
    for arg, offer in [("a", False), ("a[1..]", False), ("b", True), ("b[..]", True)]:
        src = base.replace("BODY", f"relay(a,{arg});")
        # The enclosing loop retains data even without an explicit view.
        yield "loop-"+arg, src, offer, offer

    # Compare both a reference to a caller's local and an element of an
    # array. Keep an element loan visible through implicit address taking.
    for ty in ("u8&", "const u8&", "i64&"):
        elem = ty.replace("const ", "")[:-1]
        base = f"""struct S{{x:{elem}}}
fn fill(out:{elem}[>..]&,x:{ty},n:i64){{{op}print(x);}}
fn relay(out:{elem}[>..]&,x:{ty}){{fill(out,x,24);}}
fn main(){{var a:{elem}[>..]=[];a.resize(64,0);var b:{elem}[>..]=[];b.resize(64,0);
BODY print(a.len,b.len);}}"""
        for label, body, ok in [
            ("same", "relay(a,a[0]);", False),
            ("other", "relay(a,b[0]);", True),
            ("local", f"var q:{elem}=0;relay(a,q);", True),
            ("field", "var v=S{0};relay(a,v.x);", True),
            ("slice", "let v=a[..];relay(a,v[0]);", False),
            ("reference", "let v=&a[0];relay(a,v);", False),
            ("copy", "let v=a[0];relay(a,v);", True),
            ("iteration", "for &v in a{relay(a,v);}", False),
        ]:
            yield f"cell-{ty}-{label}", base.replace("BODY", body), ok, ok

    # A let-bound record can still have mutable fields. Its exported
    # provenance alone says nothing about an earlier point after a write.
    base = """struct Hold{v:const u8[:]}
struct Pair{x:const u8[:],y:const u8[:]}
struct Group{h:Hold}
fn project(x:const u8[:])->const u8[:]{return x[1..];}
struct Span{lo:i64,hi:i64}
fn fill(out:u8[>..]&,n:i64){for i in n{out.push(42);}}
fn save(h:Hold&,s:const u8[:]){h.v=s;}
fn keep(s:const u8[:])->Hold{return Hold{s};}
fn paint(a:u8[>..]&,e:Span[>..]&){fill(a,24);print(e.len);}
fn main(){var a:u8[>..]=[];a.resize(64,0);var b:u8[>..]=[];b.resize(64,0);
var c:u8[>..]=[];c.resize(64,3); BODY print(a.len,b.len);}"""
    for label, body, ok in [
        ("descriptor", "var es:Span[>..]=[];paint(a,es);", True),
        ("separate", "let h=Hold{b[..]};fill(a,24);print(h.v);", True),
        ("same", "let h=Hold{a[..]};fill(a,24);print(h.v);", False),
        ("returned", "let h=keep(b[..]);fill(a,24);print(h.v);", True),
        ("returned-alias", "let h=keep(a[..]);fill(a,24);print(h.v);", False),
        ("two", "let h=Pair{b[..],c[..]};fill(a,24);print(h.x,h.y);", True),
        ("left", "let h=Pair{a[..],c[..]};fill(a,24);print(h.x,h.y);", False),
        ("right", "let h=Pair{b[..],a[..]};fill(a,24);print(h.x,h.y);", False),
        ("array", "let h:const u8[:][2]=[b[..],c[..]];fill(a,24);print(h[1]);", True),
        ("element", "let h:const u8[:][2]=[b[..],a[..]];fill(a,24);print(h[1]);", False),
        ("nested", "let h=Group{Hold{b[1..]}};fill(a,24);print(h.h.v.len);", True),
        ("nested-live", "let h=Group{Hold{a[1..]}};fill(a,24);print(h.h.v.len);", False),
        ("nested-defer", "let h=Group{Hold{a[1..]}};defer {print(h.h.v.len);}fill(a,24);", False),
        ("nested-ended", "let h=Group{Hold{a[1..]}};print(h.h.v.len);fill(a,24);", True),
        ("nested-carried", "let h=Group{Hold{a[1..]}};for i in 2{print(h.h.v.len);fill(a,24);}", False),
        ("nested-fresh", "for i in 2{let h=Group{Hold{a[1..]}};print(h.h.v.len);fill(a,24);}", True),
        ("nested-rebound", "let g=Group{Hold{b[..]}};g.h.v=a[..];fill(a,24);print(g.h.v.len);g.h.v=c[..];", False),
        ("nested-saved", "let g=Group{Hold{b[..]}};save(g.h,a[..]);fill(a,24);print(g.h.v.len);save(g.h,c[..]);", False),
        ("nested-escape", "let g=Group{Hold{a[..]}};let k=project(g.h.v);fill(a,24);print(k.len);", False),
        ("nested-copy", "let g=Group{Hold{a[..]}};let h=g.h;g.h.v=c[..];fill(a,24);print(h.v.len);", False),
        ("nested-closure", "let g=Group{Hold{a[..]}};fn get()->i64{return g.h.v.len;}fill(a,24);print(get());", False),
        ("nested-fresh-backedge", "let g=Group{Hold{b[..]}};for i in 2{fill(a,24);print(g.h.v.len);g.h.v=a[..];}g.h.v=c[..];", False),
        ("nested-peer-update", "let g=Group{Hold{b[..]}};g.h.v=c[..];fill(a,24);print(g.h.v);", True),
        ("nested-peer-replace", "let g=Group{Hold{b[..]}};g.h=Hold{c[..]};fill(a,24);print(g.h.v);", True),
        ("fixed-peer-update", "let g=[Hold{b[..]},Hold{c[..]}];g[a.len%2].v=b[..];fill(a,24);print(g[0].v.len);", True),
        ("fixed-rebound", "let g=[Hold{b[..]},Hold{c[..]}];g[1].v=a[..];fill(a,24);print(g[1].v.len);g[1].v=c[..];", False),
        ("fixed-alias-copy", "let g=[Hold{b[..]},Hold{a[..]}];let h=g[1];g[1].v=c[..];fill(a,24);print(h.v.len);", False),
        ("fixed-shifted", "let g=[Hold{b[..]},Hold{c[..]}];let i=a.len%2;g[i].v=a[..];fill(a,24);print(g[i].v.len);g[i].v=c[..];", False),
        ("fixed-disjoint", "let g=[Hold{b[..]},Hold{c[..]}];let i=a.len%2;fill(a,24);print(g[i].v.len);", True),
        ("if-escape", "let v=if a.len>2{a[..]}else{c[..]};let h=keep(v);fill(a,24);print(h.v.len);", False),
        ("projected-consumed", "let g=Group{Hold{a[..]}};let u=g.h.v[0];fill(a,24);print(u);", True),
        ("projected-held", "let g=Group{Hold{a[..]}};let u=&g.h.v[0];fill(a,24);print(u);", False),
        ("fixed-consumed", "let g=[Hold{a[..]}];let u=g[0].v[1];fill(a,24);print(u);", True),
        ("fixed-held", "let g=[Hold{a[..]}];let u=&g[0].v[1];fill(a,24);print(u);", False),
        ("fixed-record", "let h=[Hold{c[..]},Hold{b[..]}];fill(a,24);print(h[1].v.len);", True),
        ("fixed-alias", "let h=[Hold{c[..]},Hold{a[..]}];fill(a,24);print(h[1].v.len);", False),
        ("fixed-ended", "let h=[Hold{a[..]}];print(h[0].v.len);fill(a,24);", True),
        ("choose", "let v=if a.len>2{b[..]}else{c[..]};fill(a,24);print(v.len);", True),
        ("choose-left", "let v=if a.len>2{a[..]}else{c[..]};fill(a,24);print(v.len);", False),
        ("choose-right", "let v=if a.len>2{b[..]}else{a[..]};fill(a,24);print(v.len);", False),
        ("returned-view", "let v=project(b);fill(a,24);print(v.len);", True),
        ("returned-same", "let v=project(a);fill(a,24);print(v.len);", False),
        ("prior-projection", "let q=a[..];print(q[0]);fill(a,24);", True),
        ("later-projection", "let q=a[..];fill(a,24);print(q[0]);", False),
        ("copied", "var h=Hold{a[..]};let q=h;h.v=c[..];fill(a,24);print(q.v);", False),
    ]:
        yield "aggregate-"+label, base.replace("BODY", body), ok, ok
    body = "let h=Group{Hold{b[..]}};let k=project(h.h.v);fill(a,24);print(k.len);"
    yield "projected-to-helper", base.replace("BODY", body), True, False
    for mutation in ("h.v=a[..];", "save(h,a[..]);", "let r=&h;r.v=a[..];"):
        for late in ('h.v="str";', 'save(h,"str");', 'h.v=b[..];'):
            body = 'let h=Hold{"init"};'+mutation+'fill(a,24);print(h.v);'+late
            yield "overwrite-"+mutation+late, base.replace("BODY", body), False, False


class Costs(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.path = Path(directory.name) / "main.goose"

    def run_lint(self, source, status, *args):
        self.path.write_bytes(source.encode())
        rc, output, err = lint("--performance-only", "--json", *args, self.path)
        self.assertEqual((rc, err), (status, ""), (output, source))
        self.assertEqual(self.path.read_bytes(), source.encode())
        return json.loads(output)

    def verify(self, source, rule, accepted, reason=None, manual=False):
        status = int(accepted and not manual)
        flags = ["--advice"] if manual else []
        actual = self.run_lint(source, status, *flags)
        all_rows = self.run_lint(source, status, "--explain-skipped", *flags)
        self.assertEqual(actual, [r for r in all_rows if not r["evidence"].get("skipped")])
        self.assertEqual([r["rule"] for r in all_rows], [rule], (source, all_rows))
        row = all_rows[0]
        self.assertEqual(row["severity"], "warning" if status else "advice")
        self.assertEqual(len(actual), int(bool(accepted)))
        if not accepted:
            self.assertTrue(row["evidence"]["skipped"])
            if reason:
                self.assertEqual(row["evidence"]["skipped"], reason)
            self.assertNotIn("fix", row)
            self.assertEqual(self.run_lint(source, 0, *flags, "--no-fixes"), [])
        elif manual:
            self.assertNotIn("fix", row)
        else:
            fix = row["fix"]
            self.assertEqual(fix["range"], row["range"])
            self.assertEqual(self.run_lint(edit(source.encode(), [fix]).decode(), 0), [])
        return row

    def test_saved_integer_fills(self):
        for ty in ("u8","i8","u16","i16","u32","i32","u64","i64"):
            for count,header in [(15,"15"),(16,"16"),(32,"0..32"),(16,"2147483631..2147483647")]:
                for saved in (False,True):
                    name="value" if saved else "v"
                    decl="let value=v;" if saved else ""
                    src=f"""fn visit(v:{ty}){{
    {decl}
    var a:{ty}[..32]=[];
    for i in {header} {{ a.push({name}); }}
    print(a);
}}
fn main(){{visit(5); visit(7);}}"""
                    with self.subTest(ty=ty,header=header,name=name):
                        row=self.verify(src,"bounded-fill",count>=16,"short-fill")
                        e=row["evidence"]
                        self.assertEqual((e["input"],e["iterations"],e["spaceFor"]),(name,count,32))
                        if count>=16:
                            self.assertEqual(row["fix"]["newText"],f"a.resize({count}, {name});")
        # A previous saved operand consumes exactly one slot.
        src="""fn visit(v:u8){
    var a:u8[..17]=[];a.push(v);
    for i in 1..17 {a.push(v);}
    print(a);
}
fn main(){visit(5);}"""
        row=self.verify(src,"bounded-fill",True)
        self.assertEqual(row["fix"]["newText"],"a.resize(a.len + 16, v);")
        self.assertEqual(row["evidence"]["spaceFor"],16)
        self.assertEqual(self.run_lint(src.replace("..17]","..16]"),0),[])
        crlf=src.replace(" {a.push(v);}"," {\n        a.push(v);\n    }").replace("\n","\r\n")
        row=self.verify(crlf,"bounded-fill",True)
        self.assertEqual(row["fix"]["newText"],"a.resize(\r\n        a.len + 16, v\r\n    );")

    def test_saved_fill_barriers(self):
        for decl,header,value in [
            ("","16","i"), ("","3..19","i"),
            ("var b=v;","16","b"), ("","16","v+1"),
            ("","16","next(v)"), ("","16","n[0]"), ("","16","bump(n)"),
            ("","16","(v)"), ("","16","/*keep*/v"), ("","16","v/*keep*/"),
            ("","16","\n v"), ("","0/*keep*/..16","v"), ("","1..(17)","v"),
            ("","v..17","v"), ("","0..v","v"), ("","(16)","v"),
            ("","17..1","v"), ("","0..2147483648","v"), ("","v","v"),
        ]:
            with self.subTest(value=value,header=header):
                src=f"""fn next(a:i64)->i64{{print(a);return a;}}
fn bump(a:i64[2]&)->i64{{a[0]+=1;return a[0];}}
fn visit(v:i64){{
    var n:i64[2]=[1,2];
    {decl}
    var a:i64[..32]=[];
    for i in {header} {{a.push({value});}}
    print(a,n);
}}
fn main(){{visit(16);}}"""
                self.assertEqual(self.run_lint(src,0),[])
        src="""fn fill(a:u8[..]&,v:u8){
    assert(a.cap-a.len>=16);
    for i in 16{a.push(v);}
}
fn main(){
    var a:u8[..]=[..36];a.resize(20,1);
    let slice=a[..3];
    fill(a,9);
    print(a,slice);
}"""
        self.verify(src,"bounded-fill",False,"possible-loan")
        released=src.replace("fill(a,9);","print(slice);fill(a,9);").replace("print(a,slice)","print(a)")
        self.verify(released,"bounded-fill",True)
        self.verify(released.replace("fn fill","export fn fill"),"bounded-fill",False,"open-caller")

    def test_dictionary_probe_share(self):
        for size in (1, 2, 4, 5, 8, 15, 16, 17, 63, 512, 4096):
            for hits in sorted({1, 4, size, (size+3)//4, (size+3)//4-1}):
                if hits > size or hits<=0:
                    continue
                for direction in ("up","down"):
                    pos = size-hits if direction=="up" else hits-1
                    step = "+=" if direction=="up" else "-="
                    if hits==1:
                        rule = "remove-once"
                        body = f"if d.contains({pos}){{d.remove({pos});}}"
                    else:
                        rule = "remove-loop"
                        body = f"var k={pos};while d.contains(k){{d.remove(k);k{step}1;}}"
                    src = f"""import std;
import dictionary;
fn main(){{
    var d=dictionary<i64,i64>{{}};
    for it in 9{{
        for j in {size}{{d.insert(j,it+j);}}
        {body}
    }}
    print(d.count);
}}"""
                    with self.subTest(size=size,hits=hits,direction=direction):
                        minimum = 1 if hits==1 else 4
                        per_hit = 2 if hits==1 else 4
                        allowed = hits>=minimum and per_hit*hits>=size
                        why = "hit-rate" if hits<minimum else "setup-share"
                        row=self.verify(src,rule,allowed,why)
                        facts=row["evidence"]
                        self.assertEqual(facts["setupInsertionsMax"],size)
                        self.assertEqual(facts["minimum"],hits)
                        self.assertEqual(facts["threshold"],
                                         max(minimum,(size+per_hit-1)//per_hit))
                        if not allowed and hits>=minimum:
                            lo,hi=span(src.encode(),facts["blocker"]["range"])
                            self.assertEqual(src[lo:hi],"for")

    def test_competing_dictionary_work_in_callers(self):
        prefix="""import std;
import dictionary;
fn point(d:dictionary<i64,i64>&,k:i64){
    d.insert(k,k);
    if d.contains(k){d.remove(k);}
}
fn relay(k:i64,d:dictionary<i64,i64>&){point(d,k);}
fn mix(k:i64)->i64 {var v=k;for j in 128 {v+=j;}return v;}
fn main(){
    var d=dictionary<i64,i64>{};
    var other=dictionary<i64,i64>{};
    var total=3;
    relay(9,d);
"""
        setup="for j in 512{d.insert(j,it+j);}"
        for before,after,call,allowed in [
            ("","","relay(k,d);",True),
            ("let y=it+1;","total+=it;","point(d,k);",True),
            (setup,"","relay(k,d);",False),
            ("",setup,"relay(k,d);",False),
            (setup.replace("d.insert","other.insert"),"","relay(k,d);",False),
            (setup,"","if it%2==0{point(d,k);}",False),
            ("","print(d.count);","point(d,k);",False),
            ("","","point(d,mix(k));",False),
            ("","","point(d,(k+it)%128);",True),
            ("","","point(d,(k+it)%127);",False),
            ("var a:i64[32]=[1;32];","","point(d,a[it%32]);",False),
            ("","total+=it;"*5,"point(d,k);",True),
            ("","total+=it;"*6,"point(d,k);",False),
            ("","total+=it;"*5,"relay(k,d);",False),
            ("","total+=(total+it)%117;"*4,"relay(k,d);",False),
        ]:
            with self.subTest(before=before,after=after,call=call):
                src=prefix+f"""    for it in 64{{
        {before}
        let k=it%128;
        {call}
        {after}
        total+=d.count+it;
    }}
    print(total,other.count,d.count);
}}"""
                row=self.verify(src,"remove-once",allowed,"competing-work")
                self.assertEqual(row["evidence"]["setupInsertionsMax"],1)
                if not allowed:
                    self.assertIn("blocker",row["evidence"])
        solo=prefix+"print(d.count);}"
        self.verify(solo,"remove-once",True)
        self.verify(solo.replace("fn point","export fn point"),"remove-once",False,"open-caller")

    def test_scalar_work_in_repeated_deletions(self):
        src="""import std;
import dictionary;
fn again(i:i64)->bool{var t=i;for j in 64{t+=j;}return t<4096;}
fn main(){
    var d=dictionary<i64,i64>{};
    var i=0;
    var a:i64[32]=[1;32];
    while TEST {
        let k=i%128;
        d.insert(k,VALUE);
        if d.contains(k){d.remove(k);}
        i+=1;
    }
    print(d.count,i,a.len);
}"""
        for condition,expr,allowed in [
            ("i<16","i",True),
            ("i<16","i*2+k",True),
            ("i<16","(i*2+k)+1",False),
            ("i<16","a[2]",False),
            ("i<16","i%127",False),
            ("again(i)","i",False),
        ]:
            with self.subTest(condition=condition,expr=expr):
                body=src.replace("VALUE",expr).replace("TEST",condition)
                row=self.verify(body,"remove-once",allowed,"competing-work")
                if not allowed:
                    self.assertIn("blocker",row["evidence"])

    def test_batch_share_at_every_call(self):
        src="""import std;
import dictionary;
fn visit(n:i64,start:i64){
    var d=dictionary<i64,i64>{};
    for j in n{ d.insert(j,j); }
    var k=start;
    while d.contains(k){ d.remove(k); k+=1; }
    print(k,d.count);
}
fn main(){ visit(16,12); visit(16,5); }"""
        self.verify(src,"remove-loop",True)
        mixed=src.replace("visit(16,5);","visit(4096,4092);")
        self.verify(mixed,"remove-loop",False)
        unknown=src.replace("visit(16,5);","visit(16,17);")
        self.verify(unknown,"remove-loop",False,"hit-rate")
        long=src.replace("visit(16,5);","visit(17,12);")
        row=self.verify(long,"remove-loop",False,"setup-share")
        self.assertEqual(row["evidence"]["minimum"],4)
        self.assertEqual(row["evidence"]["setupInsertionsMax"],17)

    def test_runtime_controls(self):
        src = (Path(__file__).parent / "performance" / "runtime_controls.goose").read_text()
        self.assertEqual(self.run_lint(src, 0, "--advice"), [])
        rows = self.run_lint(src, 0, "--advice", "--explain-skipped")
        self.assertEqual(rows, self.run_lint(src, 0, "--explain-skipped", "--no-fixes"))
        self.assertEqual([(r["rule"],r["evidence"]["skipped"]) for r in rows], [
            ("prefix-test","early-hit"),
            ("duplicate-hash","division-chain"),
            ("duplicate-hash","overlapping-store"),
            ("first-byte-test","unused-result"),
            ("reuse-suffix","search-window"),
            ("reuse-prefix","repeated-input"),
            ("repeat-trim","trim-window"),
            ("wide-byte-load","page-offset"),
            ("resize-zero","repeated-setup"),
        ])
        self.assertTrue(all(r["severity"]=="advice" and "fix" not in r for r in rows))
        status, patch, details = lint("--diff", "--performance-only", "--explain-skipped", self.path)
        self.assertEqual((status,patch), (0,""))
        self.assertIn("page-offset", details)
        self.assertIn("between 1 and 103 candidate starts", details)
        self.assertEqual(self.path.read_text(), src)

    def test_trim_bounds(self):
        for label, func, argument, maximum in [
            ("empty", "trim", "", 0),
            ("language-trim", "trim", r"\t\nok\x0b\x0c", 4),
            ("ended", "trim_end", "      long x", 0),
            ("started", "trim_start", "x            ", 0),
            ("both", "trim", "   text ", 4),
            ("nul", "trim", r"  \0      \0  ", 4),
            ("high", "trim", r"  \x80               \xff ", 3),
            ("no-space", "trim", "x"*254, 0),
            ("dominates", "trim", " "*1023, 1023),
            ("both-exceed", "trim", "   x  ", 5),
            ("ends", "trim_end", " "*9, 9),
            ("front", "trim_start", r"\x0c\x0b\n\r\tZ", 6),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn cut(s:const u8[:])->i64{
    let t=ACTION(ACTION(s));return t.len;
}
fn main(){print(cut("ARG"));}
""".replace("ACTION",func).replace("ARG",argument)
                row = self.verify(source, "repeat-trim", maximum <= 4, "trim-window")
                e = row["evidence"]
                self.assertEqual(e["minimum"], 0)
                self.assertEqual(e["maximum"], maximum)
                self.assertEqual(e["ceiling"], 4)
                self.assertEqual(e["checkedPaths"], 1)
                self.assertEqual(e["metric"], "whitespace bytes removed by the inner trim")
                if maximum > 4:
                    self.assertIn("blocker", e)

    def test_trim_stop_byte(self):
        for label, body, allow, maximum in [
            ("none", "print(run(a));", True, 0),
            ("front", "a[0]=32;print(run(a));", True, 1),
            ("both", "a[0]=32;a[63]=32;print(run(a));", True, 2),
            ("middle", "a[33]=32;print(run(a));", True, 0),
            ("chain", "let b=a[3..];b[0]=32;b[1]=9;print(run(b));", True, 2),
            ("right", "a[63]=32;a[62]=32;a[61]=32;print(run(a));", True, 3),
            ("helper", "touch(a);print(run(a));", True, 1),
            ("short", "let b=a[..4];for &x in b{x=32;}print(run(b));", True, 4),
            ("hidden", "let p=a[..];dirty(p);print(run(a));", False, 64),
            ("later", "print(run(a));dirty(a);", True, 0),
            ("earlier", "dirty(a);print(run(a));", False, 64),
            ("back", "for i in 12{print(run(a));dirty(a);}", False, 64),
            ("dead", "if false{dirty(a);}print(run(a));", True, 0),
            ("slice", "dirty(a);print(run(a[5..]));", True, 0),
            ("literal", 'print(run(a));print(run("          "));', False, 10),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn cut(s:const u8[:])->i64{let t=trim_start(trim(s));return t.len;}
fn run(v:const u8[:])->i64{return cut(v);}
fn touch(s:u8[:]){s[0]=32;}
fn dirty(s:u8[:]){s[0]=32;s[1]=32;s[2]=32;s[3]=32;s[4]=32;}
fn main(){var a:u8[>..]=[];a.resize(64,97);BODY}""".replace("BODY",body)
                row = self.verify(source,"repeat-trim",allow,"trim-window")
                self.assertEqual(row["evidence"]["maximum"], maximum)
                if label == "back":
                    self.assertTrue(row["evidence"]["backEdge"])
                    self.assertEqual(row["evidence"]["readBytes"], {"start": 0, "end": 1})

    def test_trim_view_result(self):
        for label, use, take in [
            ("discard", "", False),
            ("descriptor", "let tmp=t;", False),
            ("length", "let tmp=t.len;", False),
            ("output", "print(t);", True),
            ("direct", "print(t.len);", True),
            ("copy", "let tmp=t;print(tmp.len);", True),
            ("slice", "let tmp=t[..];print(tmp.len);", True),
            ("consumer", "print(size(t));", True),
            ("argument", "let tmp=size(t);", False),
        ]:
            with self.subTest(case=label):
                src = """import std;
fn size(s:const u8[:])->i64{return s.len;}
fn cut(s:const u8[:]){let t=trim_end(trim(s));USE}
fn main(){cut("word");}""".replace("USE",use)
                self.verify(src,"repeat-trim",take,"unused-result")

    def test_reset_iteration(self):
        for label, work, reason, token in [
            ("ordinary", "RESET total+=i+a.len;", "", ""),
            ("mask", "RESET total+=i%128;", "", ""),
            ("assign", "RESET total=i*13;", "", ""),
            ("negative", "RESET total-=i;", "", ""),
            ("local", "RESET let v=(i+1)&511;total+=v;", "", ""),
            ("masked-feedback", "RESET total+=(total%128)+i;", "scalar-feedback", "total"),
            ("shift-feedback", "RESET total=(total>>1)^i;", "scalar-feedback", "total"),
            ("index-feedback", "RESET total+=source[(i+total)&63];", "scalar-feedback", "total"),
            ("call-feedback", "RESET total=fold(total+i);", "scalar-feedback", "total"),
            ("copy-feedback", "let x=total;RESET total+=x&31;", "scalar-feedback", "total"),
            ("late-feedback", "RESET total+=i;total=total&511;", "scalar-feedback", "total"),
            ("silent-feedback", "RESET total%=128;", "scalar-feedback", "%="),
            ("shift-update", "RESET total>>=1;", "scalar-feedback", ">>="),
            ("xor-update", "RESET total^=i;", "scalar-feedback", "^="),
            ("dead-read", "if false{total+=total;}RESET total+=i;", "", ""),
            ("shift", "RESET total+=((i as! u64)/8) as! i64;", "", ""),
            ("static", "if true{RESET}else{total+=i%17;}", "", ""),
            ("dead", "if false{total+=i%17;}RESET", "", ""),
            ("once", "for j in 1{total+=j;}RESET", "", ""),
            ("divide", "RESET total+=i/7;", "competing-work", "/"),
            ("signed", "RESET total+=i/8;", "competing-work", "/"),
            ("chain", "RESET total+=(total%71)*3+i;", "competing-work", "%"),
            ("update", "RESET total%=71;", "competing-work", "%="),
            ("callee", "RESET total+=mix(i);", "competing-work", "%"),
            ("nested", "for j in 4{total+=j;}RESET", "competing-work", "for"),
            ("output", "RESET print(i);", "competing-work", "print"),
            ("conditional", "if i%1024==0{RESET}", "variable-path", "if"),
            ("continue", "if i%2==0{continue;}RESET", "variable-path", "if"),
            ("guarded-call", "sometimes(a,i);", "variable-path", "if"),
            ("mixed", "RESET if i%2==0{release(a);}", "variable-path", "if"),
        ]:
            for direct in (True, False):
                if direct and label in ("guarded-call", "mixed"):
                    continue
                with self.subTest(case=label, direct=direct):
                    reset = "a.clear();a.resize(0);"
                    body = work.replace("RESET", reset if direct else "release(a);")
                    defs = "" if direct else "fn release(a:u8[>..]&){"+reset+"}"
                    if label=="guarded-call":
                        defs+="fn sometimes(b:u8[>..]&,j:i64){if j%32==0{release(b);}}"
                    src = defs + """fn mix(x:i64)->i64{return x%231+5;}
fn fold(x:i64)->i64{return (x<<2)^((x>>3)&255);}
fn main(){
 let source:i64[64]=[7;64];
 var a:u8[>..]=[];var total=7;
 for i in 4096{BODY total+=a.len;}
 print(total);
}""".replace("BODY",body)
                    row = self.verify(src,"resize-zero",not reason,reason)
                    if reason:
                        e = row["evidence"]
                        point = e["blocker"]
                        self.assertEqual(src[slice(*span(src.encode(),point["range"]))],token)
                        self.assertEqual(e["maximum"],0)

    def test_reset_destinations(self):
        for label, work, blocker in [
            ("one", "a+=i;", ""),
            ("twice", "a+=i;a-=i;", ""),
            ("locals", "let x=i&31;let y=i&7;a+=x+y;", ""),
            ("two", "a+=i;b+=i;", "b"),
            ("subtract", "a+=i;b-=i;", "b"),
            ("written", "b=i;a=i;", "a"),
            ("opaque", "a+=i;b+=i;c+=i;d+=i;", "b"),
            ("inactive", "if false{b+=i;}a+=i;", ""),
            ("active", "a+=i;if true{d+=i;}", "d"),
        ]:
            for reset in ("data.clear();data.resize(0);", "release(data);"):
                for before in (False, True):
                    with self.subTest(case=label, reset=reset, before=before):
                        body = work+reset if before else reset+work
                        src = """fn release(z:u8[>..]&){z.clear();z.resize(0);}
fn main(){
 var data:u8[>..]=[];
 var a=3;var b=4;var c=5;var d=6;
 for i in 4096{BODY}
 print(a,b,c,d,data.len);
}""".replace("BODY",body)
                        row = self.verify(src,"resize-zero",not blocker,
                                          "multiple-destinations" if blocker else "")
                        if blocker:
                            evidence = row["evidence"]
                            point = evidence["blocker"]
                            self.assertEqual(src[slice(*span(src.encode(),point["range"]))],blocker)
                            self.assertEqual(evidence["maximum"],0)

    def test_reset_update_chain(self):
        # The cost of the same accumulator updated many times can
        # overwhelm even an otherwise empty iteration.
        for work, marker in [
            ("a+=i;", ""),
            ("a+=i*13+b.len;a-=i*15+b.len;", ""),
            ("a+=i;a+=i;if false{a+=2;}", ""),
            ("a+=i;a-=i;a+=i*17+b.len;", "a+=i*17"),
            ("a=i;a=i+1;a=i+2;", "a=i+2"),
            ("a+=i;let k=i*7;a+=k;if true{a-=i;}", "a-=i"),
            ("a+=i;for j in 1{a+=j;}a-=i;", "a-=i"),
            ("".join(f"a+=i*{13+2*j}+b.len;" for j in range(11)), "a+=i*17"),
        ]:
            for reset in ("b.clear();b.resize(0);","release(b);"):
                for before in (False,True):
                    with self.subTest(work=work, reset=reset, before=before):
                        body = work+reset if before else reset+work
                        src = """fn release(z:u8[>..]&){z.clear();z.resize(0);}
fn main(){
 var b:u8[>..]=[];var a=3;
 for i in 4096{BODY}
 print(a,b.len);
}""".replace("BODY",body)
                        row = self.verify(src,"resize-zero",not marker,
                                          "repeated-updates" if marker else "")
                        if marker:
                            point = row["evidence"]["blocker"]["range"]
                            start = src.index(marker)
                            self.assertEqual(span(src.encode(),point),(start,start+1))

    def test_reset_competing_expressions(self):
        # Keep a single scalar destination. An index can lose time
        # on its own. A long expression can hide behind a single store.
        for work, reason, token, bound in [
            ("a+=i*13+b.len;", "", "", 0),
            ("a+=i+1+2+3+4+5+6;", "", "", 0),
            ("a+=i+1+2+3+4+5+6+7;", "expression-cost", "+", 7),
            ("a+=i+1+2+3+4+5+6+7+8+9;", "expression-cost", "+", 9),
            ("let k=i*3+1;let j=k*7+2;a+=j*9+1+3;", "expression-cost", "*", 7),
            ("a+=mix(i)+mix(i);", "expression-cost", "", 7),
            ("a+=mix(i);", "", "", 0),
            ("a+=b.len+b.len+b.len+b.len;", "expression-cost", "", 7),
            ("a+=xs[(i+1)&127];a+=i*13+b.len;", "indexed-work", "[", 0),
            ("a+=read(xs,i&127);", "indexed-work", "[", 0),
            ("if false{a+=xs[1];}a+=i;", "", "", 0),
            ("if true{a+=xs[1];}a+=i;", "indexed-work", "[", 0),
            ("for j in 0{a+=xs[j];}a+=i;", "", "", 0),
        ]:
            for reset in ("b.clear();b.resize(0);","release(b);"):
                for before in (False,True):
                    with self.subTest(work=work, reset=reset, before=before):
                        body = work+reset if before else reset+work
                        src = """fn release(z:u8[>..]&){z.clear();z.resize(0);}
fn read(xs:const i64[:],j:i64)->i64{return xs[j];}
fn mix(j:i64)->i64{return (j*7+11)&255;}
fn main(){
 var b:u8[>..]=[];var a=3;let xs:i64[128]=[71;128];
 for i in 4096{BODY}
 print(a,b.len);
}""".replace("BODY",body)
                        row = self.verify(src,"resize-zero",not reason,reason)
                        if not reason:
                            continue
                        e = row["evidence"]
                        point = e["blocker"]["range"]
                        if token:
                            self.assertEqual(src[slice(*span(src.encode(),point))],token)
                        if bound:
                            self.assertEqual((e["maximum"],e["ceiling"]), (bound,6))
                            self.assertEqual(e["metric"], "checked expression nodes per iteration")

    def test_reset_payload(self):
        for label, work, amount in [
            ("length", "total+=a.len;", 0),
            ("push", "a.push(3);", 1),
            ("resize", "a.resize(4,3);", 4),
            ("at-limit", "for j in 4{a.push(2);}", 4),
            ("over", "for j in 5{a.push(2);}", 5),
            ("both", "a.resize(4,3);a.push(4);", 5),
            ("larger", "a.resize(256,2);", 256),
            ("append", "a.append(seed);", 9),
            ("unused-other", "b.resize(100,2);", 100),
            ("no-payload", "b.append(seed[..0]);", 0),
            ("peer-empty", "b.clear();", 0),
            ("first-append", "a.append(seed[..1]);", 1),
            ("dead", "if false{a.resize(100,2);}", 0),
            ("helper", "prepare(a);", 9),
            ("helper-other", "prepare(b);", 9),
            ("alias", "let dst=&a;prepare(dst);", 9),
            ("alias-other", "let dst=&b;prepare(dst);", 9),
            ("nested", "for j in 3{for k in 2{a.push(4);}}", 6),
            ("interval", "for j in 11..15{a.push(3);}", 4),
            ("repeated-call", "for j in 3{prepare(a);}", 27),
            ("unbounded", "while a.len<8{a.push(4);}", None),
            ("other-loop", "while b.len<8{b.push(4);}", None),
            ("index", "a.push(4);a[0]=3;", 2),
        ]:
            for site in ("before","after"):
                with self.subTest(case=label, site=site):
                    call = "release(a);"
                    body = work + call if site == "before" else call + work
                    source = """fn release(buf:u8[>..]&){buf.clear();buf.resize(0);}
fn prepare(buf:u8[>..]&){buf.resize(9,65);}
fn main(){
 var a:u8[>..]=[];var b:u8[>..]=[];let seed:u8[9]=[3;9];
 var total=0;
 for i in 12{BODY total+=a.len;}
 print(total);
}""".replace("BODY",body)
                    allowed = amount == 0
                    peer = "other" in label
                    reason = "competing-writes" if peer else "refill-cost"
                    row = self.verify(source, "resize-zero", allowed, reason)
                    e = row["evidence"]
                    self.assertEqual(e["minimum"],0)
                    self.assertEqual(e.get("maximum"),amount)
                    self.assertEqual(e["ceiling"],0)
                    self.assertEqual(e["metric"], "elements requested by other buffers per iteration"
                                     if peer else "elements requested by buffer writes per iteration")
                    if not allowed:
                        self.assertIn("blocker",e)

    def test_reset_loop_in_callee(self):
        for args, separate in [
            ("run(a,b);",True), ("run(a,a);",False),
            ("run(a,b);run(b,a);",True), ("run(a,b);run(b,b);",False),
            ("run(a,b);if false{run(a,a);}",True),
        ]:
            with self.subTest(args=args):
                source = """fn run(x:u8[>..]&,y:u8[>..]&){
 for i in 6{y.resize(10,4);x.clear();x.resize(0);print(x.len);}
}
fn main(){var a:u8[>..]=[];var b:u8[>..]=[];ARGS}""".replace("ARGS",args)
                reason = "competing-writes" if separate else "refill-cost"
                row = self.verify(source,"resize-zero",False,reason)
                e = row["evidence"]
                self.assertEqual(e["maximum"],10)
                self.assertEqual("other buffers" in e["metric"],separate)
                self.assertIn("blocker", e)

    def test_reset_owner_lifetime(self):
        for label, body, take in [
            ("outside", "var b:u8[>..]=[];for i in 12{use(b);}", True),
            ("per-trip", "for i in 12{var b:u8[>..]=[];use(b);}", False),
            ("outer-loop", "for i in 2{var b:u8[>..]=[];for j in 3{use(b);}}", False),
            ("two-loops", "var b:u8[>..]=[];for i in 2{for j in 3{use(b);}}", True),
            ("mixed", "var a:u8[>..]=[];use(a);for i in 12{var b:u8[>..]=[];use(b);}", False),
            ("dead", "var a:u8[>..]=[];use(a);if false{for i in 12{var b:u8[>..]=[];use(b);}}", True),
        ]:
            with self.subTest(case=label):
                source = ("fn reset(b:u8[>..]&){b.clear();b.resize(0);b.push(2);}"
                          "fn use(v:u8[>..]&){reset(v);}fn main(){" + body + "}")
                repeated = label in ("outside", "two-loops")
                self.verify(source, "resize-zero", take and not repeated,
                            "refill-cost" if repeated else "repeated-setup")
                row = self.verify(source.replace("b.push(2);",""), "resize-zero", take, "repeated-setup")
                if take:
                    self.assertIn("outside repeated code", row["evidence"]["ownership"])
                else:
                    self.assertIn("blocker", row["evidence"])
        for initializer in ("", "b.clear();"):
            for context, take in [("go();", True), ("for i in 12{go();}", False),
                                  ("var j=1;while j>0{go();j-=1;}", False),
                                  ("loop{go();break;}", False)]:
                with self.subTest(pre=initializer, calls=context):
                    src = ("fn allocate(){var b:u8[>..]=[];" + initializer +
                           "b.resize(0);print(b.len);}fn go(){allocate();}fn main(){" + context + "}")
                    self.verify(src, "resize-zero", take, "repeated-setup")

    def test_fresh_reset(self):
        for ty in ("u8", "u32", "i64"):
            for gap in ["", " ", "\n    ", "\r\n\t", "\r\n\n  "]:
                with self.subTest(ty=ty, gap=gap):
                    pre = f'fn main(){{print("🪿");var b:{ty}[>..]=[];'
                    end = "b.push(3);print(b,b.len,src_line());}"
                    source = pre + gap + "b.resize(0);" + end
                    row = self.verify(source, "resize-zero", True)
                    fixed = edit(source.encode(), [row["fix"]]).decode()
                    self.assertEqual(pre + gap.rstrip(" \t") + end, fixed)
                    self.assertIn("empty declaration", row["evidence"]["fact"])
        template = "fn main(){var b:u8[>..]=[];BEFOREb.resize(0);print(b);}"
        for before in ("/*keep*/ ", "//keep\n  ", "print(42);", "let v=b[..];", "b.push(3);"):
            with self.subTest(before=before):
                self.verify(template.replace("BEFORE", before), "resize-zero", False, "buffer-history")
        for initial in ("[3,4]", "[..4]"):
            with self.subTest(initial=initial):
                source = template.replace("BEFORE", "").replace("=[];", "=" + initial + ";")
                self.assertEqual(self.run_lint(source, 0), [])
        for call in ("(b).resize(0);", "b./*keep*/resize(0);", "b.resize(0,7);", "b.resize(0)"):
            with self.subTest(call=call):
                suffix = "}" if call[-1] != ";" else "print(b);}"
                self.assertEqual(self.run_lint("fn main(){var b:u8[>..]=[];" + call + suffix, 0), [])

    def test_consecutive_resets(self):
        pre = "fn main(){var a:u8[>..]=[];a.resize(15,1);a."
        end = "print(a,src_line());}"
        for gap in ["", " ", "\n    ", "\r\n\t", "\r\n\n  "]:
            with self.subTest(gap=gap):
                source = pre + "clear();" + gap + "a.resize(0);" + end
                row = self.verify(source, "resize-zero", True)
                after = pre + "clear();" + gap.rstrip(" \t") + end
                self.assertEqual(edit(source.encode(), [row["fix"]]), after.encode())
                self.assertEqual(row["evidence"]["operations"], 2)
                self.assertIn("after clear", row["evidence"]["fact"])
                self.path.write_bytes(source.encode())
                rc, patch, err = lint("--performance-only", "--diff", self.path)
                self.assertEqual(rc, 1)
                self.assertIn("warning[resize-zero]", err)
                hunk = patch.splitlines()[3:]
                self.assertEqual([line[1:] for line in hunk if line.startswith((" ", "+"))],
                                 after.splitlines())
                self.assertEqual(self.path.read_bytes(), source.encode())
        for calls in ["clear(); /* keep */ a.resize(0);", "clear(); // keep\n a.resize(0);",
                      "clear(/**/);a.resize(0);", "clear();a.resize(0,1);",
                      "clear();a.push(1);a.resize(0);", "clear();a./* keep */resize(0);"]:
            with self.subTest(calls=calls):
                self.assertEqual(self.run_lint(pre + calls + end, 0), [])
        other = "fn main(){var a:u8[>..]=[];var b:u8[>..]=[];b.push(2);a.clear();b.resize(0);print(b);}"
        self.assertEqual(self.run_lint(other, 0), [])

    def test_batch_needs_an_independent_guard_bound(self):
        actions = "a.pop();a.pop_n(2);a.pop();a.resize(a.len-2);"
        pre = "fn run(a:u8[>..]&,flag:bool){"
        calls = "}fn main(){var v:u8[>..]=[];v.resize(AMOUNT,3);run(v,true);EXTRA}"
        for label, amount, code, extra, ok in [
            ("normal", 6, "if a.len>=6{CUT}", "", True),
            ("strict", 6, "if a.len>5{CUT}", "", True),
            ("while", 13, "while a.len>=6{CUT}", "", True),
            ("eq", 6, "if a.len==6{CUT}", "", True),
            ("eq-miss", 7, "if a.len==6{CUT}", "", False),
            ("stricter", 7, "if a.len>=8{CUT}", "", False),
            ("rare", 2, "if a.len>=6{CUT}", "", False),
            ("another-short", 6, "if a.len>=6{CUT}", "v.clear();run(v,false);", False),
            ("another-large", 6, "if a.len>=6{CUT}", "v.resize(9,1);run(v,false);", True),
            ("another-equal", 6, "if a.len==6{CUT}", "v.resize(9,1);run(v,false);", False),
            ("other-test", 8, "if flag&&a.len>=6{CUT}", "", False),
            ("before", 7, "if a.len<6{return;}CUT", "", True),
            ("before-short", 3, "if a.len<6{return;}CUT", "", False),
            ("before-exact", 7, "if a.len!=6{return;}CUT", "", False),
            ("short-after", 8, "if a.len>2{a.pop_n(3);}if a.len>=6{CUT}", "", False),
            ("long-after", 9, "if a.len>2{a.pop_n(3);}if a.len>=6{CUT}", "", True),
            ("extra", 12, "if a.len>2{a.pop_n(3);a.clear();}if a.len>=6{CUT}", "", False),
        ]:
            with self.subTest(case=label):
                source = pre + code.replace("CUT", actions) + calls.replace("AMOUNT", str(amount)).replace("EXTRA", extra)
                row = self.verify(source, "guarded-pop", ok, "guard-frequency")
                self.assertEqual(row["evidence"]["operations"], 4)
                if ok:
                    self.assertEqual(row["fix"]["newText"], "pop_n(6);")
                    self.assertGreaterEqual(row["evidence"]["minimum"], row["evidence"]["threshold"])

    def test_rare_batch_in_a_helper(self):
        source = """fn trim(d:u8[>..]&){if d.len>=4{d.pop();d.pop();d.pop();d.pop();}}
fn main(){var data:u8[>..]=[];for i in 1024{data.resize(AMOUNT,1);trim(data);}}"""
        for expr, ok in [("4", True), ("3+i%2", False), ("(i%32)*4/31", False), ("i", False)]:
            with self.subTest(expr=expr):
                self.verify(source.replace("AMOUNT", expr), "guarded-pop", ok, "guard-frequency")

    def test_capacity_on_reference_and_field(self):
        source = (Path(__file__).parent / "performance" / "fields.goose").read_text()
        rows = self.run_lint(source, 1)
        self.assertEqual(rows,self.run_lint(source,1,"--advice"))
        self.assertEqual([r["evidence"]["spaceFor"] for r in rows],
                         [128,125,128,32,128,125,48,16,128])
        self.assertEqual([r["evidence"]["receiver"] for r in rows],
                         ["out"]*4 + ["b.words"]*2 + ["b.plain"]*2 + ["b.words"])
        self.assertEqual([r["rule"] for r in rows],
                         ["bounded-"+k for k in ("append","fill","fill","append",
                                                  "append","fill","append","fill","append")])
        for r in rows:
            self.assertTrue(r["fix"]["newText"].startswith(r["evidence"]["receiver"]+"."))
        self.assertEqual(self.run_lint(edit(source.encode(),[r["fix"] for r in rows]).decode(),0),[])

    def test_field_and_formal_barriers(self):
        head = """root struct Bag{data:u8[..32]=[],other:u8[..32]=[],grow:u8[>..]=[]}
fn run(b:Bag&){BODY print(b.data,b.other,b.grow);}
fn main(){var x=Bag{};run(x);}"""
        for body in [
            "b.data.clear();for i in 16{b.other.push(4);}",
            "b.data.clear();for i in 33{b.data.push(1);}",
            "b.data.resize(17,1);for i in 16{b.data.push(3);}",
            "b.data.clear();for i in 16{b./*why*/data.push(4);}",
            "b.data.clear();for i in 16{(b.data).push(4);}",
            "b.data.clear();for i in 16{b.data.push(i as! u8);}",
            "b.grow.resize(16,3);b.grow.pop_n(16);b.grow.push(0);for i in 16{b.grow.push(5);}",
            "b.grow.clear();for i in 16{b.grow.push(2);}",
            "b.grow.resize(16,3);b.grow.pop_n(16);let v=b.grow[..];for i in 16{b.grow.push(5);}print(v);",
        ]:
            with self.subTest(case=body):
                src = head.replace("BODY",body)
                self.assertEqual(self.run_lint(src,0),[])
                self.assertTrue(all("fix" not in r for r in self.run_lint(src,0,"--advice")))
        src = """fn fill(out:u8[..32]&){out.clear();for i in 16{out.push(7);}}
fn main(){var a:u8[..32]=[];fill(a);print(a);}"""
        self.verify(src,"bounded-fill",True)
        crlf = head.replace("BODY","b.data.clear();\r\nfor i in 16{\r\n  b.data.push(7);\r\n}\r\n")
        row = self.verify(crlf,"bounded-fill",True)
        self.assertEqual(row["fix"]["newText"],"b.data.resize(\r\n  16, 7\r\n);")

    def test_reserved_storage(self):
        source = (Path(__file__).parent / "performance" / "reserved.goose").read_text()
        expected = [("a", "append", 40), ("b", "fill", 32),
                    ("c", "append", 32), ("d", "fill", 49),
                    ("e", "append", 32), ("f", "append", 32),
                    ("g", "fill", 32), ("h", "append", 35)]
        rows = self.run_lint(source, 1)
        self.assertEqual(self.run_lint(source, 1, "--advice", "--explain-skipped"), rows)
        self.assertEqual(self.run_lint(source, 1, "--no-fixes"),
                         [{k: v for k, v in r.items() if k != "fix"} for r in rows])
        facts = [r["evidence"] for r in rows]
        self.assertEqual([(e["receiver"], r["rule"].split("-")[-1], e["spaceFor"])
                          for r, e in zip(rows, facts)], expected)
        self.assertEqual([e["iterations"] for e in facts], [32, 32, 32, 48, 32, 32, 32, 32])
        self.assertTrue(all(e["spaceFor"] >= e["iterations"] for e in facts))
        self.assertTrue(all(e["checkedPaths"] == 1 for e in facts))
        self.assertEqual([r["fix"]["newText"].replace("\n", "").replace(" ", "") for r in rows],
                         ["a.append(input);", "b.resize(32,314);", "c.append(input);",
                          "d.resize(d.len+48,5);", "e.append(input);", "f.append(input);",
                          "g.resize(g.len+32,11);", "h.append(input);"])
        rewritten = edit(source.encode(), [r["fix"] for r in rows]).decode()
        self.assertEqual(self.run_lint(rewritten, 0), [])

    def test_literal_only_program(self):
        # No other optimization or import should be needed to trigger
        # the initial candidate scan. In particular --advice is optional.
        for kind in ("..", ">.."):
            for loop, rule in [
                ("for i in 16{a.push(3);}", "bounded-fill"),
                ("for x in data{a.push(x);}", "bounded-append"),
            ]:
                with self.subTest(kind=kind, rule=rule):
                    source = ("fn run(data:u8[16]){var a:u8["+kind+"]=[..16];"
                              +loop+"print(a.len,a);}fn main(){run([1;16]);}")
                    row = self.verify(source, rule, True)
                    self.assertEqual(row["evidence"]["spaceFor"], 16)
                    self.assertEqual(self.run_lint(source, 1, "--advice"), [row])
                    self.assertEqual(self.run_lint(source, 1, "--no-fixes"),
                                     [{k: v for k, v in row.items() if k != "fix"}])
                    self.assertEqual(source[slice(*span(source.encode(), row["evidence"]["range"]))], "16")

    def test_asserted_free_capacity(self):
        for kind in ("..32", ".."):
            # A runtime prefix is unknown. The successful assertion stays
            # in place and the replacement must append to that prefix.
            init = "[]" if kind=="..32" else "[..n]"
            for cond, ops, room in [
                ("a.cap-a.len>=16", "", 16),
                ("16<=a.cap-a.len", "", 16),
                ("a.len+16<=a.cap", "", 16),
                ("a.cap>=16+a.len", "", 16),
                ("a.cap-16>=a.len", "", 16),
                ("a.len<=a.cap-16", "", 16),
                ("a.cap-a.len>15", "", 16),
                ("15<a.cap-a.len", "", 16),
                ("16==a.cap-a.len", "", 16),
                ("a.cap==a.len+16", "", 16),
                ("a.len+17<=a.cap", "a.push(9);", 16),
                ("a.len+18<=a.cap", "a.push(9);a.pop();", 18),
                ("a.cap-a.len>=15", "a.pop();", 16),
                ("a.cap-a.len>=19", r'a.append("é\n");', 16),
                ("a.cap-a.len>=15", "", None),
                ("a.cap-a.len>14", "", None),
                ("a.cap-a.len<=16", "", None),
                ("a.cap-a.len!=16", "", None),
                ("a.cap-a.len>=16", "a.push(1);", None),
                ("a.cap-a.len>=18", r'a.append("é\n");', None),
                ("a.cap-b.len>=16", "", None),
                ("b.cap-a.len>=16", "", None),
                ("a.cap>=16", "", None),
                ("a.cap>=a.len+n", "", None),
                ("a.cap-a.len>=16||n==32", "", None),
                ("a.cap-a.len>=16", "mutate(a);", None),
                ("a.cap-a.len>=16", "a.push(more(a));", None),
                ("a.cap-a.len>2147483647", "", None),
            ]:
                for rule,loop in [("bounded-fill","for i in 16{a.push(42);}"),
                                  ("bounded-append","for x in data{a.push(x);}")]:
                    with self.subTest(kind=kind,cond=cond,ops=ops,rule=rule):
                        src = f"""fn more(z:u8[{kind}]&)->u8{{z.push(7);return 9;}}
fn mutate(z:u8[{kind}]&){{z.push(3);}}
fn run(data:u8[16],n:i64){{
    var a:u8[{kind}]={init};var b:u8[..32]=[];
    a.resize(n/2,1);
    assert({cond});{ops}
    {loop}print(a,b,data[0]);
}}
fn main(){{run([3;16],32);}}"""
                        if room is None:
                            self.assertEqual(self.run_lint(src,0),[])
                            continue
                        row = self.verify(src,rule,True)
                        facts = row["evidence"]
                        self.assertEqual(facts["spaceFor"],room)
                        self.assertIn("asserted free capacity",facts["fact"])
                        self.assertIn(f"assert({cond});{ops}",edit(src.encode(),[row["fix"]]).decode())
                        self.assertEqual(row["fix"]["newText"],"a.resize(a.len + 16, 42);" if
                                         rule=="bounded-fill" else "a.append(data);")

    def test_capacity_on_selected_paths(self):
        for kind in ("..32", ".."):
            # Equality can supply the bound on either edge. A selected
            # arm of a boolean tree need not imply every comparison.
            for guard,positive in [
                ("a.cap-a.len>=16",True), ("a.cap-a.len<16",False),
                ("16>a.cap-a.len",False), ("a.len+16<=a.cap",True),
                ("a.len>a.cap-16",False), ("a.len+15>=a.cap",False),
                ("a.cap-a.len==16",True), ("16!=a.cap-a.len",False),
                ("!(a.cap-a.len<16)",True), ("!(a.cap-a.len>15)",False),
                ("flag && a.len+16<=a.cap",True), ("a.len+16<=a.cap && flag",True),
                ("a.cap-a.len<16 || flag",False), ("flag || a.cap-a.len<16",False),
                ("!(flag || !(a.len+16<=a.cap))",True),
            ]:
                for rule,loop in [("bounded-fill","for i in 16{a.push(42);}"),
                                  ("bounded-append","for x in data{a.push(x);}")]:
                    with self.subTest(kind=kind,guard=guard,rule=rule):
                        body = f"if {guard} {{ {loop} }}" if positive else f"if {guard} {{print(flag);}}else{{ {loop} }}"
                        init = "[]" if kind=="..32" else "[..n]"
                        head = f"""fn run(data:u8[16],flag:bool,n:i64){{
    var a:u8[{kind}]={init};a.resize(n/2,1);
"""
                        tail = " print(a,data[0]);}\nfn main(){run([3;16],true,32);}"
                        src = head+body+tail
                        row = self.verify(src,rule,True)
                        facts = row["evidence"]
                        self.assertEqual(facts["spaceFor"],16)
                        self.assertIn("branch proves free capacity",facts["fact"])
                        self.assertIn(guard,edit(src.encode(),[row["fix"]]).decode())
                        self.assertEqual(row["fix"]["newText"],"a.resize(a.len + 16, 42);" if
                                         rule=="bounded-fill" else "a.append(data);")
                        wrong = f"if {guard} {{}}else{{ {loop} }}" if positive else f"if {guard} {{ {loop} }}"
                        self.assertEqual(self.run_lint(head+wrong+tail,0),[])

    def test_capacity_early_return_and_jumps(self):
        example = """fn visit(a:u8[..]&,flag:bool){
    for k in 3 {
        if COND { SKIP }
        CHANGES
        for i in 16 { a.push(5); }
        print(a.len);
    }
}
fn main(){var x:u8[..]=[..38];x.push(3);visit(x,true);print(x);}"""
        for condition,changes,room in [
            ("a.cap-a.len<=15","",16),
            ("a.len+16>a.cap","",16),
            ("a.cap-a.len!=16","",16),
            ("a.cap-a.len<16 || flag","",16),
            ("a.len>a.cap-17","a.push(3);",16),
            ("a.len>a.cap-15","a.pop();",16),
            ("a.len+18>a.cap",'a.append("xy");',16),
            ("a.len+18>a.cap","a.push(3);a.pop();",18),
            ("a.cap-a.len<=14","",None),
            ("a.cap-a.len==16","",None),
            ("a.cap-a.len<16 && flag","",None),
            ("a.len+16>a.cap","a.push(3);",None),
            ("a.cap-a.len>=16","",None),
            ("a.cap-a.len<16","if flag{a.push(1);}",None),
        ]:
            for jump in ("return;","continue;","break;"):
                with self.subTest(condition=condition,changes=changes,jump=jump):
                    src=example.replace("COND",condition).replace("SKIP",jump).replace("CHANGES",changes)
                    if room is None:
                        self.assertEqual(self.run_lint(src,0),[])
                    else:
                        row=self.verify(src,"bounded-fill",True)
                        self.assertEqual(row["evidence"]["spaceFor"],room)
                        self.assertIn(jump,edit(src.encode(),[row["fix"]]).decode())

    def test_no_room_from_another_path_or_effect(self):
        src="""fn more(x:u8[..]&)->bool{x.push(0);return true;}
fn visit(a:u8[..]&,b:u8[..]&,flag:bool){
    CONTROL
    print(a,b);
}
fn main(){var x:u8[..]=[..16];var y:u8[..]=[..18];visit(x,y,true);}"""
        for control in [
            "if a.cap-a.len>=16 && more(a) { BODY }",
            "if more(a) && a.cap-a.len>=16 { BODY }",
            "if a.cap-a.len<16 || more(a){return;} BODY",
            "if a.cap-a.len<16 {print(7);} BODY",
            "if a.cap-a.len<16 {if flag{return;}} BODY",
            "if a.cap-a.len<16 {return;}else{a.push(4);} BODY",
            "if 16<=b.cap-a.len { BODY }", "if a.cap-b.len>=16 { BODY }",
            "if b.cap-b.len>=16 { BODY }", "if a.cap>=16 { BODY }",
            "if a.cap-a.len>=16 { if flag { BODY } }",
            "if a.cap-a.len>=16 { more(a); BODY }",
            "if a.cap-a.len>=16 { a.push(1); BODY }",
            "if a.cap-a.len>=16 { a.resize(8,4); BODY }",
            "if a.cap-a.len>=16 { for k in 2 { BODY } }",
            "if a.cap-a.len<16 { return; } for k in 2 { BODY }",
            "if a.cap-a.len>=16 { " + "a.push(0);a.pop();"*8 + " BODY }",
        ]:
            with self.subTest(control=control):
                code=src.replace("CONTROL",control.replace("BODY","for i in 16{a.push(42);}"))
                self.assertEqual(self.run_lint(code,0),[])

    def test_capacity_after_buffer_operations(self):
        # The input always has 16 bytes. Compare a fill with a bulk
        # append at exactly the same capacity and prefix length.
        for kind, body, room, empty in [
            ("..18", "a.push(1);a.push(2);", 16, False),
            ("..17", "a.push(1);a.push(2);", None, False),
            ("..", "a.push(1);a.push(2);", 22, False),
            (">..", "a.push(1);a.push(2);", 22, False),
            (">..", "a.resize(24,7);a.pop_n(18);a.push(1);a.push(2);", 16, False),
            (">..", "a.resize(24,7);a.pop_n(8);a.push(2);a.pop_n(9);", 16, False),
            (">..", "a.resize(24,7);a.pop_n(15);a.pop();", 16, False),
            (">..", "a.resize(32,7);a.resize(12,5);a.push(3);", 19, False),
            (">..", "a.resize(32,7);a.clear();a.append(data);", 16, False),
            (">..", "a.resize(32,7);a.clear();a.append(data);a.push(1);", None, False),
            (">..", "a.resize(32,7);a.clear();a.push(4);a.pop();", 32, True),
            ("..19", r'a.append("é\n");', 16, False),
            ("..18", r'a.append("é\n");', None, False),
            ("..19", r'a.append("a\0b");', 16, False),
            ("..32", "a.push(7);"*15, 17, False),
            ("..32", "a.push(7);"*16, None, False),
        ]:
            for rule, loop in [("bounded-fill","for i in 16{a.push(42);}"),
                               ("bounded-append","for x in data{a.push(x);}")]:
                with self.subTest(kind=kind, ops=body, rule=rule):
                    init = "[..24]" if kind in ("..", ">..") else "[]"
                    src = f"""fn run(data:u8[16]){{
    var a:u8[{kind}]={init};{body}
    {loop}print(a,a.len,data[0]);
}}
fn main(){{run([3;16]);}}"""
                    if room is None:
                        self.assertEqual(self.run_lint(src,0),[])
                        continue
                    row = self.verify(src,rule,True)
                    self.assertEqual(row["evidence"]["spaceFor"], room)
                    expected = "a.append(data);" if rule=="bounded-append" else (
                        "a.resize(16, 42);" if empty else "a.resize(a.len + 16, 42);")
                    self.assertEqual(row["fix"]["newText"], expected)

    def test_value_input_and_fresh_destination(self):
        # Printing a complete integer array may introduce an implicit
        # borrow. That is not evidence that these two buffers overlap.
        for ty in ("u8", "u16", "u32", "i64"):
            for kind, init, first in [
                ("..18", "[]", ""),
                ("..18", "[]", "print(data);"),
                (">..", "[..18]", "let v=&data;print(v[1]);"),
                ("..", "[..18]", "let v=data[..];print(v[1]);"),
                (">..", "[]", ""),
            ]:
                with self.subTest(ty=ty, kind=kind, first=first):
                    reserve = "a.resize(18,9);a.clear();" if (kind,init)==(">..","[]") else ""
                    src = f"""fn run(data:{ty}[16]){{
    {first}var a:{ty}[{kind}]={init};{reserve}a.push(1);a.push(2);
    for x in data{{a.push(x);}}print(a.len,a,data);
}}
fn main(){{run([6;16]);}}"""
                    row = self.verify(src,"bounded-append",True)
                    self.assertEqual(row["fix"]["newText"],"a.append(data);")
                    self.assertEqual(row["evidence"]["ownership"],
                                     "fixed value parameter and fresh local destination")
        for ty, arg in [("const u16[:]", "s[..]"), ("const u16[16]&", "s")]:
            with self.subTest(ty=ty):
                src = f"""fn run(data:{ty}){{
    var a:u16[..16]=[];for x in data{{a.push(x);}}print(a,data);
}}
fn main(){{var s:u16[16]=[6;16];run({arg});}}"""
                self.assertEqual(self.run_lint(src,0),[])
        # A destination parameter needs the normal call-site proof.
        # The complete fixed literal belongs to this incoming call.
        src = """fn run(data:u16[16],a:u16[..64]&){
    a.clear();for x in data{a.push(x);}print(a,data);
}
fn main(){var a:u16[..64]=[];run([6;16],a);}"""
        row = self.verify(src,"bounded-append",True)
        self.assertEqual(row["evidence"]["ownership"],
                         "fixed value input separate on checked caller paths")

    def test_fixed_value_call_paths(self):
        for ty in ("u8", "i16", "u32", "i64"):
            for loop in ("for x in data{a.push(x);}",
                         "for i in data.len{a.push(data[i]);}"):
                for calls, count in [
                    ("run(a,[6;8]);",1),
                    ("run(a,[1,2,3,4,5,6,7,8]);",1),
                    ("run(a,s);run(a,[9;8]);",2),
                    ("via([3;8],b);via(s,a);",2),
                    ("via(s,b);run(a,[3;8]);via([5;8],a);",3),
                ]:
                    with self.subTest(ty=ty,loop=loop,calls=calls):
                        src = f"""fn run(a:{ty}[..9]&,data:{ty}[8]){{
    let view=&data;assert(a.cap-a.len>=8);{loop}print(a,data,view[2]);
}}
fn via(x:{ty}[8],dst:{ty}[..9]&){{run(dst,x);}}
fn main(){{
    var a:{ty}[..9]=[];var b:{ty}[..9]=[];var s:{ty}[8]=[4;8];
    {calls}
}}"""
                        row = self.verify(src,"bounded-append",True)
                        self.assertEqual(row["fix"]["newText"],"a.append(data);")
                        self.assertEqual(row["evidence"]["checkedPaths"],count)
                        self.assertEqual(row["evidence"]["ownership"],
                                         "fixed value input separate on checked caller paths")

    def test_fixed_value_caller_barriers(self):
        # One unknown argument on one reachable caller is enough.
        for flags, default, calls, why in [
            ("","","run(a,make());","possible-overlap"),
            ("","","run(a,[get();16]);","possible-overlap"),
            ("","","run(a,[s[1];16]);","possible-overlap"),
            ("","","run(a,[6;16]);run(a,[get();16]);","possible-overlap"),
            ("","","via(s,a);via([get();16],a);","possible-overlap"),
            ("","","run(a,if a.len==0{[6;16]}else{[3;16]});","possible-overlap"),
            ("","","run(a,b.source);","possible-overlap"),
            ("","","let r=&s;run(a,r);","possible-overlap"),
            ("","=[6;16]","run(a);","possible-overlap"),
            ("","=[6;16]","run(a,[8;16]);","possible-overlap"),
            ("recursive ","","run(a,[5;16]);","open-caller"),
            ("export ","","run(a,s);","open-caller"),
        ]:
            with self.subTest(flags=flags,default=default,calls=calls):
                src = f"""struct Box{{source:u16[16]}}
fn make()->u16[16]{{return [78;16];}}
fn get()->u16{{print("seen");return 78;}}
{flags}fn run(a:u16[..64]&,data:u16[16]{default}){{
    let view=&data;
    a.clear();for i in data.len{{a.push(data[i]);}}print(a,data,view[2]);
}}
fn via(x:u16[16],dst:u16[..64]&){{run(dst,x);}}
fn main(){{var a:u16[..64]=[];var s:u16[16]=[4;16];let b=Box{{[8;16]}};{calls}}}"""
                self.verify(src,"bounded-append",False,why)

    def test_exact_slice_append(self):
        for ty in ("u8","i8","u16","i16","u32","i32","u64","i64"):
            for header,read in (
                ("v in view","v"),
                ("i in 8","view[i]"),
                ("i in view.len","view[i]"),
                ("i in 0..8","view[i]"),
                ("i in 0..view.len","view[i]"),
            ):
                for cut in ("[..8]","[3..11]"):
                    with self.subTest(ty=ty,header=header,cut=cut):
                        src=f"""fn visit(s:const {ty}[:]){{
    var out:{ty}[..9]=[];out.push(5);
    let view:const {ty}[:]=s{cut};
    for {header}{{out.push({read});}}
    print(out,out.cap,view[1]);
}}
fn main(){{var a:{ty}[12]=[4;12];visit(a);}}"""
                        row=self.verify(src,"bounded-append",True)
                        e=row["evidence"]
                        self.assertEqual((e["input"],e["iterations"],e["spaceFor"]),("view",8,8))
                        self.assertIn("separate storage",e["ownership"])
                        self.assertEqual(row["fix"]["newText"],"out.append(view);")
                        if header=="v in view" and cut=="[..8]":
                            exposed=src.replace("print(out,out.cap,view[1]);","let r=&view;print(out,r[1]);")
                            self.verify(exposed,"bounded-append",False,"possible-overlap")
                            if ty=="i64":
                                # The generated whole-slice printer uses unsafe reference casts.
                                self.assertEqual(self.run_lint(src.replace("out.cap,view[1]","out.cap,view"),0),[])
        src="""fn main(){
    var a:u8[12]=[0;12];
    let view:const u8[:]=a[3..11]; // retain the check
    a[5]=77;
    var out:u8[>..]=[..8];
    for i in view.len {
        out.push(view[i]);
    }
    print(out,view,src_line());
}""".replace("\n","\r\n")
        row=self.verify(src,"bounded-append",True)
        self.assertEqual(row["fix"]["newText"],"out.append(\r\n        view\r\n    );")

    def test_slice_reservation_without_other_candidates(self):
        for kind in (">..", ".."):
            for first in (True,False):
                with self.subTest(kind=kind,first=first):
                    reserve=f"var out:u8[{kind}]=[..8];"
                    view="let v:const u8[:]=s[2..10];"
                    src=("fn main(){var s:u8[11]=[3;11];"
                         +(reserve+view if first else view+reserve)
                         +"for x in v{out.push(x);}print(out);}")
                    row=self.verify(src,"bounded-append",True)
                    self.assertEqual(self.run_lint(src,1,"--advice"),[row])

    def test_exact_slice_bounds_and_syntax(self):
        for decl,cut,loop,capacity in (
            ("let","[..7]","for v in view{out.push(v);}",10),
            ("let","[1..9]","for v in view{out.push(v);}",7),
            ("var","[1..9]","for v in view{out.push(v);}",10),
            ("let","[1..]","for v in view{out.push(v);}",24),
            ("let","[^8..]","for v in view{out.push(v);}",24),
            ("let","[1..n]","for v in view{out.push(v);}",24),
            ("let","[1..stop()]","for v in view{out.push(v);}",24),
            ("let","[1..9]","for i in 7{out.push(view[i]);}",10),
            ("let","[1..9]","for i in 9{out.push(view[i]);}",10),
            ("let","[1..9]","for i in n{out.push(view[i]);}",10),
            ("let","[1..9]","for i in 1..view.len{out.push(view[i]);}",10),
            ("let","[1..9]","for i in peer.len{out.push(view[i]);}",10),
            ("let","[1..9]","for i in view.len{out.push(view[i+1]);}",10),
            ("let","[1..9]","for i in view.len{out.push(view[0]);}",10),
            ("let","[1..9]","for v in view{out.push(v+1);}",10),
            ("let","[1..9]","for v in view{out.push(v);print(v);}",10),
            ("let","[1..9]","for v in view{out.push(/*keep*/v);}",10),
            ("let","[1..9]","for i in view.len{out.push(view[/*keep*/i]);}",10),
        ):
            with self.subTest(decl=decl,cut=cut,loop=loop,capacity=capacity):
                src=f"""fn stop()->i64{{print(1);return 9;}}
fn run(data:const u8[:],n:i64){{
    let peer:const u8[:]=data[2..10];
    {decl} view:const u8[:]=data{cut};
    var out:u8[..{capacity}]=[];
    {loop}print(out);
}}
fn main(){{var data:u8[12]=[1;12];run(data,8);}}"""
                self.assertEqual(self.run_lint(src,0),[])

    def test_exact_slice_ownership(self):
        for header,read in [("i in view.len","view[i]"),("v in view","v")]:
            for test,source in (
                ("self","out[1..9]"),
                ("alias","alias[1..9]"),
                ("same-field","box.out[1..9]"),
                ("other-field","box.inp[1..9]"),
                ("other","peer[1..9]"),
            ):
                with self.subTest(header=header,test=test):
                    field="field" in test
                    dst="box.out" if field else "out"
                    alias="let alias:const u8[:]=out[..];" if test=="alias" else ""
                    src=f"""struct Box{{out:u8[..20],inp:u8[12]}}
fn main(){{
    var box=Box{{[],[5;12]}};var out:u8[..20]=[];var peer:u8[12]=[8;12];
    {dst}.resize(10,4);
    {alias}let view:const u8[:]={source};
    assert({dst}.cap-{dst}.len>=8);
    for {header}{{{dst}.push({read});}}
    print({dst},view);
}}"""
                    self.verify(src,"bounded-append",test in ("other","other-field"),"possible-overlap")
            # Apparent disjointness of two formal parameters, even
            # with only disjoint callers, cannot certify a borrow.
            src=f"""fn add(output:u8[..24]&,source:const u8[:]){{
    let view:const u8[:]=source[1..9];
    assert(output.cap-output.len>=8);
    for {header}{{output.push({read});}}print(output);
}}
fn main(){{
    var a:u8[..24]=[];var b:u8[16]=[0;16];
    add(a,b);
}}"""
            self.verify(src,"bounded-append",False,"possible-overlap")
            self.verify(src.replace("add(a,b);","a.resize(11,7);add(a,a[..]);"),
                        "bounded-append",False,"possible-overlap")

    def test_whole_indexed_copy(self):
        for ty in ("u8", "i16", "u32", "i64"):
            for count in (8, 17):
                n = str(count)
                for seq in (n, "data.len", "0.."+n, "0..data.len"):
                    with self.subTest(ty=ty, seq=seq):
                        src = f"""fn run(data:{ty}[{count}]){{
    var a:{ty}[..{count+1}]=[];a.push(5);
    for i in {seq}{{a.push(data[i]);}}print(a,data);
}}
fn main(){{run([6;{count}]);}}"""
                        row = self.verify(src,"bounded-append",True)
                        e = row["evidence"]
                        self.assertEqual((e["input"],e["iterations"],e["spaceFor"]),
                                         ("data",count,count))
                        self.assertEqual(row["fix"]["newText"],"a.append(data);")
                        self.assertEqual(self.run_lint(src,1,"--advice"),[row])
        src = """fn main(){
    let data:u8[8]=[5;8];
    var a:u8[>..]=[..8];
    for i in data.len {
        a.push(data[i]);
    }
    print(a,data);
}""".replace("\n","\r\n")
        row = self.verify(src,"bounded-append",True)
        self.assertEqual(row["fix"]["newText"],"a.append(\r\n        data\r\n    );")

    def test_whole_indexed_copy_barriers(self):
        for seq, arg, tail in [
            ("7","data[i]",""),
            ("9","data[i]",""),
            ("1..data.len","data[i]",""),
            ("0..7","data[i]",""),
            ("other.len","data[i]",""),
            ("data.len","other[i]",""),
            ("n","data[i]",""),
            ("data.len","data[i+1]",""),
            ("8","data[7-i]",""),
            ("8","data[0]",""),
            ("8","data[choose(i)]",""),
            ("8","get(data)[i]",""),
            ("8","observe(data[i])",""),
            ("8","data[i]","print(i);"),
            ("8","data[/* keep */i]",""),
            ("8","data[\ni]",""),
            ("0.. /* keep */ data.len","data[i]",""),
            ("0..\ndata.len","data[i]",""),
            ("8","data[i]","/* keep */"),
        ]:
            with self.subTest(seq=seq,arg=arg,tail=tail):
                src = f"""fn choose(i:i64)->i64{{print(i);return i;}}
fn get(s:const u8[:])->const u8[:]{{print(s.len);return s;}}
fn observe(x:u8)->u8{{print(x);return x;}}
fn run(data:u8[8],other:u8[8],n:i64){{
    var a:u8[..9]=[];
    for i in {seq}{{a.push({arg});{tail}}}print(a);
}}
fn main(){{run([6;8],[8;8],8);}}"""
                self.assertEqual(self.run_lint(src,0),[])
        for ty, init, bound in [
            ("u8[8]","[3;8]",7), ("u8[7]","[3;7]",15),
            ("const u8[:]","s[..]",8), ("const u8[8]&","&s",8),
        ]:
            with self.subTest(ty=ty, bound=bound):
                src=f"""fn main(){{
    var s:u8[8]=[3;8];let data:{ty} = {init};var a:u8[..{bound}]=[];
    for i in data.len{{a.push(data[i]);}}print(a);
}}"""
                self.assertEqual(self.run_lint(src,0),[])

    def test_history_barriers(self):
        for body in [
            "a.push(bump(a));a.push(1);", "a.push(1);a.push(bump(a));",
            "a.resize(8,bump(a));a.push(7);", "a.resize(n,7);a.push(9);",
            "b.push(7);a.push(1);", "a.push(1);print(a.len);a.push(2);",
            "a.push(1);if n>0{a.push(8);}a.push(2);",
            "a.push(1);a.append(t);", "a.push(1);a.pop_n(n);",
            "let ref=&a;ref.push(7);a.push(2);",
        ]:
            with self.subTest(ops=body):
                src = f"""fn bump(a:u8[>..]&)->u8{{a.push(5);return 1;}}
fn run(n:i64,t:const u8[:]){{
    var b:u8[>..]=[];var a:u8[>..]=[..48];{body}
    for i in 16{{a.push(2);}}print(a,b);
}}
fn main(){{run(1,"abc");}}"""
                self.assertEqual(self.run_lint(src,0),[])

    def test_reservation_barriers(self):
        for init in (
            "var a:u8[..]=[..15];", "var a:u8[>..]=[..15];",
            "var a:u8[..]=[..n];", "var a:u8[>..]=[..n];",
            "var a:u8[..]=[..19];a.resize(4,1);", "var a:u8[..19]=[];a.resize(4,1);",
            "var a:u8[..20]=[];a.resize(n,1);", "var a:u8[>..]=[..19];a.resize(4,1);",
            "var a:u8[>..]=[];a.resize(15,1);a.clear();",
            "var a:u8[>..]=[];a.resize(n,1);a.clear();",
            "var a:u8[>..]=[];a.resize(24,1);a.pop_n(16);a.push(9);",
            "var a:u8[>..]=[];a.resize(24,1);a.pop_n(18);a.push(bump(a));",
            "var a:u8[>..]=[];a.resize(24,1);a.pop_n(17);a.push(1);a.push(2);",
            "var a:u8[>..]=[];var b:u8[>..]=[];b.resize(24,1);a.clear();",
            "var a:u8[>..]=[..64];a.resize(2,1);print(a.len);",
        ):
            with self.subTest(case=init):
                source = ("fn bump(a:u8[>..]&)->u8{a.push(5);return 1;}fn test(n:i64){"
                          +init+"for i in 16{a.push(2);}print(a.len);}fn main(){test(24);}")
                self.assertEqual(self.run_lint(source, 0), [])
                self.assertTrue(all("fix" not in r for r in self.run_lint(source, 0, "--advice")))

    def test_short_fill(self):
        for count in (8, 9, 10, 15, 16, 17):
            for init in ("var a:u16[..32]=[];", "var a:u16[..]=[..32];",
                         "var a:u16[>..]=[];a.resize(24,1);a.clear();",
                         "var a:u16[>..]=[];a.resize(24,1);a.pop_n(18);a.push(7);"):
                with self.subTest(count=count, init=init):
                    src = "fn main(){"+init+f"for x in {count}{{a.push(71);}}print(a);}}"
                    row = self.verify(src, "bounded-fill", count >= 16, "short-fill")
                    fact = row["evidence"]
                    self.assertEqual((fact["minimum"], fact["threshold"]), (count, 16))
                    if count < 16:
                        self.assertEqual(self.run_lint(src, 0, "--advice"), [])

    def test_tiny_loops_in_helpers(self):
        for rule, ty, action, threshold, reason in [
            ("fill-loop", "u8", "for j in n{dst.push(71);}", 16, "short-fill"),
            ("bulk-push", "u8", "push_n(dst,q,n);", 16, "short-fill"),
            ("push-loop", "u8", "for v in src{dst.push(v);}", 8, "short-copy"),
            ("indexed-append", "u8", "for j in src.len{dst.push(src[j]);}", 8, "short-copy"),
            ("offset-append", "u8", "for j in n{dst.push(src[off+j]);}", 8, "short-copy"),
            ("convert-push", "u16", "for v in src{dst.push(v);}", 16, "short-conversion"),
            ("indexed-conversion", "u16", "for j in src.len{dst.push(src[j]);}", 16, "short-conversion"),
        ]:
            for n in (2, threshold - 1, threshold, 64):
                with self.subTest(rule=rule, n=n):
                    source = f"""import std;
fn go(dst:{ty}[>..]&,src:const u8[:],n:i64,q:u8,off:i64){{{action}}}
fn relay(a:{ty}[>..]&,s:const u8[:],count:i64){{go(a,s,count,71,0);}}
fn main(){{var a:{ty}[>..]=[];var b:u8[>..]=[];b.resize(64,5);
relay(a,b[..{n}],{n});print(a);}}"""
                    row = self.verify(source, rule, n>=threshold, reason, manual=True)
                    e = row["evidence"]
                    self.assertEqual((e["minimum"], e["threshold"]), (n, threshold))
        for n in (2, 15, 16, 24):
            with self.subTest(rule="multiple-fills", n=n):
                source = """root struct Pair{a:u8[>..]=[],b:u8[>..]=[]}
fn go(p:Pair&,n:i64){for j in n{p.a.push(71);p.b.push(73);}}
fn main(){var p=Pair{};go(p,COUNT);print(p.a,p.b);}""".replace("COUNT",str(n))
                self.verify(source,"multiple-fills",n>=16,"short-fill", manual=True)

    def test_mixed_helper_costs(self):
        for calls, bounds, allow in [
            ("go(a,2);go(a,7);", (2,7), False),
            ("go(a,2);go(a,33);", (2,33), True),
            ("go(a,16);go(a,32);", (16,32), True),
        ]:
            source = """fn go(a:u8[>..]&,n:i64){for j in n{a.push(71);}}
fn main(){var a:u8[>..]=[];BODY print(a);}""".replace("BODY",calls)
            with self.subTest(calls=calls):
                row = self.verify(source,"fill-loop",allow,"short-fill",manual=True)
                evidence = row["evidence"]
                self.assertEqual((evidence["minimum"],evidence["maximum"]), bounds)
                if bounds==(2,33):
                    self.assertIn("short runs",row["message"])
                    self.assertNotIn("Consider",row["message"])

    def test_batch_byte_counts(self):
        for label, body, rule, chunks in [
            ("escapes", r'a.append("\0\xff");a.append("a\nb");', "literal-appends", [2,3]),
            ("utf8", 'a.append("é");a.append("🪿");a.append("Z");', "literal-appends", [2,4,1]),
            ("raw", 'a.append("""\\n""");a.append("abc");', "literal-appends", [2,3]),
            ("push", "a.push(1);a.push(2);a.push(3);", "byte-pushes", [1,1,1]),
        ]:
            with self.subTest(case=label):
                source = "fn main(){var a:u8[>..]=[];" + body + "print(a.len);}"
                row = self.verify(source, rule, True, manual=True)
                evidence = row["evidence"]
                counts = {k:evidence.get(k) for k in
                          ("operations","appendedBytes","chunkBytesMin","chunkBytesMax")}
                self.assertEqual(list(counts.values()), [len(chunks),sum(chunks),min(chunks),max(chunks)])
                status, text, err = lint("--performance-only", "--advice", self.path)
                self.assertEqual((status, err), (0, ""))
                self.assertIn(f"{sum(chunks)} bytes appended if completed", text)
                status, text, err = lint("--performance-only", "--advice", "--sarif", self.path)
                self.assertEqual((status, err), (0, ""))
                result = json.loads(text)["runs"][0]["results"][0]
                facts = result["properties"]["evidence"]
                self.assertEqual({k:facts[k] for k in counts}, counts)

    def test_empty_chunks_and_different_owners(self):
        for body in [
            'a.append("");a.append("first");',
            'a.append("first");a.append("""""");',
            'a.append("first");b.append("second");',
            'a.append("first");a.clear();a.append("second");',
            'a.append("first");a.append("");a.append("second");',
        ]:
            with self.subTest(body=body):
                source = ("fn main(){var a:u8[>..]=[];var b:u8[>..]=[];"
                          + body + "print(a.len,b.len);}")
                rows = self.run_lint(source, 0, "--advice")
                self.assertNotIn("literal-appends", [r["rule"] for r in rows])

    def test_advice_names_the_measured_risk(self):
        for rule, body, marker in [
            ("byte-pushes", "a.push(121);a.push(122);", "-O0"),
            ("literal-byte-loop", "for c in [10,11,12]{a.push(c as u8);}", "-O0"),
            ("packed-bytes", "for i in 4{a.push((n>>(8*i)) as! u8);}", "-O0"),
            ("resize-push", "a.resize(a.len+1,2);", "longer"),
            ("literal-appends", 'a.append("x");a.append("yz");', "failure order"),
        ]:
            with self.subTest(rule=rule):
                source = ("fn run(a:u8[>..]&,n:i64){" + body + "}"
                          "fn main(){var a:u8[>..]=[];run(a,17);print(a);}")
                row = self.verify(source, rule, True, manual=True)
                self.assertIn(marker, row["message"])
                self.assertNotIn("Consider", row["message"])
        for rule, action, risk in [
            ("dictionary-seen", "if d.contains(k){continue;}d.insert(k,3);", "grow"),
            ("dictionary-insert-missing", "if !d.contains(k){d.insert(k,3);}", "grow"),
            ("dictionary-replace", "if d.contains(k){d.insert(k,3);}", "growth"),
            ("dictionary-remove", "if d.contains(k){d.remove(k);print(k);}", "miss"),
        ]:
            with self.subTest(rule=rule):
                source = ("import std;import dictionary;fn main(){var d=dictionary<i64,i64>{};"
                          "for j in 5{d.insert(j,3);}for i in 8{let k=i%5;" + action + "}"
                          "print(d.count,d.slots.len);}")
                row = self.verify(source, rule, True, manual=True)
                self.assertIn(risk, row["message"])
                self.assertIn("hit", row["message"])
                self.assertNotIn("Consider", row["message"])

    def test_completed_growth_contributes_once(self):
        main = """fn erase(a:u8[>..]&){a.clear();}
fn main(){
 var a:u8[>..]=[];var b:u8[>..]=[];
 var values:u8[19]=[9;19];
 a.resize(48,3);a.clear();
 ACTION
 while a.len>0{a.pop();}
 print(a.len,b.len);
}"""
        fill = "for i in 16{a.push(7);}"
        copy = "for c in values{a.push(c);}"
        for tag, action, bulk, amount in [
            ("fill", fill, "bounded-fill", 16),
            ("copy", copy, "bounded-append", 19),
            ("indexed", "for i in 0..values.len{a.push(values[i]);}", "bounded-append", 19),
            ("slice", "let v:const u8[:]=values[4..14];for c in v{a.push(c);}", "bounded-append", 10),
            ("exposed", "let v:const u8[:]=values[4..14];let r=&v;for c in v{a.push(c);}print(r[0]);", None, 0),
            ("small-fill", "for i in 8{a.push(7);}", None, 8),
            ("surplus", fill+"a.push(22);", "bounded-fill", 17),
            ("observe", copy+"print(a[1]);", "bounded-append", 19),
            ("cleared", fill+"a.clear();", "bounded-fill", 0),
            ("callee", copy+"erase(a);", "bounded-append", 0),
            ("through-reference", fill+"let v=&a;v.clear();", "bounded-fill", 0),
            ("other", "b.resize(36,4);b.clear();for i in 16{b.push(7);}", "bounded-fill", 0),
            ("conditional", "if b.len>0{"+fill+"}", None, 0),
            ("break", "for i in 16{if i==2{break;}a.push(7);}", None, 0),
            ("continue", "for i in 16{if i<15{continue;}a.push(7);}", None, 0),
            ("unknown", "for i in b.len{a.push(7);}", None, 0),
        ]:
            with self.subTest(case=tag):
                source = main.replace("ACTION",action)
                expected = ([bulk] if bulk else []) + (["drain-loop"] if amount else [])
                status = int(bool(expected))
                rows = self.run_lint(source, status)
                self.assertEqual([r["rule"] for r in rows], expected)
                self.assertEqual(self.run_lint(source, status, "--no-fixes"),
                                 [{k:v for k,v in r.items() if k!="fix"} for r in rows])
                full = self.run_lint(source, status, "--explain-skipped", "--advice")
                last, = [r for r in full if r["rule"]=="drain-loop"]
                if amount:
                    self.assertEqual(last["evidence"]["minimum"], amount)
                else:
                    self.assertEqual(last["evidence"]["skipped"], "trip-count")
                changes = [r["fix"] for r in rows]
                for i, change in enumerate(changes):
                    more = self.run_lint(edit(source.encode(),[change]).decode(), int(len(rows)>1))
                    self.assertEqual([r["rule"] for r in more], expected[:i]+expected[i+1:])
                self.assertEqual(self.run_lint(edit(source.encode(),changes).decode(),0), [])

    def test_enclosing_values(self):
        for label, src, _, offer in enclosing_values():
            with self.subTest(case=label):
                row = self.verify(src, "fill-loop", offer, "possible-loan", manual=True)
                if label.startswith("use-last"):
                    self.assertEqual(row["evidence"]["ownership"], "prior views no longer live at growth")

    def test_cross_file_blocker_positions(self):
        module = self.path.with_name("decoding.goose")
        module.write_text("""fn word(b:const u8[:])->u64{
 if b.len<8{return 0;}
 return b[0]+((b[1] as u64)<<8)+((b[2] as u64)<<16)+((b[3] as u64)<<24)
     +((b[4] as u64)<<32)+((b[5] as u64)<<40)+((b[6] as u64)<<48)+((b[7] as u64)<<56);
}
""")
        for reason, line, token in [
            ("division-chain", "print(word(buf)%251);", "%"),
            ("possible-overlap", "let v=buf[2..];v[1]=7;print(word(buf));", "=7"),
        ]:
            with self.subTest(case=reason):
                source = "import decoding;\r\nfn main(){\r\nvar buf:u8[>..]=[];buf.resize(64,1);\r\n"
                prefix = "/* π 🪿 */ " + line.split(token)[0]
                source += "/* π 🪿 */ " + line + "\r\n}\r\n"
                self.assertEqual(self.run_lint(source, 0), [])
                flags = ["--explain-skipped"]
                row, = self.run_lint(source, 0, *flags)
                self.assertEqual(row["path"], str(module))
                self.assertEqual(row["evidence"]["skipped"], reason)
                where = row["evidence"]["blocker"]
                self.assertEqual(where["path"], str(self.path))
                col = len(prefix.encode())
                self.assertEqual(where["range"], {"start":{"line":3,"character":col},
                                                   "end":{"line":3,"character":col+1}})
                self.assertEqual(self.run_lint(source, 0, *flags, "--no-fixes"), [row])
                rc, text, err = lint("--performance-only", *flags, self.path)
                self.assertEqual((rc,err), (0,""))
                self.assertIn(f"blocked at {self.path}:4:{col+1}", text)
                rc, data, err = lint("--performance-only", "--sarif", *flags, self.path)
                self.assertEqual((rc,err), (0,""))
                finding, = json.loads(data)["runs"][0]["results"]
                proof, blocker = finding["relatedLocations"]
                self.assertEqual((proof["id"],blocker["id"]), (1,2))
                self.assertEqual(blocker["message"]["text"], reason)
                place = blocker["physicalLocation"]
                self.assertEqual(place["artifactLocation"]["uri"], self.path.as_uri())
                column = 1+len(prefix.encode("utf-16-le"))//2
                self.assertEqual(place["region"], {"startLine":4,"startColumn":column,
                                                   "endLine":4,"endColumn":column+1})

    def test_load_followed_by_division(self):
        for label, body, offer, reason in [
            ("print", "print(word(b));", True, ""),
            ("cheap-use", "let x=word(b);print(x+1);", True, ""),
            ("mask", "print(word(b)%256);", True, ""),
            ("shift", "print(word(b)/8);", True, ""),
            ("narrow", "print((word(b) as! u32)%251);", False, "division-chain"),
            ("narrow-mask", "print((word(b) as! u32)%256);", True, ""),
            ("narrow-shift", "print((word(b) as! u16)/16);", True, ""),
            ("signed-shift", "print((word(b) as! i32)/16);", False, "division-chain"),
            ("narrow-rhs", "print(211/((word(b) as! u32)|1));", False, "division-chain"),
            ("narrow-div", "print((word(b) as! u16)/(b[0]+1));", False, "division-chain"),
            ("narrow-update", "var v:u32=1;v/=((word(b) as! u32)|1);print(v);", False, "division-chain"),
            ("lookup-div", "let v:u64[8]=[11;8];print(v[(word(b)&7) as! i64]%251);", False, "division-chain"),
            ("lookup-mask", "let v:u64[8]=[11;8];print(v[(word(b)&7) as! i64]%256);", True, ""),
            ("lookup-dead", "let v:u64[8]=[11;8];let n=v[(word(b)&7) as! i64];print(0);", False, "unused-result"),
            ("lookup-call", "let v:u64[8]=[11;8];print(consume(v[(word(b)&7) as! i64]));", False, "division-chain"),
            ("lookup-two", "let v:u64[8]=[11;8];let k=v[(word(b)&7) as! i64];print(v[(k&7) as! i64]%11);", False, "division-chain"),
            ("lookup-two-mask", "let v:u64[8]=[11;8];let k=v[(word(b)&7) as! i64];print(v[(k&7) as! i64]&11);", True, ""),
            ("lookup-field", "var v:Point[8]=[Point{1,2};8];print(v[(word(b)&7) as! i64].x%251);", False, "division-chain"),
            ("lookup-field-mask", "var v:Point[8]=[Point{1,2};8];print(v[(word(b)&7) as! i64].x&255);", True, ""),
            ("literal", "print(word(b)%251);", False, "division-chain"),
            ("quotient", "print(word(b)/17);", False, "division-chain"),
            ("denominator", "print(251/word(b));", False, "division-chain"),
            ("remainder", "print(251%word(b));", False, "division-chain"),
            ("cast-signed", "print((word(b) as! i64)/8);", False, "division-chain"),
            ("let", "let a=word(b);let c=a;print(c%11);", False, "division-chain"),
            ("arithmetic", "let a=word(b);print(((a^17)+1)%251);", False, "division-chain"),
            ("helper", "print(consume(word(b)));", False, "division-chain"),
            ("callee", "print(consume(relay(b)));", False, "division-chain"),
            ("caller", "print(relay(b)/251);", False, "division-chain"),
            ("partial", "print(relay(b));print(word(b)%251);", False, "division-chain"),
            ("next-use", "let c=word(b);print(c);print(c/3);", False, "division-chain"),
            ("mask-call", "print(light(word(b)));", True, ""),
            ("unrelated", "let c=word(b);print(consume(101),c);", True, ""),
            ("dead", "let c=word(b);print(7);", False, "unused-result"),
            ("compound", "var n:u64=3;n%=word(b);print(n);", False, "division-chain"),
            ("compound2", "var n:u64=3;n/=word(b);print(n);", False, "division-chain"),
            ("branch", "let c=if b.len>0{word(b)}else{0};print(c%11);", False, "division-chain"),
            ("assigned", "var v:u64=3;v=word(b);print(v%251);", False, "division-chain"),
            ("assigned-live", "var v:u64=3;v=word(b);print(v&255);", True, ""),
            ("assigned-dead", "var v:u64=3;v=word(b);print(0);", False, "unused-result"),
            ("assigned-overwrite", "var v:u64=3;v=word(b);v=0;print(v);", False, "unknown-consumer"),
            ("assigned-addr", "var v:u64=3;let alias=&v;v=word(b);print(alias%251);", False, "unknown-consumer"),
            ("two-stores", "var v:u64=0;var z:u64=1;v=word(b);z=v^1;print(z%251);", False, "division-chain"),
            ("compound-mask", "var v:u64=3;v^=word(b);print(v%256);", True, ""),
            ("compound-use", "var v:u64=3;v^=word(b);print(v%251);", False, "division-chain"),
            ("compound-later", "var v:u64=3;v=word(b);v%=251;print(v);", False, "division-chain"),
            ("back-edge", "var v:u64=3;for i in 12{print(v/251);v=word(b);}", False, "division-chain"),
            ("back-mask", "var v:u64=3;for i in 12{print(v&255);v=word(b);}", True, ""),
            ("field", "var v=Point{0,1};v.x=word(b);print(v.x%251);", False, "division-chain"),
            ("other-field", "var v=Point{0,1};v.x=word(b);print(v.y%251,v.x);", True, ""),
            ("field-dead", "var v=Point{0,1};v.x=word(b);print(v.y);", False, "unused-result"),
            ("field-escape", "var v=Point{0,1};v.x=word(b);let p=&v;print(p.x%251);", False, "unknown-consumer"),
            ("field-owner", "var v=Point{0,1};write(b,v);print(v.x%251);", False, "division-chain"),
            ("field-owner-print", "var v=Point{0,1};write(b,v);print(v.x);", True, ""),
            ("field-caller", "var v=Point{0,1};forward(b,v);print(v.x/7);", False, "division-chain"),
            ("field-caller-print", "var v=Point{0,1};forward(b,v);print(v.x);", True, ""),
            ("field-sibling", "var v=Point{0,1};var o=Point{1,1};write(b,v);print(o.x%251,v.x);", True, ""),
            ("field-two", "var v=Point{0,1};var o=Point{1,1};write(b,v);write(b,o);print(o.x%251,v.x);", False, "division-chain"),
            ("array", "var v:u64[8]=[1;8];v[5]=word(b);print(v[5]%251);", False, "division-chain"),
            ("array-print", "var v:u64[8]=[1;8];v[5]=word(b);print(v[5]);", True, ""),
            ("array-index", "var v:u64[8]=[1;8];for i in 12{v[i%8]=word(b);print(v[i%8]%251);}", False, "division-chain"),
            ("array-view", "var v:u64[8]=[1;8];v[5]=word(b);let view=v[..];print(view[5]%251);", False, "unknown-consumer"),
            ("lhs-index", "var v:u64[8]=[1;8];let k=word(b);v[(k%7) as! i64]=k;print(v);", False, "division-chain"),
            ("prior-read", "var v:u64=3;print(v);v=word(b);", False, "unused-result"),
            ("prior-loop-once", "var v:u64=3;for i in 1{print(v);v=word(b);}", False, "unused-result"),
            ("prior-loop-local", "for i in 12{var v:u64=3;print(v);v=word(b);}", False, "unused-result"),
            ("prior-field", "var v=Point{0,1};print(v.x);v.x=word(b);", False, "unused-result"),
            ("prior-caller", "var v=Point{0,1};print(v.x);forward(b,v);", False, "unused-result"),
            ("prior-array", "var v:u64[8]=[1;8];print(v[5]);v[5]=word(b);", False, "unused-result"),
            ("other-cell", "var v:u64[8]=[1;8];v[5]=word(b);print(v[6]);", False, "unused-result"),
            ("other-cell-divides", "var v:u64[8]=[1;8];v[5]=word(b);print(v[6]%11,v[5]);", True, ""),
            ("other-cell-replaced", "var v:u64[8]=[1;8];v[5]=word(b);v[6]=1;print(v[5]);", True, ""),
            ("dynamic-cell", "var v:u64[8]=[1;8];for i in 8{v[i]=word(b);print(v[i]);}", True, ""),
            ("unknown-cell", "var v:u64[8]=[1;8];for i in 8{v[i]=word(b);print(v[7-i]);}", False, "unused-result"),
            ("sibling-branch", "var v:u64=3;if b.len>0{v=word(b);}else{print(v);}", False, "unused-result"),
            ("same-call", "print(pass(word(b)));print(pass(21)%11);", True, ""),
            ("nested-call", "print(twice(word(b)));print(twice(21)%11);", True, ""),
            ("different-call", "print(pass(21));print(pass(word(b))%11);", False, "division-chain"),
            ("nested-divide", "print(twice(21));print(twice(word(b))%11);", False, "division-chain"),
            ("caller-slot", "var v=Point{0,1};record(word(b),v);print(v.x%251);", False, "division-chain"),
            ("caller-slot-prior", "var v=Point{0,1};print(v.x);record(word(b),v);", False, "unused-result"),
            ("caller-slot-other", "var v=Point{0,1};var o=Point{1,1};record(word(b),v);record(4,o);print(v.x,o.x%251);", True, ""),
            ("caller-slot-unread", "var v=Point{0,1};var o=Point{1,1};record(word(b),v);record(4,o);print(o.x);", False, "unused-result"),
            ("through-condition", "let k=if word(b)>0 {43}else{27};print(k%11);", False, "division-chain"),
            ("conditional-denominator", "let k=if word(b)>0 {43}else{27};print(51/k);", False, "division-chain"),
            ("through-condition-light", "let k=if word(b)>0 {43}else{27};print(k%8);", True, ""),
            ("condition-unused", "let k=if word(b)>0 {43}else{27};print(0);", False, "unused-result"),
            ("condition-body", "if word(b)>0 {print(1);}", True, ""),
            ("condition-nothing", "if word(b)>0 {}print(1);", False, "unused-result"),
            ("through-slice", "print(b[((word(b)&3) as! i64)..][0]%11);", False, "division-chain"),
            ("through-length", "print(b[((word(b)&3) as! i64)..].len%11);", False, "division-chain"),
            ("through-slice-light", "print(b[((word(b)&3) as! i64)..][0]%8);", True, ""),
            ("through-slice-unused", "let s=b[((word(b)&3) as! i64)..];print(0);", False, "unused-result"),
            ("through-slice-holder", "let s=b[((word(b)&3) as! i64)..];print(s.len%11);", False, "division-chain"),
            ("through-slice-holder-cheap", "let s=b[((word(b)&3) as! i64)..];print(s.len%8);", True, ""),
            ("through-slice-copy", "let s=b[((word(b)&3) as! i64)..];let t=s;print(t[0]%11);", False, "division-chain"),
            ("through-slice-copy-mask", "let s=b[((word(b)&3) as! i64)..];let t=s;print(t[0]%8);", True, ""),
            ("through-slice-relay", "let s=b[((word(b)&3) as! i64)..];print(first(s)%11);", False, "division-chain"),
            ("through-slice-mask", "let s=b[((word(b)&3) as! i64)..];print(first(s)%8);", True, ""),
            ("through-slice-rebind", "var s=b[((word(b)&3) as! i64)..];s=b;print(first(s)%8);", False, "unknown-consumer"),
            ("through-slice-wrong-call", "let s=b[((word(b)&3) as! i64)..];let x=first(s);print(first(b));", False, "unused-result"),
            ("choice-helper", "let n=if word(b)>0 {43}else{27};print(consume(n as u64));", False, "division-chain"),
            ("float-quotient", "print((word(b) as f64)/3.0);", False, "division-chain"),
            ("float-denominator", "print(9.0/(word(b) as f64));", False, "division-chain"),
            ("float-add", "print((word(b) as f64)+3.0);", True, ""),
            ("different-branch", "if false{print(word(b)%11);}print(word(b));", True, ""),
        ]:
            with self.subTest(case=label):
                source = """fn word(b:const u8[:])->u64{
 if b.len<8{return 0;}
 return b[0]+((b[1] as u64)<<8)+((b[2] as u64)<<16)+((b[3] as u64)<<24)
     +((b[4] as u64)<<32)+((b[5] as u64)<<40)+((b[6] as u64)<<48)+((b[7] as u64)<<56);
}
fn relay(s:const u8[:])->u64{return word(s);}
fn consume(v:u64)->u64{return v%251;}
fn first(s:const u8[:])->u8{return s[0];}
fn light(v:u64)->u64{return v%256;}
struct Point{x:u64,y:u64}
fn pass(v:u64)->u64{return v;}
fn twice(v:u64)->u64{return pass(v)+1;}
fn record(v:u64,p:Point&){p.x=v;}
fn write(b:const u8[:],p:Point&){p.x=word(b);}
fn forward(b:const u8[:],p:Point&){write(b,p);}
fn main(){let b="12345678";BODY}""".replace("BODY",body)
                self.verify(source, "wide-byte-load", offer, reason)

        for width in (2, 4):
            ty = "u"+str(width*8)
            expr = "b[0]"+"".join(f"+((b[{i}] as {ty})<<{8*i})" for i in range(1,width))
            source = f"""fn word(b:const u8[:])->{ty}{{if b.len<{width}{{return 0;}}return {expr};}}
fn main(){{print((word("1234") as u64)%251);}}"""
            self.verify(source, "wide-byte-load", False, "division-chain")

    def test_storage_and_order(self):
        for label, accepted, program in word_cases():
            with self.subTest(case=label):
                row = self.verify(program, "wide-byte-load", accepted)
                if accepted:
                    self.assertGreaterEqual(row["evidence"]["checkedPaths"], 1)

    def test_returned_regions(self):
        head = """fn word(b:const u8[:])->u32{
 if b.len<4{return 0;}
 return b[0]+((b[1] as u32)<<8)+((b[2] as u32)<<16)+((b[3] as u32)<<24);
}
fn part(b:const u8[:])->const u8[:]{return b[4..];}
fn trim(b:const u8[:])->const u8[:]{return b[2..31];}
fn relay(b:const u8[:])->const u8[:]{return part(b);}
fn write(b:u8[:])->u8[:]{return b[2..];}
fn set(b:u8[:],idx:i64){b[idx]=3;}
fn noisy(b:const u8[:])->const u8[:]{print(b.len);return b[4..];}
fn names(b:const u8[:])->const u8[:]{let x=b[2..];let y=x[1..];return y[1..];}
fn bridge(b:const u8[:])->const u8[:]{let x=trim(b);return part(x[..29])[1..];}
fn chain(b:const u8[:])->const u8[:]{return part(part(b));}
fn writable(b:u8[:])->u8[:]{let x=write(b);return x[2..];}
fn cut(b:const u8[:],lo:i64)->const u8[:]{return b[lo..];}
fn window(b:const u8[:],lo:i64,hi:i64)->const u8[:]{return b[lo..hi];}
fn bound(b:const u8[:],hi:i64)->const u8[:]{return b[..hi];}
fn sub(b:const u8[:],end:i64,n:i64)->const u8[:]{let a=window(b,n,end);return cut(a,2);}
fn prefix(b:const u8[:])->const u8[:]{return sub(b[3..],44,7);}
fn writable_at(b:u8[:],lo:i64)->u8[:]{let x=b[lo..];return x[1..];}
fn math_at(b:const u8[:],lo:i64)->const u8[:]{return b[lo+1..];}
fn guessed(b:const u8[:],lo:i64=4)->const u8[:]{return b[lo..];}
fn opaque_bound(b:const u8[:])->i64{print(b[1]);return 4;}
fn spare(b:const u8[:])->const u8[:]{let x=b[3..];return b[4..];}
fn extra(b:const u8[:])->const u8[:]{let x=b[3..];let k=x.len;return x[1..];}
fn changed(b:const u8[:])->const u8[:]{var x=b[3..];x=b[2..];return x[2..];}
fn alt(b:const u8[:],c:const u8[:])->const u8[:]{return if b.len==0{c}else{b};}
fn main(){
 var a:u8[>..]=[];a.resize(8192,31);
 var b:u8[>..]=[];b.resize(8192,43);
"""
        for label, src, gap, keep in [
            ("tail","part(a)",4,True),
            ("bounded","trim(a)",2,True),
            ("relay","relay(a)",4,True),
            ("nested","part(trim(a))",6,True),
            ("shift","part(a[7..])",11,True),
            ("repeated","part(part(a))",8,True),
            ("op","write(a)",2,True),
            ("locals","names(a)",4,True),
            ("composition","bridge(a)",7,True),
            ("returned-call","chain(a)",8,True),
            ("returned-write","writable(a)",4,True),
            ("argument","cut(a,5)",5,True),
            ("window","window(a[2..],4,48)",6,True),
            ("high","bound(a[1..],19)",1,True),
            ("reverse-formals","sub(a,44,7)",9,True),
            ("forwarded","prefix(a)",12,True),
            ("nested-bound","cut(window(a,5,45),4)",9,True),
            ("mutable-bound","writable_at(a,8)",9,True),
            ("expr-bound","math_at(a,3)",4,False),
            ("implicit-bound","guessed(a)",4,False),
            ("overridden-default","guessed(a,7)",7,False),
            ("effect-bound","cut(a,opaque_bound(b))",4,False),
            ("bad-range","window(a,17,5)",17,False),
            ("spare","spare(a)",4,False),
            ("unrelated","extra(a)",4,False),
            ("changed","changed(a)",4,False),
            ("extra","noisy(a)",4,False),
            ("second","alt(a,b)",4,False),
        ]:
            for delta, reason in [(-1,""), (0,"possible-overlap"), (3,"possible-overlap"),
                                  (4,""), (4096,"page-offset")]:
                with self.subTest(case=label, delta=delta):
                    at = gap+delta
                    code = head + f"let v={src};a[{at}]=7;print(word(v));}}"
                    row = self.verify(code,"wide-byte-load",keep and not reason,reason if keep else None)
                    if reason and keep:
                        e = row["evidence"]
                        self.assertEqual(e["readBytes"], {"start":gap, "end":gap+4})
                        self.assertEqual(e["storeBounds"], {"start":at, "end":at+1})
        for label, line, allow in [
            ("prior", "w[1]=7;print(word(v));", True),
            ("same", "w[2]=7;print(word(v));", False),
            ("after", "print(word(v));w[2]=7;", True),
            ("next", "print(word(v));w[3]=7;", False),
            ("call-prior", "set(w,1);print(word(v));", True),
            ("call-same", "set(w,2);print(word(v));", False),
            ("call-across", "print(word(v));set(w,3);", False),
            ("far", "w[4098]=7;print(word(v));", False),
            ("other", "set(write(b[i..]),2);print(word(v));", True),
            ("range-left", "set(writable_at(a[i..],2),0);print(word(v));", True),
            ("range-lane", "set(writable_at(a[i..],2),1);print(word(v));", False),
            ("range-carry", "print(word(v));set(writable_at(a[i..],2),3);", False),
            ("range-page", "set(writable_at(a[i..],2),4097);print(word(v));", False),
        ]:
            with self.subTest(case=label):
                code = head + "for i in 64{let v=part(a[i..]);let w=write(a[i..]);" + line + "}}"
                row = self.verify(code,"wide-byte-load",allow)
                if label in ("next","call-across","range-carry"):
                    self.assertTrue(row["evidence"]["backEdge"])
                if label in ("far","range-page"):
                    self.assertEqual(row["evidence"]["skipped"],"page-offset")

    def test_returned_views_sharing_storage_in_a_loop(self):
        for width in (2, 4):
            ty = f"u{8*width}"
            expr = "b[0]" + "".join(f"+((b[{i}] as {ty})<<{8*i})" for i in range(1, width))
            pre = f"""fn word(b:const u8[:])->{ty}{{if b.len<{width}{{return 0;}}return {expr};}}
fn view(b:const u8[:])->const u8[:]{{return b[8..];}}
fn window(b:const u8[:],lo:i64)->const u8[:]{{return b[lo..];}}
fn writer(b:u8[:])->u8[:]{{return b[3..];}}
fn sub(b:u8[:],n:i64)->u8[:]{{return b[n..];}}
fn poke(s:u8[:],n:i64){{s[n]=13;}}
fn main(){{
    var a:u8[>..]=[];a.resize(8192,17);
    var b:u8[>..]=[];b.resize(8192,27);
"""
            for label, src, dst, body, skip in [
                ("both","view(a)","writer(a)","w[4]=13;print(word(v));","paired-views"),
                ("bounds","window(a,8)","sub(a,3)","w[9]=13;print(word(v));","paired-views"),
                ("mixed","window(a,8)","writer(a)","print(word(v));poke(w,4);","paired-views"),
                ("through","view(a)","sub(a,3)","poke(w,4);print(word(v));","paired-views"),
                ("either","view(a)","writer(a)","if i>1{poke(w,9);}print(word(v));","paired-views"),
                ("escaped","view(a)","writer(a)","let r=v[1..];poke(w,4);print(word(r));","paired-views"),
                ("mixed-sites","view(a)","writer(a)","print(word(b));poke(w,9);print(word(v));","paired-views"),
                ("alias","view(a)","writer(a)","w[5]=13;print(word(v));","possible-overlap"),
                ("before","view(a)","writer(a)","w[4101]=13;print(word(v));","page-offset"),
                ("left","a[8..]","writer(a)","w[4]=13;print(word(v));",""),
                ("right","view(a)","a[3..]","w[4]=13;print(word(v));",""),
                ("distinct","view(a)","writer(b)","w[4]=13;print(word(v));",""),
                ("once","view(a)","writer(a)","w[4]=13;print(word(v));",""),
                ("read","view(a)","writer(a)","print(w[4],word(v));",""),
                ("dead","view(a)","writer(a)","if false{w[4]=13;}print(word(v));",""),
            ]:
                with self.subTest(width=width,case=label):
                    if skip=="paired-views" and width>2:
                        skip=""
                    if label!="once":
                        body="for i in 12{"+body+"}"
                    code=pre+f"let v={src};let w={dst};"+body+"}"
                    row=self.verify(code,"wide-byte-load",not skip,skip or None)
                    if skip=="paired-views":
                        e=row["evidence"]
                        self.assertTrue(e["backEdge"])
                        self.assertIn("disjoint",e["ownership"])
                        self.assertIn("blocker",e)
                        self.assertEqual(e["readBytes"]["end"]-e["readBytes"]["start"],2)
                        self.assertEqual(e["storeBounds"]["end"]-e["storeBounds"]["start"],1)

    def test_false_page_dependencies(self):
        for width in (2, 4, 8):
            ty = f"u{8*width}"
            expr = "b[0]" + "".join(f"+((b[{i}] as {ty})<<{8*i})" for i in range(1, width))
            pre = f"""fn word(b:const u8[:])->{ty}{{if b.len<{width}{{return 0;}}return {expr};}}
fn put(b:u8[:],idx:i64){{b[idx]=3;}}
fn main(){{var a:u8[>..]=[];a.resize(16384,17);"""
            for at in (0, 4095, 8191):
                for gap in (-4096, -4095, 31, 4095, 4096, 4096 + width - 1, 4096 + width, 8192):
                    if at + gap < 0:
                        continue
                    with self.subTest(width=width, at=at, delta=gap):
                        body = f"let v=a[{at+gap}..];put(v,0);print(word(a[{at}..]));"
                        keep = (gap % 4096) >= width
                        row = self.verify(pre + body + "}", "wide-byte-load", keep, "page-offset")
                        if keep:
                            continue
                        e = row["evidence"]
                        self.assertIn("4096", e["ownership"])
                        self.assertEqual(e["readBytes"], {"start":at, "end":at+width})
                        self.assertEqual(e["storeBounds"], {"start":at+gap, "end":at+gap+1})
                        self.assertIn("blocker", e)
                        self.assertNotIn("backEdge", e)
            for tag, body, allow, back in [
                ("no-history", "print(word(a));put(a,4096);", True, False),
                ("carried", "for i in 12{print(word(a));put(a,4096);}", False, True),
                ("near", "for i in 12{put(a,4095);print(word(a));}", True, False),
                ("affine", "for i in 12{put(a,i+4096);print(word(a[i..]));}", False, False),
                ("lag", "for i in 12{print(word(a[i..]));put(a,i+4097);}", False, True),
                ("stream", "for i in 8192{print(word(a[i..]));put(a,i);}", True, False),
                ("bounded", "for i in 4094..4100{put(a,i);}print(word(a));", False, False),
                ("other", "var b:u8[>..]=[];b.resize(16384,1);put(b,4096);print(word(a));", True, False),
            ]:
                with self.subTest(width=width, case=tag):
                    row = self.verify(pre + body + "}", "wide-byte-load", allow, "page-offset")
                    self.assertEqual(row["evidence"].get("backEdge", False), back)
            for count, keep in [(4096,False),(4160,True)]:
                with self.subTest(width=width, fields=count):
                    program = (f"struct Pair{{left:u8[{count}],right:u8[8]}}" +
                               pre + f"var b=Pair{{left:[3;{count}],right:[1;8]}};"
                               "put(b.right,0);print(word(b.left));}")
                    self.verify(program, "wide-byte-load", keep, "page-offset")

    def test_page_policy_is_specific_to_load_widening(self):
        src = """import std;
fn trial(a:const u8[:],q:u8)->bool{return position(a,q)==0;}
fn main(){var a:u8[>..]=[];a.resize(16384,97);a[4096]=98;print(trial(a,98));}"""
        self.verify(src, "first-byte-test", True)

    def test_overlapping_byte_ranges(self):
        programs = {label: src for label, _, src in word_cases()}
        for name, read, store, carried in [
            ("alias", (0,4), (3,4), False),
            ("alias-nested", (0,4), (3,4), False),
            ("read-alias", (2,6), (2,3), False),
            ("two-alias", (2,6), (4,5), False),
            ("ref", (0,4), (2,3), False),
            ("callback", (0,15), (0,12), False),
            ("carried", (0,15), (4,16), True),
        ]:
            with self.subTest(case=name):
                row = self.verify(programs[name], "wide-byte-load", False, "possible-overlap")
                e = row["evidence"]
                self.assertEqual(e["readBytes"], {"start":read[0], "end":read[1]})
                self.assertEqual(e["storeBounds"], {"start":store[0], "end":store[1]})
                self.assertEqual(e.get("backEdge", False), carried)
                self.assertIn("same storage", e["ownership"])
        for name in ("alias-rebind","alias-loop","alias-copy"):
            with self.subTest(no_offset=name):
                row = self.verify(programs[name], "wide-byte-load", False)
                for k in ("readBytes", "storeBounds", "backEdge"):
                    self.assertNotIn(k, row["evidence"])

    def test_read_only_case_has_a_real_diagnostic(self):
        source = next(s for k, _, s in word_cases() if k == "alias")
        source = "/* π 🪿 */ " + source.replace("\n", " ")
        row = self.verify(source, "wide-byte-load", False, "possible-overlap")
        start, end = span(source.encode(), row["range"])
        self.assertTrue(source.encode()[start:end].startswith(b"b[0]+"))
        self.assertEqual(lint("--performance-only", "--diff", self.path), (0, "", ""))
        options = ["--performance-only", "--explain-skipped"]
        rc, patch, detail = lint("--diff", *options, self.path)
        self.assertEqual((rc, patch), (0, ""))
        self.assertIn("skipped (possible-overlap)", detail)
        self.assertIn("reads bytes [0, 4), store within [3, 4)", detail)
        self.assertIn("No edit", detail)
        code, raw, err = lint("--sarif", *options, self.path)
        self.assertEqual((code, err), (0, ""))
        finding, = json.loads(raw)["runs"][0]["results"]
        self.assertEqual((finding["ruleId"], finding["level"]), ("wide-byte-load", "note"))
        evidence = finding["properties"]["evidence"]
        self.assertEqual(evidence["skipped"], "possible-overlap")
        self.assertEqual(evidence["readBytes"], {"start":0, "end":4})
        self.assertEqual(evidence["storeBounds"], {"start":3, "end":4})
        self.assertNotIn("fixes", finding)
        region = finding["locations"][0]["physicalLocation"]["region"]
        column = len(source.encode()[:start].decode().encode("utf-16-le")) // 2 + 1
        self.assertEqual(region["startColumn"], column)
        self.assertEqual([row], self.run_lint(source, 0, *options[1:], "--no-fixes"))

    def test_completed_loan_paths(self):
        for label, body, allow in [
            ("call", "see(v);STEP", True),
            ("forward", "pass(v);STEP", True),
            ("scalar", "let x=first(v);STEP print(x);", True),
            ("length", "let x=size(v);STEP print(x);", True),
            ("late", "pass(v);STEP print(v);", False),
            ("through", "let w=v;print(w);STEP", True),
            ("chain", "let w=v[..3];let z=w[1..];print(z[0]);STEP", True),
            ("branch", "if a[1]==3{print(v);STEP}", True),
            ("earlier", "if a[1]==3{if a[2]==3{print(v);}STEP}", True),
            ("other", "if a[1]==3{STEP}else{see(v);}", True),
            ("both", "if a[1]==3{print(v);STEP}else{see(v);}", True),
            ("condition", "if v.len>0{STEP}", True),
            ("call-condition", "if size(v)>0{STEP}", True),
            ("after", "if a[1]==3{STEP print(v);}", False),
            ("outer", "if a[1]==3{print(v);STEP}print(v);", False),
            ("finished-loop", "if a[1]==3{for j in 3{print(v);}STEP}", True),
            ("repeat", "for j in 3{if a[1]==3{see(v);STEP}}", False),
            ("repeated-choice", "for j in 3{if a[1]==3{STEP}else{print(v);}}", False),
            ("loop-condition", "for j in 3{if v.len>0{STEP}}", False),
            ("callee-returns", "let w=view(v);STEP print(w);", False),
            ("returned", "let w=view(v);see(w);STEP", True),
            ("turned", "let w=sub(v);print(w.len);STEP", True),
            ("chain-calls", "let w=sub(view(v));see(w);STEP", True),
            ("inline-call", "see(view(v));STEP", True),
            ("inline-print", "print(sub(v).len);STEP", True),
            ("returned-loop", "let w=view(v);for i in 2{see(w);STEP}", False),
            ("returned-defer", "let w=view(v);defer{see(w);}STEP", False),
            ("callee-extra", "let w=trace(v);print(w);STEP", False),
            ("forwarded-local", "let w=names(v);see(w);STEP", True),
            ("bounded-use", "let w=window(v,0,3);see(w);STEP", True),
            ("bounded-after", "let w=window(v,0,3);STEP see(w);", False),
            ("bounded-defer", "let w=window(v,0,3);defer{see(w);}STEP", False),
            ("bounded-owner", "let h=H{window(v,0,3)};print(h.s.len);STEP", True),
            ("bounded-escape", "let h=H{window(v,0,3)};STEP print(h.s.len);", False),
            ("bounded-repeat", "let w=window(v,0,3);for i in 2{see(w);STEP}", False),
            ("local-capture", "let w=names(v);STEP print(w.len);", False),
            ("deferred-local", "let w=names(v);defer{see(w);}STEP", False),
            ("repeated-local", "let w=names(v);for i in 2{see(w);STEP}", False),
            ("nested-call", "let w=chain(v);print(w[0]);STEP", True),
            ("unused-local", "let w=spare(v);print(w[0]);STEP", False),
            ("arithmetic", "let x=3+v[1];STEP print(x);", True),
            ("cast", "let x=v[1] as i64;STEP print(x);", True),
            ("comparison", "let x=v[0]==v[1];STEP print(x);", True),
            ("project", "let w=names(v);let x=fold(w);STEP print(x);", True),
            ("deferred-cast", "defer{print(v[1] as i64);}STEP", False),
            ("other-read", "let x=3+v[1];STEP print(x,v[1]);", False),
            ("second-use", "let q=&v[0];print(v[0]+v[1]);STEP print(q);", False),
            ("kept-reference", "let r=H{v};print(r.s[0]+1);STEP print(r.s);", False),
            ("repeated-read", "for j in 2{let x=3+v[1];STEP print(x);}", False),
            ("callee-alters", "let w=change(v);print(w);STEP", False),
            ("field", "let h=H{v};print(h.s.len);STEP", True),
            ("field-defer", "let h=H{v};defer{print(h.s.len);}STEP", False),
            ("field-escape", "let h=H{v};let w=h.s;STEP print(w.len);", False),
            ("field-copy", "let h=H{v};let w=h.s;print(w.len);STEP", True),
            ("record-through", "let h=H{v};let r=R{h};print(r.h.s.len);STEP", True),
            ("record-copy", "let h=H{v};let r=h;print(r.s.len);STEP", True),
            ("nested-record", "let r=R{H{v}};print(r.h.s.len);STEP", True),
            ("nested-later", "let r=R{H{v}};STEP print(r.h.s.len);", False),
            ("returned-record", "let h=H{sub(v)};print(h.s);STEP", True),
            ("returned-record-late", "let h=H{sub(v)};STEP print(h.s);", False),
            ("array", "let c:H[2]=[H{v},H{v}];print(c[1].s.len);STEP", True),
            ("array-late", "let c:H[2]=[H{v},H{v}];STEP print(c[1].s.len);", False),
            ("callback", "fn read(){print(v);}read();STEP", False),
            ("deferred", "if a[1]==3{defer{see(v);}STEP}", False),
            ("caller-alias", "let w=v;print(v);STEP print(w);", False),
            ("callee-alias", "let w=v[1..];see(w);STEP see(w);", False),
            ("borrow", "let q=&v[0];print(q);STEP", True),
            ("escape-ref", "let q=&v[0];STEP print(q);", False),
            ("escape-ref-defer", "let q=&v[0];defer{print(q);}STEP", False),
            ("escape-ref-repeat", "let q=&v[0];for j in 3{print(q);STEP}", False),
            ("both-inputs", "pair(v,v);STEP", True),
            ("write-call", "update(v);STEP", False),
            ("deferred-call", "delayed(v);STEP", False),
            ("nested", "let w=v[..2];pass(w);STEP", True),
        ]:
            for bounded in (True,False):
                with self.subTest(case=label, bounded=bounded):
                    ty = "u8[..192]" if bounded else "u8[>..]"
                    action = "dst.clear();for i in 32" if bounded else "for i in n"
                    src = """fn fill(dst:TYPE&,n:i64){ACTION{dst.push(42);}}
fn window(b:const u8[:],lo:i64,hi:i64)->const u8[:]{return b[lo..hi];}
fn see(s:const u8[:]){print(s.len);}
fn pair(s:const u8[:],t:const u8[:]){print(s.len,t.len);}
fn pass(s:const u8[:]){see(s);}
fn first(s:const u8[:])->u8{return s[0];}
fn size(s:const u8[:])->i64{return s.len;}
fn view(s:const u8[:])->const u8[:]{return s;}
fn sub(s:const u8[:])->const u8[:]{return s[1..];}
fn trace(s:const u8[:])->const u8[:]{print(s.len);return s;}
fn names(s:const u8[:])->const u8[:]{let x=sub(s);let y=x[..];return sub(y);}
fn chain(s:const u8[:])->const u8[:]{return sub(sub(s));}
fn spare(s:const u8[:])->const u8[:]{let x=s[..];return s;}
fn fold(s:const u8[:])->i64{if s.len<2{return 0;}return (s[0] as i64)*3+s[1];}
fn change(s:u8[:])->const u8[:]{s[0]=7;return s;}
struct H{s:const u8[:]}
struct R{h:H}
fn update(s:u8[:]){s[0]=4;}
fn delayed(s:const u8[:]){defer{print(s.len);}}
fn main(){
 var a:TYPE=[];a.resize(64,3);
 let v=a[..4];
 BODY print(a.len);
}""".replace("TYPE",ty).replace("ACTION",action)
                    src = src.replace("BODY",body.replace("STEP","fill(a,32);"))
                    row = self.verify(src, "bounded-fill" if bounded else "fill-loop",
                                      allow, manual=not bounded)
                    if allow:
                        self.assertIn("prior views",row["evidence"]["ownership"])

    def test_rebound_holder_fields(self):
        for label, init, first, last, allow in [
            ("field","Hold{b[..]}","h.v=c[1..];","print(h.v);",True),
            ("nested","Group{Hold{b[..]}}","h.h.v=c[..];","print(h.h.v.len);",True),
            ("mixed","Pair{x:b[..],y:c[..]}","h.y=b[..];","print(h.x,h.y.len);",True),
            ("opposite-order","Pair{y:left,x:right}","h.x=c[..];","print(h.y);",True),
            ("scalar","Span{b[..],3}","h.pos=2;h.v=c[..];","print(h.v[0],h.pos);",True),
            ("scalar-live","Span{b[..],3}","h.pos=2;h.v=a[..];","print(h.v[0],h.pos);",False),
            ("replace","Group{Hold{b[..]}}","h.h=Hold{c[..]};","print(h.h.v);",True),
            ("replace-alias","Group{Hold{b[..]}}","h.h=Hold{a[..]};","print(h.h.v);",False),
            ("default","Maybe{v:b[..]}","h.v=c[..];","print(h.v);",False),
            ("other-field","Pair{b[..],a[..]}","h.x=c[..];","print(h.x,h.y);",False),
            ("pick","Hold{b[..]}","h.v=if a.len>4{b[..]}else{c[..]};","print(h.v);",True),
            ("pick-alias","Hold{b[..]}","h.v=if a.len>4{b[..]}else{a[..]};","print(h.v);",False),
            ("index-use","Span{b[..],3}","h.pos=2;h.v=c[..];","print(h.v[h.pos]);",False),
            ("initial","Hold{a[..]}","h.v=c[..];","print(h.v);",False),
            ("current","Hold{b[..]}","h.v=a[..];","print(h.v);",False),
            ("previous","Hold{b[..]}","h.v=a[..];h.v=c[..];","print(h.v);",False),
            ("late","Hold{b[..]}","h.v=c[..];","print(h.v);h.v=a[..];",False),
            ("later-peer","Hold{b[..]}","","print(h.v);h.v=c[..];",True),
            ("repeat","Hold{b[..]}","for j in 2{","print(h.v);h.v=c[..];}",True),
            ("carried","Hold{b[..]}","for j in 2{","print(h.v);h.v=a[..];}",False),
            ("array","[Hold{c[..]},Hold{b[..]}]","h[k].v=c[..];","print(h[k].v);",True),
            ("array-peer","[Hold{c[..]},Hold{b[..]}]","h[1].v=b[..];","print(h[0].v);",True),
            ("array-alias","[Hold{c[..]},Hold{a[..]}]","h[0].v=b[..];","print(h[1].v);",False),
            ("array-write","[Hold{c[..]},Hold{b[..]}]","h[k].v=a[..];","print(h[k].v);",False),
            ("escaped","Hold{b[..]}","let r=&h;r.v=c[..];","print(r.v);",False),
            ("unknown","Hold{b[..]}","change(h,c);","print(h.v);",False),
            ("indirect","Hold{b[..]}","change(h,a);","print(h.v);h.v=c[..];",False),
            ("saved","Hold{b[..]}","let v=h.v;h.v=c[..];","print(v);",False),
            ("stored","Hold{b[..]}","let r=&h.v[0];h.v=c[..];","print(r);",False),
            ("closure","Hold{b[..]}","fn read()->i64{return h.v.len;}h.v=c[..];","print(read());",False),
            ("deferred","Hold{b[..]}","defer {print(h.v);}h.v=c[..];","",False),
        ]:
            for bounded in (True,False):
                with self.subTest(case=label,bounded=bounded):
                    ty="u8[..128]" if bounded else "u8[>..]"
                    action="assert(dst.cap-dst.len>=32);for i in 32" if bounded else "for i in n"
                    src="""struct Hold{v:const u8[:]}
struct Group{h:Hold}
struct Pair{x:const u8[:],y:const u8[:]}
struct Span{v:const u8[:],pos:i64}
struct Maybe{v:const u8[:],pos:i64=0}
fn change(x:Hold&,y:const u8[:]){x.v=y;}
fn fill(dst:TYPE&,n:i64){ACTION{dst.push(42);}}
fn relay(b:TYPE&){fill(b,32);}
fn main(){
 var a:TYPE=[];a.resize(32,3);
 var b:TYPE=[];b.resize(32,4);
 var c:TYPE=[];c.resize(32,5);
 let k=a.len%2;let left=b[..];let right=c[..];let h=INIT;
 BEFORE relay(a); AFTER print(a.len,b.len,c.len);
}""".replace("TYPE",ty).replace("ACTION",action).replace("INIT",init)
                    src=src.replace("BEFORE",first).replace("AFTER",last)
                    row=self.verify(src,"bounded-fill" if bounded else "fill-loop",
                                    allow,manual=not bounded)
                    if allow:self.assertIn("slice bindings",row["evidence"]["ownership"])

    def test_mutable_slice_loans(self):
        for label, start, before, after, allow in [
            ("stable", "b", "", "print(v[1]);", True),
            ("last-read", "a", "print(v.len);", "", True),
            ("before", "a", "let q=v[1];", "print(q);", True),
            ("one", "b", "v=c[..];", "print(v);", True),
            ("pick", "b", "v=if a[1]==3{b[..]}else{c[..]};", "print(v);", True),
            ("second-arm", "b", "v=if a[1]==3{b[..]}else{a[..]};", "print(v);", False),
            ("nested", "b", "v=if a[1]==3{b[..]}else{if c[0]==5{b[..]}else{c[..]}};", "print(v);", True),
            ("nested-alias", "b", "v=if a[1]==3{b[..]}else{if c[0]==5{b[..]}else{a[..]}};", "print(v);", False),
            ("element", "b", "v[1]=7;v=c[..];", "print(v);", True),
            ("element-alias", "b", "v[1]=7;v=a[..];", "print(v);", False),
            ("dot", "b", "v.=c[..];", "print(v);", True),
            ("two", "b", "v=b[2..];v=c[..];", "print(v[1]);", True),
            ("both", "b", "if a[1]==3{v=c[..];}else{v=b[..];}", "print(v);", True),
            ("repeat", "b", "for j in 2{v=c[..];", "print(v);}", True),
            ("later", "b", "", "v=c[..];print(v);", True),
            ("live", "a", "", "print(v.len);", False),
            ("original", "a", "v=c[..];", "print(v);", False),
            ("assigned", "b", "v=a[..];", "print(v);", False),
            ("earlier", "b", "v=a[..];v=c[..];", "print(v);", False),
            ("future", "b", "v=c[..];", "v=a[..];print(v);", False),
            ("carried", "b", "for j in 2{", "print(v);v=a[..];}", False),
            ("mixed", "b", "if a[1]==3{v=a[..];}else{v=c[..];}", "print(v);", False),
            ("alias", "b", "let r=&v;r=a[..];", "print(v);", False),
            ("indirect", "b", "change(v,a);", "print(v);", False),
            ("explicit", "b", "change(&v,c);", "print(v);", False),
            ("retained", "a", "let u=v[1..];v=c[..];", "print(u[0]);", False),
            ("saved", "a", "let q=&v[0];v=c[..];", "print(q);", False),
            ("shadow", "a", "{var v=c[..];print(v[1]);}", "print(v);", False),
            ("capture", "b", "fn get()->i64{return v.len;}v=c[..];", "print(get());", False),
            ("defer", "b", "defer{print(v);}v=c[..];", "print(v);", False),
        ]:
            for bounded in (True,False):
                with self.subTest(case=label, bounded=bounded):
                    ty = "u8[..128]" if bounded else "u8[>..]"
                    action = "dst.clear();for i in 32" if bounded else "for i in n"
                    src = """fn change(s:u8[:]& ,u:u8[:]){s=u;}
fn fill(dst:TYPE&,n:i64){ACTION{dst.push(42);}}
fn relay(b:TYPE&){fill(b,32);}
fn main(){
 var a:TYPE=[];a.resize(64,3);
 var b:TYPE=[];b.resize(64,4);
 var c:TYPE=[];c.resize(64,5);
 var v=START[..4];
 BEFORE relay(a); AFTER print(a.len,b.len,c.len);
}""".replace("TYPE",ty).replace("ACTION",action).replace("START",start)
                    src = src.replace("BEFORE",before).replace("AFTER",after)
                    row = self.verify(src,"bounded-fill" if bounded else "fill-loop",
                                      allow,manual=not bounded)
                    if allow:
                        self.assertIn("prior views" if start=="a" else "slice bindings",
                                      row["evidence"]["ownership"])

    def test_lifetime_holders_across_calls(self):
        start = """fn fill(out:u8[>..]&,n:i64){for i in n {out.push(42);}}
fn relay(b:u8[>..]&){fill(b,24);}
fn main(){
 var a:u8[>..]=[];a.resize(64,0);
 var b:u8[>..]=[];b.resize(64,0);
"""
        for name, body, allow in [
            ("same", "let v=a[1..3]; fill(a,28); print(v);", False),
            ("different", "let v=b[1..3]; fill(a,28); print(v);", True),
            ("nested", "let v=a[2..]; let w=v[2..]; relay(a); print(w);", False),
            ("mixed", "let v=a[..]; relay(b); relay(a); print(v);", False),
            ("expired", "if a.len>0{let v=a[..];print(v);} relay(a);", True),
            ("later", "relay(a); let v=a[..]; print(v);", True),
            ("element", "let p=&a[0]; relay(a); print(p);", False),
            ("held", "let h=Hold{a[..]}; relay(a); print(h.view.len);", False),
            ("backedge", "for c in a {fill(a,1);print(c);}", False),
            ("forward", "let v=b[..];relay(a);fill(a,24);print(v);", True),
        ]:
            with self.subTest(case=name):
                row = self.verify("struct Hold{view:const u8[:]}\n"+start+body+"print(a.len);}",
                                  "fill-loop", allow, manual=True)
                if name == "forward":
                    self.assertEqual(row["evidence"]["checkedPaths"], 2)

    def test_source_destination_separation(self):
        for name, calls, allow in [
            ("aliased", "copy_into(a,a);", False),
            ("distinct", "copy_into(a,b);", True),
            ("mixed", "copy_into(a,b);copy_into(b,b);", False),
            ("subview", "let v=a[3..];copy_into(a,v);", False),
            ("subview-other", "let v=b[3..];copy_into(a,v);", True),
            ("forwarded", "relay(a,b);relay(b,a);", True),
            ("forwarded-alias", "relay(a,b);relay(b,b);", False),
            ("tail", "copy_into(a,tail(b));", True),
            ("tail-alias", "copy_into(a,tail(a));", False),
            ("tail-pair", "copy_into(a,tail(b));copy_into(b,tail(a));", True),
            ("tail-pair-mixed", "copy_into(a,tail(b));copy_into(b,tail(b));", False),
            ("opaque", "let s=if a.len>0{a[..]}else{b[..]};copy_into(b,s);", False),
        ]:
            source = """fn copy_into(out:u8[>..]&,src:const u8[:]){for x in src{out.push(x);}}
fn tail(s:const u8[:])->const u8[:]{return s[2..];}
fn relay(a:u8[>..]&,b:const u8[:]){copy_into(a,b);}
fn main(){var a:u8[>..]=[];a.resize(64,0);var b:u8[>..]=[];b.resize(64,1);
""" + calls + "print(a.len,b.len);}"
            with self.subTest(case=name):
                row = self.verify(source, "push-loop", allow, manual=True)
                if allow:
                    self.assertEqual(row["evidence"]["ownership"], "separate source and destination")

    def test_affine_store_ranges(self):
        for label, sequence, write, ok, reason, bounds in [
            ("below", "12", "w[i]", True, None, None),
            ("one-hit", "13", "w[i]", False, "possible-overlap", (4,17)),
            ("all-hit", "4", "w[i+12]", False, "overlapping-store", (16,20)),
            ("alias-above", "8", "w[i+44]", True, None, None),
            ("last-byte", "4..20", "a[i+43]", False, "possible-overlap", (47,63)),
            ("past-end", "4..20", "a[i+44]", True, None, None),
            ("derived", "8", "a[k]", True, None, None),
            ("nonliteral-bound", "n", "a[i]", False, "possible-overlap", None),
            ("nonliteral-start", "n..12", "a[i]", False, "possible-overlap", None),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn run(a:u8[:],n:i64){
 let x:const u8[:]=a[16..48];
 let w=a[4..];
 for i in TRIPS{
  let k=i+48;
  let m=hash(x);
  WHERE=7;
  let z=hash(x);
  print(m,z,a);
 }
}
fn main(){var bytes:u8[64]=[5;64];run(bytes,5);}""".replace("TRIPS",sequence).replace("WHERE",write)
                row = self.verify(source, "duplicate-hash", ok, reason)
                facts = row["evidence"]
                if ok:
                    self.assertEqual(facts["disjointStores"],1)
                    self.assertIn(write+"=7;", edit(source.encode(),[row["fix"]]).decode())
                else:
                    point = facts["blocker"]
                    self.assertEqual(point["path"],str(self.path))
                    self.assertEqual(source[slice(*span(source.encode(),point["range"]))],"=")
                    if bounds is None:
                        self.assertNotIn("readBytes",facts)
                        self.assertNotIn("storeBounds",facts)
                    else:
                        self.assertEqual(facts["readBytes"],{"start":16,"end":48})
                        self.assertEqual(facts["storeBounds"],{"start":bounds[0],"end":bounds[1]})
                        rc, text, err = lint("--performance-only","--explain-skipped",self.path)
                        self.assertEqual((rc,err),(0,""))
                        self.assertIn("reads bytes [16, 48)", text)
                        self.assertIn(f"store within [{bounds[0]}, {bounds[1]})", text)
                        rc, text, err = lint("--performance-only","--sarif","--explain-skipped",self.path)
                        self.assertEqual((rc,err),(0,""))
                        item, = json.loads(text)["runs"][0]["results"]
                        for key in ("readBytes","storeBounds"):
                            self.assertEqual(item["properties"]["evidence"][key],facts[key])

    def test_hash_through_forwarded_writes(self):
        template="""import std;
fn stamp(dst:u8[:],idx:i64,unused:u8[:],v:u8){dst[idx]=v;}
fn forward(src:u8[:],idx:i64,out:u8[:],v:u8){stamp(out[1..],idx,src,v);}
fn relay(idx:i64,src:u8[:],out:u8[:],v:u8){forward(out,idx,src[2..],v);}
fn four(out:u8[:],src:u8[:],idx:i64,v:u8){relay(idx,src[3..],out,v);}
fn pair(left:u8[:],right:u8[:]){left[1]=7;right[2]=8;}
fn reverse(a:u8[:],b:u8[:]){pair(b,a[1..]);}
fn visit(z:u8[:],peer:u8[:],n:i64){
    let x:const u8[:]=z[16..48];
    let a=hash(x);
    BODY
    let b=hash(x);
    print(a,b,z,peer);
}
fn main(){
    var data:u8[80]=[3;80];var spare:u8[80]=[5;80];
    visit(data,data,-1);visit(data,spare,0);
}"""
        for body,calls,writes,why,bounds in [
            ("forward(peer,14,z,7);",2,1,None,(15,16)),
            ("forward(peer,15,z,7);",0,0,"overlapping-store",(16,17)),
            ("forward(z,0,peer,8);",0,0,"possible-overlap",None),
            ("relay(n&7,z[5..],peer,1);",3,1,None,(8,16)),
            ("relay(n&7,z[6..],peer,1);",0,0,"possible-overlap",(9,17)),
            ("four(peer,z[9..],(n%2)*33,3);",4,1,None,(15,49)),
            ("four(peer,z[9..],(n%2)*32,3);",0,0,"possible-overlap",(15,48)),
            ("reverse(z[45..],z[14..]);",2,2,None,None),
            ("reverse(z[44..],z[14..]);",0,0,"overlapping-store",(47,48)),
            ("reverse(z[45..],peer);",0,0,"possible-overlap",None),
            ("reverse(z[45..],z[14..]);forward(peer,14,z,7);",4,3,None,None),
        ]:
            with self.subTest(body=body):
                src=template.replace("BODY",body)
                row=self.verify(src,"duplicate-hash",not why,why)
                e=row["evidence"]
                if not why:
                    self.assertEqual(e["storeCalls"],calls)
                    self.assertEqual(e["disjointStores"],writes)
                    self.assertIn(body,edit(src.encode(),[row["fix"]]).decode())
                else:
                    loc=e["blocker"]["range"]
                    self.assertEqual(src[slice(*span(src.encode(),loc))],body.split("(")[0])
                if bounds:
                    self.assertEqual(e["storeBounds"],dict(zip(("start","end"),bounds)))
                    self.assertEqual(e["readBytes"],{"start":16,"end":48})
                else:
                    self.assertNotIn("storeBounds",e)
        # Reordering at any hop changes which caller argument is written.
        swapped=template.replace("BODY","four(peer,z[9..],0,3);")
        self.verify(swapped,"duplicate-hash",True)
        other=swapped.replace("relay(idx,src[3..],out,v);","relay(idx,out[3..],src,v);")
        self.verify(other,"duplicate-hash",False,"possible-overlap")

    def test_forwarded_store_barriers(self):
        template="""import std;
fn poke(t:u8[:])->u8{t[17]=1;return 0;}
fn index(t:u8[:])->i64{t[17]=1;return 0;}
fn stamp(s:u8[:],i:i64,b:u8){s[i]=2;}
fn go(s:u8[:],i:i64,b:u8){BODY}
fn next(s:u8[:],i:i64,b:u8){go(s,i,b);}
fn last(s:u8[:],i:i64,b:u8){next(s,i,b);}
fn extra(s:u8[:],i:i64,b:u8){last(s,i,b);}
fn visit(z:u8[:]){
    let x:const u8[:]=z[16..48];
    let a=hash(x); last(z,2,7); let b=hash(x);
    print(a,b,z);
}
fn main(){var data:u8[64]=[3;64];visit(data);}"""
        safe="stamp(s,i,b);"
        src=template.replace("BODY",safe)
        self.verify(src,"duplicate-hash",True)
        for body in [
            "stamp(s,i,poke(s));", "stamp(s,index(s),b);",
            "stamp(s[index(s)..],i,b);", "stamp(s[..index(s)],i,b);",
            "s[16]=b;"+safe, safe+"s[16]=b;", safe+"stamp(s,16,b);",
            "defer { s[17]=b; }"+safe, "if i>0 { "+safe+" }",
        ]:
            with self.subTest(body=body):
                self.assertEqual(self.run_lint(template.replace("BODY",body),0,"--advice"),[])
        for changed in [
            src.replace("last(z,2,7);","extra(z,2,7);"),
            src.replace("fn go(s:u8[:],i:i64,b:u8)","fn go(s:u8[:],i:i64,b:u8=5)"),
            src.replace("fn go(s:u8[:],i:i64,b:u8)","fn go<T>(s:u8[:],i:i64,b:T)"),
            src.replace("hash(x)","sum(x)"),
        ]:
            with self.subTest(src=changed):
                self.assertEqual(self.run_lint(changed,0,"--advice"),[])

    def test_intervening_store_calls(self):
        template = """import std;
fn put(s:u8[:],v:u8){ s[0]=v; }
fn pair(s:u8[:],t:u8[:]){ s[0]=1; t[1]=2; }
fn at(s:u8[:],i:i64){ s[i]=3; }
fn alter(s:u8[:])->u8{ s[2]=9; return 3; }
fn visit(z:u8[:],s:u8[:],q:u8,n:i64){
 let x:const u8[:]=z[2..27];
 let tail=z[1..]; var other:u8[8]=[0;8];
 let a=hash(x); STORE let b=hash(x); print(a,b,z,s,other);
}
fn main(){var data:u8[48]=[0;48];var spare:u8[48]=[1;48];
 visit(data,spare,9,0);visit(data,data[2..],7,1);}"""
        for store, count, reason, byte in [
            ("put(z,q);", 1, None, None),
            ("put(tail,1);", 1, None, None),
            ("put(z[27..40],q);", 1, None, None),
            ("put(other[..],q);", 1, None, None),
            ("at(tail,26);", 1, None, None),
            ("pair(tail,z[26..]);", 2, None, None),
            ("put(tail,q);z[27]=q;pair(z,tail[25..]);", 4, None, None),
            ("put(z[2..],1);", 0, "overlapping-store", 2),
            ("at(tail,25);", 0, "overlapping-store", 26),
            ("pair(tail,z[25..]);", 0, "overlapping-store", 26),
            ("pair(z[5..],z[26..]);", 0, "overlapping-store", 5),
            ("put(z,q);put(z[4..],q);put(tail,q);", 0, "overlapping-store", 4),
            ("put(s,q);", 0, "possible-overlap", None),
            ("pair(z,s);", 0, "possible-overlap", None),
        ]:
            with self.subTest(store=store):
                src = template.replace("STORE",store)
                row = self.verify(src, "duplicate-hash", count > 0, reason)
                facts = row["evidence"]
                if count:
                    self.assertEqual(facts["disjointStores"], count)
                    self.assertEqual(facts["storeCalls"], store.count("("))
                    self.assertEqual(self.run_lint(src, 1, "--advice"), [row])
                    self.assertIn(store, edit(src.encode(), [row["fix"]]).decode())
                elif byte is not None:
                    self.assertEqual(facts["readBytes"], {"start":2, "end":27})
                    self.assertEqual(facts["storeBounds"], {"start":byte, "end":byte+1})
                    self.assertIn(src[slice(*span(src.encode(),facts["blocker"]["range"]))],
                                  ["put", "pair", "at"])
        for store, replacement in [
            ("put(z,alter(z));", ""),
            ("put(z[alter(z)..],q);", ""),
            ("put(z[..alter(z)],q);", ""),
            ("put(z,q);", "s[0]=v; defer {s[2]=v;}"),
            ("put(z,q);", "s[0]=v; if v>1 {s[3]=v;}"),
            ("put(z,q);", "s[0]=v; at(s,4);"),
            ("put(z,q);", "s[0]=v; s[2]+=v;"),
            ("put(z,q);", "s[0]=v; s[1]=alter(s);"),
            ("put(z,q);", "for i in 3 {s[i]=v;}"),
            ("at(z,n);", ""),
            ("at(tail,alter(z));", ""),
            ("indirect(put,tail,q);", ""),
        ]:
            with self.subTest(store=store, body=replacement):
                src = template.replace("STORE",store)
                if store.startswith("indirect"):
                    src += "\nfn indirect(f:fn(u8[:],u8),s:u8[:],v:u8){f(s,v);}"
                if replacement:
                    src = src.replace("s[0]=v;",replacement)
                self.assertEqual(self.run_lint(src, 0, "--advice"), [])

        # Do not assume a generic instance or an optional actual has
        # the same body or evaluation as an ordinary direct store.
        for signature, call in [
            ("fn store<T>(s:u8[:], c:T){s[0]=1;}", "store(z,q);"),
            ("fn store(s:u8[:], c:u8=1){s[0]=c;}", "store(z);"),
            ("fn store(s:u8[:], c:u8){s[0]=c; s[1]=c; s[0]=c; s[1]=c; s[0]=c;}", "store(z,q);"),
            ("fn store(s:u8[:],t:u8[:],u:u8[:],v:u8[:],q:u8){s[0]=q;}", "store(z,z,z,z,q);"),
            ("fn store(s:u8[:],t:u8[:]){s[0]=1;}", "store(z,z[alter(z)..]);"),
        ]:
            with self.subTest(call=call):
                src = template.replace("STORE", call) + "\n" + signature
                self.assertEqual(self.run_lint(src, 0), [])
                self.assertEqual(self.run_lint(src, 0, "--advice"), [])

    def test_store_call_index(self):
        for trips, accepted in (("4", True), ("5", False), ("1..5", False), ("n", False)):
            src = """import std;
fn put(s:u8[:],j:i64){s[j+1]=9;}
fn f(z:u8[:],n:i64){
 let x:const u8[:]=z[8..40];
 for i in TRIPS{let a=hash(x);put(z[3..],i);let b=hash(x);print(a,b);}
}
fn main(){var a:u8[48]=[0;48];f(a,4);}""".replace("TRIPS",trips)
            with self.subTest(trips=trips):
                row = self.verify(src, "duplicate-hash", accepted, "possible-overlap")
                if trips == "5":
                    self.assertEqual(row["evidence"]["storeBounds"], {"start":4, "end":9})

    def test_masked_byte_stores(self):
        template = """import std;
fn put(s:u8[:],idx:i64){s[idx]=9;}
fn touch(s:u8[:],idx:i64){s[(idx & 7)+1]=9;}
fn visit(z:u8[:],other:u8[:],n:i64){
 let x:const u8[:]=z[16..48];
 let left=z[8..];let slot=n & 15;
 let a=hash(x); STORE let b=hash(x);print(a,b,z);
}
fn main(){var data:u8[64]=[2;64];visit(data,data[16..],-1);visit(data,data,0);}"""
        for store, allowed, reason, bounds in [
            ("z[n & 15]=3;", True, None, (0,16)),
            ("z[n & 16]=3;", False, "possible-overlap", (0,17)),
            ("z[(n & 7)+9]=3;", False, "possible-overlap", (9,17)),
            ("z[(n & 7)+16]=3;", False, "overlapping-store", (16,24)),
            ("z[(n & 7)+47]=3;", False, "possible-overlap", (47,55)),
            ("z[(n & 7)+48]=3;", True, None, (48,56)),
            ("z[(n & 10)+5]=3;", True, None, (5,16)),
            ("z[(n & 10)+6]=3;", False, "possible-overlap", (6,17)),
            ("z[slot]=3;", True, None, (0,16)),
            ("left[n & 7]=3;", True, None, (8,16)),
            ("left[n & 8]=3;", False, "possible-overlap", (8,17)),
            ("put(left,n & 7);", True, None, (8,16)),
            ("put(left,n & 15);", False, "possible-overlap", (8,24)),
            ("put(z[48..],n & 15);", True, None, (48,64)),
            ("touch(z[7..],slot);", True, None, (8,16)),
            ("touch(z[8..],slot);", False, "possible-overlap", (9,17)),
            ("z[n & 7]=3;put(left,n & 7);", True, None, None),
            ("z[n & 7]=3;other[n & 7]=3;", False, "possible-overlap", None),
            ("other[n & 7]=3;", False, "possible-overlap", None),
            ("z[(n & 7)+2147483647]=3;", False, "possible-overlap", None),
            ("z[n & 4096]=3;", False, "possible-overlap", None),
        ]:
            with self.subTest(store=store):
                src = template.replace("STORE",store)
                row = self.verify(src,"duplicate-hash",allowed,reason)
                facts = row["evidence"]
                if bounds:
                    self.assertEqual(facts["readBytes"],{"start":16,"end":48})
                    self.assertEqual(facts["storeBounds"],{"start":bounds[0],"end":bounds[1]})
                else:
                    self.assertNotIn("readBytes",facts)
                    self.assertNotIn("storeBounds",facts)
                if allowed:
                    self.assertIn(store,edit(src.encode(),[row["fix"]]).decode())
        for store in ["z[n & slot]=7;",
                      "z[change(z) & 7]=7;", "z[n & 7]=change(z) as! u8;",
                      "z[n & 7]=2;z[16]=7;", "z[n & 7]=2;put(other,0);"]:
            with self.subTest(store=store):
                src = template.replace("STORE",store) + "\nfn change(s:u8[:])->i64{s[17]=9;return 0;}"
                self.assertEqual(self.run_lint(src,0,"--advice"),[])

    def test_euclidean_and_strided_stores(self):
        # Goose % uses Euclidean remainder. -1 reaches the last slot.
        template = """import std;
fn put(s:u8[:],idx:i64){s[idx]=9;}
fn touch(s:u8[:],idx:i64){s[(idx%5)*3+3]=9;}
fn change(s:u8[:])->i64{s[17]=9;return 0;}
fn visit(z:u8[:],other:u8[:],n:i64){
 let x:const u8[:]=z[16..48];
 let left=z[8..];let slot=3*(n%5);
 let a=hash(x); STORE let b=hash(x);print(a,b,z);
}
fn main(){var data:u8[64]=[2;64];visit(data,data[16..],-1);visit(data,data,0);}"""
        for store, allowed, bounds in [
            ("z[n%1]=7;",True,(0,1)),
            ("z[n%8]=7;",True,(0,8)),
            ("z[n%16]=7;",True,(0,16)),
            ("z[n%17]=7;",False,(0,17)),
            ("z[(n%8)+48]=7;",True,(48,56)),
            ("z[48+n%16]=7;",True,(48,64)),
            ("z[47+n%16]=7;",False,(47,63)),
            ("z[3+3*(n%5)]=7;",True,(3,16)),
            ("z[(n%5)*3+3]=7;",True,(3,16)),
            ("z[4+3*(n%5)]=7;",False,(4,17)),
            ("z[(n&3)*4+3]=7;",True,(3,16)),
            ("z[(n&3)*4+4]=7;",False,(4,17)),
            ("z[3+slot]=7;",True,(3,16)),
            ("z[slot+4]=7;",False,(4,17)),
            ("touch(z,n);",True,(3,16)),
            ("touch(z[1..],n);",False,(4,17)),
            ("put(z,n);",False,None),
            ("touch(z,n%5);",True,(3,16)),
            ("touch(z[1..],n%5);",False,(4,17)),
            ("put(left,n%8);",True,(8,16)),
            ("put(left,n%9);",False,(8,17)),
            ("put(z[48..],4*(n&3));",True,(48,61)),
            ("put(z,48+4*(n%4));",True,(48,61)),
            ("put(other,(n%5)*3);",False,None),
            ("z[n%4096]=7;",False,(0,4096)),
            ("z[n%4097]=7;",False,None),
            ("z[16*(n%257)]=7;",False,None),
            ("z[2147483647*(n%2147483647)]=7;",False,None),
            ("z[2147483647+n%2]=7;",False,None),
        ]:
            with self.subTest(store=store):
                src = template.replace("STORE",store)
                row = self.verify(src,"duplicate-hash",allowed,"possible-overlap")
                facts = row["evidence"]
                if bounds:
                    self.assertEqual(facts["readBytes"],{"start":16,"end":48})
                    self.assertEqual(facts["storeBounds"],{"start":bounds[0],"end":bounds[1]})
                else:
                    self.assertNotIn("storeBounds",facts)
                if allowed:
                    self.assertIn(store,edit(src.encode(),[row["fix"]]).decode())
        for store in ["z[rem(n,7)]=7;", "z[n%slot]=7;", "z[n%-8]=7;",
                      "z[change(z)%8]=7;", "z[n%8]=change(z) as! u8;",
                      "z[change(z)*(n%3)]=7;", "z[(n%3)*slot]=7;",
                      "z[n%8]=7;z[16]=7;", "z[n%8]=7;put(other,0);"]:
            with self.subTest(store=store):
                self.assertEqual(self.run_lint(template.replace("STORE",store),0,"--advice"),[])

    def test_hash_store_sparse_intersection(self):
        # Use independently enumerated candidate bytes as the oracle.
        # The input can run through the middle of the store envelope.
        src = """import std;
fn take(z:const u8[:],lo:i64,hi:i64)->const u8[:]{return z[lo..hi];}
fn poke(z:u8[:],idx:i64){z[idx]=7;}
fn write(z:u8[:],n:i64){z[EXPR]=7;}
fn visit(z:u8[:],other:u8[:],n:i64){
 let x:const u8[:]=take(z,16,48);
 let out=z[7..];let slot=EXPR;
 let a=hash(x); STORE let b=hash(x);print(a,b,z);
}
fn main(){var data:u8[4200]=[2;4200];visit(data,data[16..],-1);visit(data,data,0);}"""
        for op, limit, stride in [
            ("&",64,1), ("&",71,1), ("&",72,1), ("&",73,1), ("&",80,1),
            ("&",127,1), ("&",160,1), ("&",192,1), ("&",2049,1), ("&",4095,1),
            ("&",9,8), ("&",11,8), ("&",13,8), ("&",65,2),
            ("%",2,40), ("%",2,41), ("%",7,41), ("%",7,8), ("%",3,2047),
        ]:
            term = f"(n {op} {limit})"
            idx = term if stride==1 else f"{term} * {stride}"
            values = [i for i in range(limit+1) if (i & limit) == i] if op=="&" else range(limit)
            offsets = [7 + stride*i for i in values]
            allowed = all(not 16<=at<48 for at in offsets)
            for store in [f"z[7+{idx}]=7;", "out[slot]=7;", f"poke(out,{idx});", "write(out,n);"]:
                with self.subTest(op=op,limit=limit,stride=stride,store=store):
                    code=src.replace("EXPR",idx).replace("STORE",store)
                    row=self.verify(code,"duplicate-hash",allowed,"possible-overlap")
                    e=row["evidence"]
                    self.assertEqual(e["readBytes"], {"start":16,"end":48})
                    self.assertEqual(e["storeBounds"], {"start":7,"end":max(offsets)+1})
                    if allowed:
                        self.assertEqual(e["storeStride"],stride)
                        self.assertEqual(e.get("storeMask"),limit if op=="&" else None)
                        self.assertIn(store,edit(code.encode(),[row["fix"]]).decode())
                        self.assertEqual(row["fix"]["newText"],"a")
                    else:
                        self.assertNotIn("storeStride",e)
                        self.assertNotIn("storeMask",e)

        base=src.replace("EXPR","n & 64")
        for store in ["write(other,n);", "write(out,n);z[47]=8;", "z[16]=7;write(out,n);",
                      "write(out,n);poke(other,0);"]:
            with self.subTest(store=store):
                row=self.verify(base.replace("STORE",store),"duplicate-hash",False)
                self.assertNotIn("storeStride",row["evidence"])
        # A second varying displacement invalidates the first pattern.
        # Both masks individually skip the window. Their sum reaches 16.
        double=src.replace("EXPR","n & 72").replace("out=z[7..]","out=z[(n & 72)..]")
        code=double.replace("STORE","out[slot]=7;")
        row=self.verify(code,"duplicate-hash",False)
        self.assertNotIn("storeStride",row["evidence"])
        # With two safe stores do not display a single pattern for both.
        code=base.replace("STORE","write(out,n);poke(z,n & 71);")
        e=self.verify(code,"duplicate-hash",True)["evidence"]
        self.assertEqual(e["disjointStores"],2)
        for k in ("storeBounds","storeStride","storeMask"):
            self.assertNotIn(k,e)

    def test_hash_store_tiled_intersection(self):
        src="""import std;
fn put(s:u8[:],idx:i64){s[idx]=9;}
fn store(s:u8[:],r:i64,c:i64){s[ROW+COL]=9;}
fn visit(z:u8[:],peer:u8[:],r:i64,c:i64){
 let key:const u8[:]=z[16..48];
 let row=z[5+ROW..];let ix=ROW+COL+5;
 let a=hash(key);STORE let b=hash(key);print(a,b,z);
}
fn main(){
 var data:u8[4200]=[4;4200];var other:u8[4200]=[2;4200];
 visit(data,data,-1,8);visit(data,other,8,7);
}"""
        def term(op,k,stride,name):
            vals=range(k) if op=="%" else [i for i in range(k+1) if i&k==i]
            info={"stride":stride,"maxIndex":max(vals)}
            if op=="&":
                info["mask"]=k
            expr=f"({name}{op}{k})"
            return (expr if stride==1 else f"{stride}*{expr}"),[stride*v for v in vals],info

        for first,second in [
            (("%",3,43),("&",7,1)),   # 5..12 then 48..55
            (("%",3,42),("&",7,1)),   # 47 is inside
            (("&",3,64),("%",11,1)),  # includes 15
            (("&",3,64),("%",12,1)),  # includes 16
            (("&",72,1),("&",72,1)),  # individually safe but not together
            (("&",160,3),("&",9,1)),
            (("&",65,2),("%",5,2)),
            (("%",4,84),("%",3,32)),
            (("%",2,2032),("&",2063,1)),
        ]:
            left,x,p=term(*first,"r")
            right,y,q=term(*second,"c")
            # Deliberately independent, including if the two names
            # happen to have identical runtime values.
            offsets=[5+i+j for i in x for j in y]
            allowed=not any(16<=at<48 for at in offsets)
            base=src.replace("ROW",left).replace("COL",right)
            for store in [f"z[5+{left}+{right}]=9;",f"z[{left}+5+{right}]=9;",
                          f"z[5+({right}+{left})]=9;",f"row[{right}]=9;",
                          f"put(row,{right});","z[ix]=9;","store(z[5..],r,c);"]:
                with self.subTest(first=first,second=second,store=store):
                    code=base.replace("STORE",store)
                    row=self.verify(code,"duplicate-hash",allowed,"possible-overlap")
                    e=row["evidence"]
                    self.assertEqual(e["readBytes"],{"start":16,"end":48})
                    self.assertEqual(e["storeBounds"],{"start":5,"end":max(offsets)+1})
                    self.assertNotIn("storeStride",e)
                    self.assertNotIn("storeMask",e)
                    if allowed:
                        self.assertCountEqual(e["storeTerms"],[p,q])
                        self.assertEqual(row["fix"]["newText"],"a")
                        self.assertIn(store,edit(code.encode(),[row["fix"]]).decode())
                    else:
                        self.assertNotIn("storeTerms",e)

    def test_hash_store_tiled_barriers(self):
        base="""import std;
fn read(z:u8[:],peer:u8[:],r:i64,c:i64){
 let key:const u8[:]=z[16..48];let tile=z[(r&128)..];
 let a=hash(key);STORE let b=hash(key);print(a,b,z);
}
fn main(){var x:u8[8192]=[0;8192];var y:u8[8192]=[1;8192];read(x,y,0,1);}"""
        safe="z[43*(r%3)+(c&7)+5]=9;"
        for store in [
            "peer[43*(r%3)+(c&7)+5]=9;",    # formal pair
            "z[(r&2048)+(c&2048)]=9;",       # combined spread exceeds the budget
            "tile[(r&256)+(c&512)]=9;",      # three terms
            "z[(r&72)+(r&72)]=9;",           # equal operands can reach 16
            safe+"z[47]=9;", "z[16]=9;"+safe,
        ]:
            with self.subTest(store=store):
                e=self.verify(base.replace("STORE",store),"duplicate-hash",False)["evidence"]
                self.assertNotIn("storeTerms",e)
        two=self.verify(base.replace("STORE",safe+"z[15]=9;"),"duplicate-hash",True)
        self.assertEqual(two["evidence"]["disjointStores"],2)
        for key in ("storeBounds","storeTerms","storeStride","storeMask"):
            self.assertNotIn(key,two["evidence"])
        # Preserve evaluation and stop on unbounded or effectful expressions.
        for term in ("c", "(c%r)", "((c&7)*r)", "(side()&7)", "((c&7)-1)"):
            code="fn side()->i64{print(1);return 3;}"
            code=base.replace("fn read",code+"fn read").replace("STORE",safe.replace("(c&7)",term))
            with self.subTest(term=term):
                self.assertEqual(self.run_lint(code,0),[])

    def test_hash_projections_of_one_return_value(self):
        src="""import std;
fn take(data:const u8[:],lo:i64,hi:i64)->const u8[:]{return data[lo..hi];}
fn tail(data:const u8[:],lo:i64)->const u8[:]{return data[lo..];}
fn go(z:u8[:],peer:u8[:]){
 let h=SAVED;let x=LEFT;BEFORE
 let a=hash(x);STORE AFTER let b=hash(y);print(a,b,z);
}
fn main(){var x:u8[80]=[7;80];var y:u8[80]=[3;80];go(x,y);go(x,x);}"""
        for saved,left,second in [
            ("take(z,3,74)","h[5..37]","let y=h[5..37];"),
            ("take(z,3,74)","h[5..37]","let m=h[2..39];let y=m[3..35];"),
            ("take(z,3,40)","h[5..]","let y=x;"),
            ("take(z[1..],2,39)","h[5..]","let m=h[1..];let y=m[4..];"),
            ("tail(z,3)","h[5..37]","let m=h[1..37];let y=m[4..];"),
            ("tail(take(z,1,71),2)","h[5..37]","let m=h[1..];let y=m[4..36];"),
        ]:
            for late in (False,True):
                for at in (7,8,39,40):
                    with self.subTest(saved=saved,left=left,second=second,late=late,at=at):
                        code=(src.replace("SAVED",saved).replace("LEFT",left)
                              .replace("BEFORE","" if late else second).replace("AFTER",second if late else "")
                              .replace("STORE",f"z[{at}]=7;"))
                        row=self.verify(code,"duplicate-hash",at in (7,40),"overlapping-store")
                        e=row["evidence"]
                        self.assertEqual(e["readBytes"],{"start":8,"end":40})
                        self.assertEqual(e["storeBounds"],{"start":at,"end":at+1})
                        if "fix" in row:
                            self.assertEqual(e["minimum"],32)
                            self.assertEqual(row["fix"]["newText"],"a")
                            self.assertIn(second,edit(code.encode(),[row["fix"]]).decode())

    def test_hash_projections_require_same_checked_snapshot(self):
        src="""import std;
fn take(s:const u8[:],lo:i64,hi:i64)->const u8[:]{return s[lo..hi];}
fn touch(s:const u8[:])->const u8[:]{print(2);return s[3..74];}
fn go(z:u8[:],peer:u8[:],n:i64){
 let h=take(z,3,74);let x=h[5..37];SECOND
 let a=hash(x);STORE let b=hash(y);print(a,b,z);
}
fn main(){var x:u8[80]=[7;80];var y:u8[80]=[3;80];go(x,y,5);}"""
        normal=src.replace("SECOND","let y=h[5..37];")
        row=self.verify(normal.replace("STORE",""),"duplicate-hash",True)
        self.assertIn("one immutable returned slice",row["evidence"]["ownership"])
        self.verify(normal.replace("STORE","peer[7]=3;"),"duplicate-hash",False,"possible-overlap")
        self.verify(normal.replace("STORE","").replace("5..37","5..29"),
                    "duplicate-hash",False,"short-input")
        for code in [
            src.replace("SECOND",s) for s in (
                "let y=h[6..38];","let y=h[5..36];","let y=h[n..37];",
                "let y=h[5..];","var y=h[5..37];","let y=take(z,8,40);",
                "let m=take(z,3,74);let y=m[5..37];",
                "let m=take(peer,3,74);let y=m[5..37];",
                "let m=h[1..];let r=&m;let y=m[4..36];print(r.len);",
                "let y=h[5..37];let r=&x;print(r.len);",
            )
        ]+[
            normal.replace("take(z,3,74)","touch(z)"),
            normal.replace("take(z,3,74)","take(z,n,74)"),
            normal.replace("let h=","var h="),
            normal.replace("hash(","sum("),
            normal.replace("STORE","let another=take(z,3,74);"),
        ]:
            with self.subTest(code=code):
                self.assertEqual(self.run_lint(code.replace("STORE",""),0),[])

    def test_hash_of_a_returned_window(self):
        src = """import std;
fn take(z:const u8[:],lo:i64,hi:i64)->const u8[:]{return z[lo..hi];}
fn trim(z:const u8[:],lo:i64)->const u8[:]{return z[lo..];}
fn crop(z:const u8[:])->const u8[:]{let a=take(z,2,49);return take(a,3,36)[1..];}
fn last(z:const u8[:])->const u8[:]{return trim(take(z,3,43),7);}
fn first(z:const u8[:])->const u8[:]{return take(trim(z,5),2,38);}
fn write(z:u8[:])->u8[:]{return z[2..];}
fn put(z:u8[:],n:i64){z[n]=9;}
fn noise(z:const u8[:])->const u8[:]{print(z.len);return z[3..43];}
fn choice(a:const u8[:],b:const u8[:])->const u8[:]{return if a.len>0{a[3..43]}else{b[3..43]};}
fn go(z:u8[:],other:u8[:],n:i64){
 let x=VIEW;let w=write(z);
 let a=hash(x); STORE let b=hash(x);print(a,b,z);
}
fn main(){var a:u8[96]=[3;96];var b:u8[96]=[4;96];go(a,b,3);go(a,a,4);}"""
        for view,lo,hi in [
            ("take(z,6,31)",6,31),
            ("take(z[2..],4,29)",6,31),
            ("crop(z)",6,38),
            ("last(z)",10,43),
            ("first(z)",7,43),
            ("trim(take(z,3,43),7)",10,43),
            ("take(trim(z,5),2,38)",7,43),
        ]:
            for index in (lo-1,lo,hi-1,hi):
                for form in ("z[AT]=7;", "w[SUB]=7;", "put(z,AT);"):
                    with self.subTest(view=view, at=index, form=form):
                        store=form.replace("AT",str(index)).replace("SUB",str(index-2))
                        code=src.replace("VIEW",view).replace("STORE",store)
                        allow=not lo<=index<hi
                        row=self.verify(code,"duplicate-hash",allow,"overlapping-store")
                        e=row["evidence"]
                        if allow:
                            self.assertEqual(e["minimum"],hi-lo)
                            self.assertEqual(e["disjointStores"],1)
                            self.assertEqual(row["fix"]["newText"],"a")
                            self.assertIn(store,edit(code.encode(),[row["fix"]]).decode())
                        else:
                            self.assertEqual(e["readBytes"],{"start":lo,"end":hi})
                            self.assertEqual(e["storeBounds"],{"start":index,"end":index+1})
        for view,store,allow in [
            ("take(z,2,48)","",True), ("take(z,2,48)","z[0]=7;w[47]=9;",True),
            ("take(z,2,48)","z[0]=7;w[2]=9;",False),
            ("take(z,2,48)","other[5]=7;",False),
            ("take(z,2,48)","z[n]=7;",False),
            ("take(z,2,26)","z[0]=7;",False),
            ("take(z,2,26)","",False),
            ("take(z,2,2)","",False),
            ("trim(z,12)","z[1]=7;",False),
            ("take(z,n,48)","z[0]=7;",False),
            ("noise(z)","z[1]=7;",False),
            ("choice(z,other)","z[1]=7;",False),
        ]:
            with self.subTest(view=view,store=store):
                code=src.replace("VIEW",view).replace("STORE",store)
                rows=self.run_lint(code,int(allow))
                self.assertEqual(len(rows),int(allow))
                if allow:
                    self.assertEqual(rows[0]["evidence"]["minimum"],46)
                else:
                    self.assertEqual(self.run_lint(code,0,"--no-fixes"),[])
        for size in (24,25,26):
            with self.subTest(division=size):
                code=src.replace("VIEW",f"take(z,4,{4+size})").replace("STORE","z[3]=9;")
                code=code.replace("print(a,b,z);","print(a%257,b%239,z);")
                row=self.verify(code,"duplicate-hash",size>=25,"short-input")
                self.assertEqual(row["evidence"]["minimum"],size)
        # Re-evaluating the same helper does not identify a snapshot.
        other=src.replace("VIEW","take(z,2,40)").replace("STORE","let y=take(z,2,40);")
        self.assertEqual(self.run_lint(other.replace("b=hash(x)","b=hash(y)"),0),[])

    def test_intervening_stores(self):
        for label, store, allowed in [
            ("below", "z[1]=7;", 1), ("above", "z[27]=7;", 1),
            ("first", "z[2]=7;", 0), ("last", "z[26]=7;", 0),
            ("both", "z[1]=7;z[27]=9;", 2),
            ("hidden", "z[1]=7;z[5]=9;z[27]=9;", 0),
            ("slice", "w[26]=7;", 1), ("slice-overlap", "w[25]=7;", 0),
            ("parameter", "s[0]=7;", 0), ("local", "buf[1]=7;", 1),
            ("unknown", "z[n]=7;", 0), ("helper", "z[1]=change(z);", 0),
            ("from-back", "z[^1..][0]=7;", 0), ("compound", "z[7]+=1;", 0),
            ("rebind", "v=z[1..];v[4]=7;", 0),
            ("eight", "z[0]=1;"*7, 7), ("beyond-window", "z[0]=1;"*8, 0),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn change(z:u8[:])->u8 {z[3]=9;return 0;}
fn go(z:u8[:],s:u8[:],n:i64){
 var buf:u8[8]=[0;8];let x:const u8[:]=z[2..27];let w=z[1..];var v=z[..];
 let a=hash(x); STORE let b=hash(x);print(a,b,buf);
}
fn main(){var a:u8[40]=[0;40];var b:u8[40]=[1;40];go(a,b,6);}""".replace("STORE", store)
                rows = self.run_lint(source, int(bool(allowed)))
                self.assertEqual(self.run_lint(source, int(bool(allowed)), "--advice"), rows)
                if allowed:
                    row, = rows
                    self.assertEqual(row["rule"], "duplicate-hash")
                    self.assertEqual(row["evidence"]["disjointStores"], allowed)
                    self.assertEqual(row["fix"]["newText"], "a")
                    fixed = edit(source.encode(), [row["fix"]]).decode()
                    self.assertIn(store, fixed)
                    self.assertEqual(self.run_lint(fixed, 0), [])
                else:
                    self.assertEqual(rows, [])
                    if label in ("first", "last", "hidden", "slice-overlap", "parameter"):
                        why = "possible-overlap" if label == "parameter" else "overlapping-store"
                        self.verify(source, "duplicate-hash", False, why)
                    else:
                        self.assertEqual(self.run_lint(source, 0, "--explain-skipped"), [])

    def test_every_input_must_be_disjoint(self):
        for reverse in (False, True):
            for i in range(10):
                with self.subTest(index=i, reverse=reverse):
                    source = """import std;
fn go(z:u8[:]) {
 let x:const u8[:]=z[1..5];let y:const u8[:]=z[6..10];
 let a=compare(x,y);z[IDX]=9;let b=compare(ORDER);print(a,b);
}
fn main(){var a:u8[10]=[3;10];go(a);}""".replace("IDX", str(i)).replace("ORDER","y,x" if reverse else "x,y")
                    rule = "reverse-comparison" if reverse else "duplicate-comparison"
                    if 1 <= i < 5 or 6 <= i < 10:
                        row = self.verify(source, rule, False, "overlapping-store")
                        self.assertEqual(row["evidence"]["readBytes"]["start"], 1 if i < 5 else 6)
                    else:
                        self.verify(source, rule, True)

    def test_store_cost_thresholds(self):
        for call, lower in (("hash(x)", 25), ("sum(x)", 4), ("min(x)", 16),
                            ("max(x)", 16), ("position(x,q)", 4)):
            for width in (1, lower-1, lower, lower+1):
                with self.subTest(call=call, width=width):
                    source = """import std;
fn trial(z:u8[:],q:u8){
 let x:const u8[:]=z[..WIDTH];let a=CALL;z[29]=q;let b=CALL;print(a,b);
}
fn main(){var data:u8[32]=[1;32];trial(data,9);}""".replace("CALL",call).replace("WIDTH",str(width))
                    row, = self.run_lint(source, int(width>=lower), "--explain-skipped")
                    self.assertEqual(row["evidence"]["threshold"], lower)
                    expected = min(width,4) if call=="position(x,q)" else width
                    self.assertEqual(row["evidence"]["minimum"], expected)
                    if width < lower:
                        self.assertEqual(row["evidence"]["skipped"], "short-input")
                        self.assertNotIn("fix", row)
                        self.assertEqual(self.run_lint(source, 0), [])
                    else:
                        self.assertEqual(row["fix"]["newText"], "a")

    def test_byte_search_across_stores(self):
        for name in ("position", "contains"):
            for label, before, calls, keep in [
                ("miss", "", "check(a,2);", True),
                ("first", "", "check(a,1);", False),
                ("mix", "", "check(a,2);check(a,1);", False),
                ("index", "a[4]=2;", "check(a,2);", False),
                ("alias", "let alias=a[3..];alias[3]=2;", "check(a,2);", False),
                ("fourth", "a[7]=2;", "check(a,2);", False),
                ("fifth", "a[8]=2;", "check(a,2);", name=="contains"),
                ("last", "a[25]=2;", "check(a,2);", name=="contains"),
                ("after", "a[26]=2;", "check(a,2);", True),
                ("end-loop", "", "for i in 8{relay(a,2);a[25]=2;}", name=="contains"),
                ("outside-loop", "", "for i in 8{relay(a,2);a[26]=2;}", True),
                ("behind", "a[3]=2;", "check(a,2);", True),
                ("forward", "", "relay(a,2);", True),
                ("forward-hit", "", "relay(a,1);", False),
                ("back-edge", "", "for i in 8{check(a,2);a[6]=2;}", False),
                ("later", "", "check(a,2);a[6]=2;", True),
            ]:
                for gap in ("z[0]=q;", "put(z,q);"):
                    with self.subTest(method=name, case=label, gap=gap):
                        src = f"""import std;
fn put(b:u8[:],v:u8){{b[0]=v;}}
fn check(z:u8[:],q:u8){{
 let x:const u8[:]=z[4..26];
 let a={name}(x,q);{gap}let b={name}(x,q);
 print(a,b);
}}
fn relay(z:u8[:],q:u8){{check(z,q);}}
fn main(){{var a:u8[>..]=[];a.resize(64,1);{before}{calls}}}"""
                        rule = "duplicate-scan" if name=="position" else "duplicate-membership"
                        row = self.verify(src,rule,keep)
                        e = row["evidence"]
                        self.assertEqual((e["metric"],e["threshold"]),("initial nonmatching bytes",4))
                        self.assertEqual(e["disjointStores"],1)
                        if keep:
                            self.assertEqual(e["minimum"],4)
                        else:
                            self.assertNotIn("minimum",e)
                            if label in ("first","forward-hit"):
                                self.assertEqual(e["skipped"],"early-hit")
                            if label in ("back-edge","end-loop"):
                                self.assertTrue(e["backEdge"])
                            if label in ("fifth","last","end-loop"):
                                self.assertEqual(e["skipped"],"variable-scan")
                                self.assertEqual(e["readBytes"],{"start":4,"end":26})
                                addr = 8 if label=="fifth" else 25
                                self.assertEqual(e["storeBounds"],{"start":addr,"end":addr+1})

    def test_position_protects_the_hit_or_end(self):
        for hit, store, ok in [
            (None,3,True), (None,8,False), (None,25,False), (None,26,True),
            (8,7,False), (8,8,False), (8,9,True), (8,25,True),
            (22,22,False), (22,23,True),
            # Byte 23 is outside the 19-byte seed. Protect the whole input.
            (23,24,False), (23,26,True),
        ]:
            for site in ("before","loop","after"):
                with self.subTest(hit=hit,store=store,site=site):
                    values = [1]*32
                    if hit is not None:
                        values[hit]=2
                    write = f"write(buf[1..],{store-1});"
                    call = "probe(buf,2);"
                    action = {"before":write+call, "after":call+write,
                              "loop":"for it in 4{"+call+write+"}"}[site]
                    src = f"""import std;
fn write(s:u8[:],idx:i64){{s[idx]=3;}}
fn probe(z:u8[:],q:u8){{
 let x:const u8[:]=z[4..26];
 let a=position(x,q);z[1]=q;let b=position(x,q);
 print(a,b);
}}
fn main(){{var buf:u8[32]={values};{action}}}"""
                    keep = ok or site=="after"
                    row = self.verify(src,"duplicate-scan",keep,"variable-scan")
                    e = row["evidence"]
                    if keep:
                        self.assertIn("stable search bytes",e["ownership"])
                    else:
                        self.assertEqual(e["readBytes"],{"start":4,"end":26 if hit is None or hit>22 else hit+1})
                        self.assertEqual(bool(e.get("backEdge")),site=="loop")

    def test_extrema_across_calls(self):
        for name in ("min","max"):
            for size in (4,7,8,9,12,15,16,24):
                for update in ("", "put(z,q);", "put(z,q);put(z[1..],q);"):
                    with self.subTest(method=name, size=size, update=update):
                        src = f"""import std;
fn put(s:u8[:],v:u8){{s[0]=v;}}
fn run(z:u8[:],q:u8){{
 let x:const u8[:]=z[2..{size+2}];
 let a={name}(x);{update}let b={name}(x);
 print(a,b,z);
}}
fn main(){{var a:u8[32]=[2;32];run(a,1);}}"""
                        row = self.verify(src,"duplicate-reduction",size>=16,"short-input")
                        e = row["evidence"]
                        self.assertEqual(e["minimum"],size)
                        self.assertEqual(e["threshold"],16)
                        self.assertEqual(e.get("storeCalls",0),update.count("put"))

    def test_adjacent_extrema(self):
        for name in ("min","max","sum"):
            for extra, keep in [("", True), ("check(b);", False),
                                ("if false{check(b);}", True), ("check(a[2..]);", True),
                                ("if true{print(1);}else{check(b);}", True),
                                ("if true{check(b);}", False),
                                ("if a[0]==0{check(b);}", False),
                                ("check(a[3..]);", False)]:
                with self.subTest(method=name, extra=extra):
                    src = f"""import std;
fn check(s:const u8[:]){{let x={name}(s);let y={name}(s);print(x,y);}}
fn main(){{
    var a:u8[18]=[17;18];var b:u8[4]=[1;4];
    check(a);{extra}
    print(b[1]);
}}"""
                    self.verify(src,"duplicate-reduction",keep or name=="sum","short-input")


    def test_explicit_views_of_array_owners(self):
        for kind, before, during, after in [
            ("fixed", "fn main(){var a:u8[64]=[5;64];", "a", "}"),
            ("limited", "fn main(){var a:u8[..64]=[];a.resize(64,5);", "a", "}"),
            ("growable", "fn main(){var a:u8[>..]=[];a.resize(64,5);", "a", "}"),
            ("borrowed", "fn test(a:u8[>..]&){", "a",
             "}fn main(){var a:u8[>..]=[];a.resize(64,5);test(a);}"),
            ("field", "struct P{a:u8[64],q:u8[64]} fn test(p:P&){", "p.a",
             "}fn main(){var p=P{a:[5;64],q:[2;64]};test(p);}"),
        ]:
            for index in (2, 3, 32, 33):
                with self.subTest(owner=kind, byte=index):
                    body = f"""let view:const u8[:]={during}[1..33];
let x=view[2..];let m=hash(x);{during}[{index}]=7;let n=hash(x);print(m,n);"""
                    source = "import std;"+before+body+after
                    if index in (2,33):
                        row = self.verify(source, "duplicate-hash", True)
                        self.assertEqual(row["evidence"]["minimum"], 30)
                        self.assertEqual(row["evidence"]["disjointStores"], 1)
                    else:
                        self.verify(source, "duplicate-hash", False, "overlapping-store")

    def test_packed_field_limits(self):
        # The view and the store name the same owner. Seven fields is
        # the bound even if all the layout steps happen to be zero.
        for depth in (2, 6, 7, 8, 9):
            layout = "struct P1{a:u8[64]}\n"
            init = "P1{a:[3;64]}"
            for k in range(2, depth+1):
                layout += f"struct P{k}{{f:P{k-1}}}\n"
                init = f"P{k}{{f:{init}}}"
            base = "p." + "f."*(depth-1) + "a"
            with self.subTest(depth=depth):
                source = f"""import std;
{layout}fn run(p:P{depth}&){{let v:const u8[:]={base}[2..34];
let x=hash(v);{base}[1]=5;let y=hash(v);print(x,y);}}
fn main(){{var p={init};run(p);}}"""
                if depth <= 7:
                    self.verify(source, "duplicate-hash", True)
                else:
                    self.assertEqual(self.run_lint(source, 0), [])

        # Even two different paths at the same depth can be views
        # into the same allocation. Do not flatten a descriptor.
        for target in ("p.v.a", "p.w.a"):
            with self.subTest(target=target):
                source = f"""import std;
struct View{{a:u8[:]}}
struct Root{{v:View,w:View}}
fn run(p:Root&){{let x:const u8[:]=p.v.a[2..34];
let m=hash(x);{target}[5]=11;let n=hash(x);print(m,n);}}
fn main(){{var a:u8[64]=[3;64];var p=Root{{v:View{{a:a[..]}},w:View{{a:a[2..]}}}};run(p);}}"""
                self.assertEqual(self.run_lint(source, 0), [])

        for label, src, ok, reason in [
            ("miss", "a:[5;48],b:[9;48]", True, None),
            ("hit", "a:[9;48],b:[5;48]", False, "early-hit"),
            ("unknown", "a:[n;48],b:[5;48]", False, "early-hit"),
            ("swapped", "b:[9;48],a:[5;48]", True, None),
            ("swapped-hit", "b:[5;48],a:[9;48]", False, "early-hit"),
        ]:
            with self.subTest(init=label):
                source = f"""import std;
struct P{{a:u8[48],b:u8[48]}}
struct Frame{{p:P}}
fn probe(z:const u8[:],q:u8)->bool{{return position(z,q)==0;}}
fn run(n:u8){{var s=Frame{{p:P{{{src}}}}};print(probe(s.p.a[3..],9),n);}}
fn main(){{run(5);run(9);}}"""
                self.verify(source, "first-byte-test", ok, reason)

        for at, offer in [(0, True), (1, False), (2, False), (3, True)]:
            with self.subTest(page=at):
                source = f"""struct S{{x:u8[4096],y:u8[4096]}}
struct Outer{{tag:u8,a:S}}
fn word(z:const u8[:])->u16{{
    if z.len<2{{return 0;}}return z[0]+((z[1] as u16)<<8);
}}
fn main(){{
    var t=Outer{{tag:7,a:S{{x:[3;4096],y:[8;4096]}}}};
    t.a.y[{at}]=7;print(word(t.a.x[1..]));
}}"""
                row = self.verify(source, "wide-byte-load", offer, "page-offset")
                if not offer:
                    e = row["evidence"]
                    self.assertEqual(e["readBytes"], {"start": 1, "end": 3})
                    self.assertEqual(e["storeBounds"], {"start": 4096+at, "end": 4097+at})

    def test_packed_field_paths(self):
        # Both packets have the very same field symbols. The two tag
        # bytes also keep their payloads from starting at offset zero.
        layout = """struct Packet{tag:u8,a:u8[48],b:u8[48]}
struct Envelope{tag:u8,left:Packet,right:Packet}
struct State{env:Envelope}
"""
        pack = "Packet{tag:3,a:[5;48],b:[7;48]}"
        init = f"State{{env:Envelope{{tag:7,left:{pack},right:{pack}}}}}"
        a = "s.env.left.a"
        for label, store, ok, reason in [
            ("same", f"{a}[2]=1;", False, "overlapping-store"),
            ("last", f"{a}[33]=1;", False, "overlapping-store"),
            ("before", f"{a}[1]=1;", True, None),
            ("after", f"{a}[34]=1;", True, None),
            ("column", "s.env.left.b[2]=1;", True, None),
            ("row", "s.env.right.a[2]=1;", True, None),
            ("via-helper", "poke(s.env.right.a[..]);", True, None),
            ("offset-hit", f"poke({a}[1..]);", False, "overlapping-store"),
            ("offset-miss", f"poke({a}[33..]);", True, None),
            ("late", "s.env.right.a[3]=2;s.env.left.a[3]=2;", False, "overlapping-store"),
        ]:
            with self.subTest(case=label):
                source = f"""import std;
{layout}fn poke(z:u8[:]){{z[1]=7;}}
fn run(s:State&){{let x:const u8[:]={a}[2..34];let m=hash(x);
{store}let n=hash(x);print(m,n);}}
fn main(){{var p={init};run(p);print(p.env.left.a[3]);}}"""
                row = self.verify(source, "duplicate-hash", ok, reason)
                e = row["evidence"]
                if ok:
                    self.assertEqual(e["disjointStores"], 1)
                else:
                    # Relative to the outermost field. Each tag is one byte.
                    self.assertEqual(e["readBytes"], {"start": 4, "end": 36})
        for method in ("word", "prefix"):
            for label, store, why, right in [
                ("none", "", None, 5),
                ("first", f"{a}[2]=9;", "possible-overlap", 5),
                ("last", f"{a}[5]=9;", "possible-overlap", 5),
                ("edge", f"{a}[6]=9;", None, 5),
                ("sibling", "s.env.right.a[3]=9;", None, 9),
                ("before", "s.env.left.a[1]=9;", None, 9),
            ]:
                with self.subTest(case=label, method=method):
                    other = init.replace("right:" + pack, "right:" + pack.replace("a:[5;",f"a:[{right};"))
                    body, rule = (
                        ("if z.len<4{return 0;}return z[0]+((z[1] as u32)<<8)+((z[2] as u32)<<16)+((z[3] as u32)<<24);", "wide-byte-load")
                        if method == "word" else ("return position(z,q)==0;", "first-byte-test")
                    )
                    ty = "u32" if method == "word" else "bool"
                    formal, actual = ("", "") if method == "word" else (",q:u8", ",9")
                    source = f"""import std;
{layout}fn run(z:const u8[:]{formal})->{ty}{{{body}}}
fn main(){{var s={other};{store}print(run({a}[2..]{actual}));}}"""
                    self.verify(source, rule, why is None, why)

    def test_indirect_fields_are_not_byte_offsets(self):
        # Even different fields can store two views of the same memory.
        for key, definition, fields in [
            ("views", "struct P{a:u8[:],q:u8[:]}", "a:buf[..],q:buf[2..]"),
            ("other", "root struct P{a:u8[64]=[3;64],q:u8[64]=[3;64]}", ""),
            ("fresh", "struct P{a:u8[64],q:u8[64]}", "a:[3;64],q:[3;64]"),
        ]:
            for target in ("p.a", "p.q"):
                with self.subTest(key=key,target=target):
                    source = f"""import std;
{definition}
fn check(p:P&){{let x:const u8[:]=p.a[2..34];let m=hash(x);
{target}[5]=11;let n=hash(x);print(m,n);}}
fn main(){{var buf:u8[64]=[7;64];var p=P{{{fields}}};check(p);print(buf[0]);}}"""
                    if key == "fresh" and target == "p.q":
                        self.verify(source, "duplicate-hash", True)
                    else:
                        rows = self.run_lint(source, 0, "--explain-skipped")
                        if key == "views":
                            self.assertEqual(rows, [])
                        else:
                            why = "overlapping-store" if key == "fresh" else "possible-overlap"
                            self.verify(source,"duplicate-hash", False, why)

    def test_fixed_array_search_prefix(self):
        for label, init, prep, start, offer in [
            ("repeat", "[5;8]", "", 0, True),
            ("same", "[9;8]", "", 0, False),
            ("early", "[1,2,3,9,5,6,7,8]", "", 0, False),
            ("later", "[1,2,3,4,9,6,7,8]", "", 0, True),
            ("offset", "[1,2,3,4,9,6,7,8]", "", 1, False),
            ("skipped", "[9,1,2,3,4,9,7,8]", "", 1, True),
            ("prior", "[5;8]", "a[0]=9;", 0, False),
            ("other", "[5;8]", "a[4]=9;", 0, True),
            ("alias", "[5;8]", "let v=a[2..];v[0]=9;", 0, False),
            ("computed", "[1,2,3,4,5,6,7,n]", "", 0, False),
            ("short", "[5;8]", "", 5, False),
        ]:
            with self.subTest(case=label):
                source = f"""import std;
fn trial(s:const u8[:],q:u8)->bool{{return position(s,q)==0;}}
fn run(n:u8){{var a:u8[8]={init};{prep}print(trial(a[{start}..],9));}}
fn main(){{run(1);run(9);}}"""
                self.verify(source, "first-byte-test", offer)

    def test_slice_identity(self):
        for label, left, right, gap, ok in [
            ("full", "a[..]", "a", "", True),
            ("len", "a[0..a.len]", "a[..]", "", True),
            ("end", "a[3..]", "a[3..a.len]", "", True),
            ("nested-end", "v[1..]", "a[3..8]", "", True),
            ("nested", "v[1..5]", "a[3..7]", "", True),
            ("declaration", "v", "a[2..8]", "let w=a[2..8];", True),
            ("offset", "v[1..5]", "a[2..6]", "", False),
            ("extent", "v[1..5]", "a[3..8]", "", False),
            ("root", "v[..]", "b[2..8]", "", False),
            ("computed", "v[1..5]", "a[n..7]", "", False),
            ("other-length", "a[..b.len]", "a", "", False),
            ("from-end", "a[^4..]", "a[6..]", "", False),
            ("call", "v[1..5]", "a[3..7]", "print(n);", False),
            ("alias-write", "v[1..5]", "a[3..7]", "z[3]=9;", False),
            ("unknown-write", "v[1..5]", "a[3..7]", "change(z);", False),
        ]:
            src = """import std;
fn change(s:u8[:]){s[3]=8;}
fn probe(a:const u8[:],b:const u8[:],n:i64,z:u8[:]){
    let v=a[2..8];let x=LEFT;let y=RIGHT;
    let h=hash(x); GAP let k=hash(y);print(h,k);
}
fn main(){var buf:u8[>..]=[];buf.resize(10,1);probe(buf,buf,3,buf);}
""".replace("LEFT", left).replace("RIGHT", right).replace("GAP", gap)
            with self.subTest(case=label):
                if ok:
                    row = self.verify(src, "duplicate-hash", True)
                    self.assertEqual(row["evidence"]["ownership"], "identical checked byte ranges")
                    self.assertEqual(row["fix"]["newText"], "h")
                else:
                    if label in ("alias-write", "unknown-write"):
                        self.verify(src, "duplicate-hash", False, "possible-overlap")
                    else:
                        self.assertEqual(self.run_lint(src, 0, "--explain-skipped"), [])

    def test_prefix_candidates(self):
        for label, a, b, offer in [
            ("same", "abc", "abc", False),
            ("different", "aaaa", "bbbb", False),
            ("large-early", "a" * 2048, "a" * 16, False),
            ("offset-three", "aaabbbzzz", "bbb", False),
            ("offset-four", "aaaabbb", "bbb", True),
            ("all-miss", "aaaaaa", "bb", True),
            ("later-mismatch", "aaaaab", "ab", True),
            ("three-misses", "aaaab", "ab", False),
            ("short-fit", "abcde", "a", False),
            ("non-ascii", "🐣xy", "x", True),
        ]:
            for tag in ("==", "!="):
                with self.subTest(case=label, operator=tag):
                    program = ("import std;fn trial(s:const u8[:],t:const u8[:])->bool{"
                               f"return find(s,t){tag}0;}}"
                               f'fn main(){{print(trial("{a}","{b}"));}}')
                    row = self.verify(program, "prefix-test", offer, "early-hit")
                    self.assertEqual(row["evidence"]["threshold"], 4)
                    if offer:
                        self.assertEqual(row["evidence"]["minimum"], 4)
                        self.assertIn("five positions", row["message"])
                    self.verify(program.replace("(s,t)", "(s,/*no edit*/t)"),
                                "prefix-search", offer, "early-hit", True)

    def test_prefix_contents_and_stores(self):
        pre = """import std;
fn trial(a:const u8[:],b:const u8[:])->bool {return find(a,b)==0;}
fn pass(x:const u8[:],y:const u8[:])->bool {return trial(x,y);}
fn set(x:u8[:],i:i64){x[i]=98;}
fn main(){var s:u8[>..]=[];s.resize(12,97);var t:u8[>..]=[];t.resize(3,98);"""
        for label, body, offer, reason in [
            ("plain", "print(pass(s,t));", True, None),
            ("mixed", 'print(pass(s,t),pass("bbbbaaaaaaa",t));', False, "early-hit"),
            ("sibling", "let z=s[..];set(z,3);print(pass(s,t));", False, "possible-overlap"),
            ("outside", "let z=s[..];set(z,4);print(pass(s,t));", True, None),
            ("needle", "t[0]=97;print(pass(s,t));", False, "possible-overlap"),
            ("needle-later", "t[1]=97;print(pass(s,t));", True, None),
            ("loop", "for i in 12{print(pass(s,t));set(s,1);}", False, "possible-overlap"),
            ("next", "for i in 12{print(pass(s,t));set(s,4);}", True, None),
            ("view", "let v=s[2..];set(s,1);print(pass(v,t));", True, None),
            ("offset", "let v=s[2..];set(s,2);print(pass(v,t));", False, "possible-overlap"),
            ("after", "print(pass(s,t));t[0]=97;", True, None),
            ("fixed", "let a:u8[8]=[97;8];print(pass(a,t));", True, None),
            ("nul", r'print(pass("abcd\0ab","\0"));', True, None),
            ("nul-early", r'print(pass("ab\0cab","\0"));', False, "early-hit"),
        ]:
            with self.subTest(case=label):
                row = self.verify(pre + body + "}", "prefix-test", offer, reason)
                if reason == "possible-overlap":
                    self.assertIn("blocker", row["evidence"])

    def test_returned_storage_escapes(self):
        for tag, stmt, why in [
            ("distinct", "send(b,v,w);print(v.x);", ""),
            ("same-actual", "send(b,v,v);print(v.x);", None),
            ("same-borrow", "send(b,&v,&v);print(v.x);", None),
            ("alias", "let alias=&v;send(b,v,alias);print(v.x);", None),
            ("other-cell", "send(b,v,w);print(w.x);", "unused-result"),
            ("unknown-writer", "send(b,v,w);touch(v);print(v.x);", None),
            ("copy-from-other", "send(b,v,w);v=w;print(v.x);", None),
            ("unused-call", "send(b,v,w);if false{send(b,w,w);}print(v.x);", ""),
        ]:
            with self.subTest(case=tag):
                src = """import std;
struct Pair{x:i64,y:i64}
fn touch(p:Pair&){p.x=3;}
fn write(b:const u8[:],p:Pair&,o:Pair&,q:u8){
 let a=position(b,q);let c=position(b,q);
 p.x=a+c;o.x=42;
}
fn send(b:const u8[:],p:Pair&,o:Pair&){write(b,p,o,97);}
fn main(){
 let b="aaaaabaa";var v=Pair{1,2};var w=Pair{3,4};
 USE
}""".replace("USE",stmt)
                self.verify(src,"duplicate-scan",why=="",why)

    def test_returned_storage_demand(self):
        for kind, storage, create, set_at, other in [
            ("field","Pair","Pair{1,2}",".x",".y"),
            ("cell","i64[2]","[1,2]","[0]","[1]"),
        ]:
            for tag, use, why in [
                ("both", "send(b,v);relay(b,w);print(v.X,w.X);", ""),
                ("second", "send(b,v);send(b,w);print(w.X);", "unused-result"),
                ("first", "send(b,v);send(b,w);print(v.X);", "unused-result"),
                ("chain", "send(b,v);relay(b,w);print(v.X);", "unused-result"),
                ("ignored", "send(b,v);relay(b,w);print(v.X);let z=w.X;", "unused-result"),
                ("before", "send(b,v);print(w.X);relay(b,w);print(v.X);", "unused-result"),
                ("unrelated", "send(b,v);relay(b,w);print(v.X,w.Y);", "unused-result"),
                ("second-expensive", "send(b,v);relay(b,w);print(v.X,w.X%251);", "division-chain"),
                ("other-expensive", "send(b,v);relay(b,w);print(v.X,w.Y%251,w.X);", ""),
                ("dead", "send(b,v);if false{relay(b,w);}print(v.X);", ""),
                ("overwrite", "send(b,v);relay(b,w);w.X=1;print(v.X,w.X);", None),
                ("same", "send(b,v);send(b,v);print(v.X);", None),
            ]:
                for mode in ("word", "scan", "choice"):
                    with self.subTest(kind=kind,case=tag,mode=mode):
                        head = ""
                        rule = "wide-byte-load" if mode=="word" else "duplicate-scan"
                        if mode=="word":
                            head = ("fn word(b:const u8[:])->i64{if b.len<4{return 0;}"
                                    "return b[0]+(b[1] as i64)*256+(b[2] as i64)*65536+(b[3] as i64)*16777216;}")
                            body = "p.X=word(b);"
                        else:
                            body = "let a=position(b,q);let c=position(b,q);"
                            body += "p.X=a+c;" if mode=="scan" else "if a==0||c<0{p.X=5;}"
                        src = """import std;
struct Pair{x:i64,y:i64}
HEAD
fn write(b:const u8[:],p:TYPE&,q:u8){BODY}
fn send(b:const u8[:],p:TYPE&){write(b,p,97);}
fn relay(b:const u8[:],p:TYPE&){send(b,p);}
fn main(){
 let b="aaaaabaa";
 var v:TYPE=VALUE;
 var w:TYPE=VALUE;
 USE
}""".replace("HEAD",head).replace("TYPE",storage).replace("BODY",body)
                        src = src.replace("USE",use).replace("VALUE",create)
                        src = src.replace(".X",set_at).replace(".Y",other)
                        row = self.verify(src,rule,why=="",why)
                        if why=="unused-result":
                            point = row["evidence"]["blocker"]["range"]
                            self.assertIn(src[slice(*span(src.encode(),point))],("send","relay"))

    def test_scattered_loads(self):
        for size, ty in [(2,"u16"), (2,"u32"), (2,"u64"), (4,"u32"), (8,"u64")]:
            value = "b[0]" + "".join(f"+((b[{i}] as {ty})<<{8*i})" for i in range(1,size))
            head = (f"fn read(b:const u8[:])->{ty}{{if b.len<{size}{{return 0;}}return {value};}}"
                    f"fn hop(b:const u8[:],n:i64)->{ty}{{return read(b[n..]);}}")
            for label, expr, allowed in [
                ("constant", "read(data[131071..])", True),
                ("ordinary", "read(data[i..])", True),
                ("low", "read(data[(i*89)&255..])", True),
                ("edge", "read(data[(i*89)&4095..])", True),
                ("odd", "read(data[(i*89)%4096..])", True),
                ("large", "read(data[(i*89)&131071..])", False),
                ("off", "read(data[(i*89)%4097..])", False),
                ("let", "read(data[k..])", False),
                ("parameter", "hop(data,k)", False),
                ("parameter-small", "hop(data,k&7)", True),
                ("unpriced", "hop(data,i*89)", False),
                ("combined", "hop(data[(i&2047)..],k&2048)", True),
                ("accumulated", "hop(data[(i&2047)..],k&4095)", False),
                ("mixed", "read(data[i..])+read(data[k..])", False),
            ]:
                with self.subTest(case=label, size=size, result=ty):
                    src = head + """fn main(){
 var data:u8[>..]=[];data.resize(131085,13);
 var total=3;
 for i in 1024{
   let k=(i*89)&131071;
   total+=((EXPR)&255) as! i64;
 }
 print(total);
}""".replace("EXPR",expr)
                    keep = allowed or size>2
                    row = self.verify(src,"wide-byte-load",keep,"scattered-load")
                    if not keep:
                        self.assertIn("blocker",row["evidence"])

    def test_narrow_selection(self):
        for size, ty in [(2,"u16"), (2,"u32"), (2,"u64"), (4,"u32"), (8,"u64")]:
            value = "b[0]" + "".join(f"+((b[{i}] as {ty})<<{8*i})" for i in range(1,size))
            head = (f"fn word(b:const u8[:])->{ty}{{if b.len<{size}{{return 0;}}return {value};}}"
                    "struct Cell{value:i64,other:i64}"
                    "fn pick(ok:bool,n:i64)->i64{if ok{return n+17;}return n;}"
                    "fn read(data:const u8[:],n:i64)->i64{let v=word(data);")
            for label, body, marker in [
                ("plain", "return (v&255) as! i64;", ""),
                ("expr", "return if (v&1)==0{n}else{n+1};", "if"),
                ("field", "var p=Cell{n,3};if v==0{p.value=n+17;}return p.value%128;", "if"),
                ("cell", "var p:i64[2]=[n;2];if v==0{p[0]=n+17;}return p[0]%128;", "if"),
                ("return", "if v==0{return n+1;}return n;", "if"),
                ("helper", "return pick((v&7)==0,n);", "if"),
                ("short", "let ok=(v&1)==0&&n>0;return if ok{7}else{9};", "&&"),
                ("other", "if n==0{return 0;}return (v&7) as! i64;", ""),
            ]:
                with self.subTest(case=label, size=size, result=ty):
                    src = head + body + '}fn main(){print(read("abcdXYab",4));}'
                    keep = size>2 or not marker
                    row = self.verify(src,"wide-byte-load",keep,None if keep else "narrow-choice")
                    self.assertEqual(row["evidence"]["operations"],size)
                    if not keep:
                        pos = row["evidence"]["blocker"]["range"]
                        self.assertEqual(src[slice(*span(src.encode(),pos))],marker)

    def test_controlled_assignments(self):
        for label, pick, result, why in [
            ("store", "var v=n;if ok{v=n+7;}", "v%128", ""),
            ("divide", "var v=n;if ok{v=n+7;}", "v%251", "division-chain"),
            ("relay", "var v=n;if ok{v=n+7;}", "pass(v)%251", "division-chain"),
            ("unused", "var v=n;if ok{v=n+7;}", "n", "unused-result"),
            ("ignored", "if ok{let dead=n+7;}", "n", "unused-result"),
            ("both", "var v=n;if ok{v=n+7;}else{v=n+1;}", "v%128", ""),
            ("both-divide", "var v=n;if ok{v=n+7;}else{v=n+1;}", "v%251", "division-chain"),
            ("identical", "var v=n;if ok{v=7;}else{v=7;}", "v", "unused-result"),
            ("overwrite", "var v=n;if ok{v=n+7;}v=n;", "v", None),
            ("increment", "var v=n;if ok{v+=7;}", "v%128", ""),
            ("op", "var v=n;if ok{v%=251;}", "v", "division-chain"),
            ("op-after", "var v=n;if ok{v+=7;}v%=251;", "v", "division-chain"),
            ("field", "var r=R{n,0};if ok{r.a=n+7;}", "r.a%128", ""),
            ("field-divide", "var r=R{n,0};if ok{r.a=n+7;}", "r.a%251", "division-chain"),
            ("other-field", "var r=R{n,0};if ok{r.a=n+7;}", "r.b%251", "unused-result"),
            ("table", "var t:i64[2]=[n;2];if ok{t[0]=n+7;}", "t[0]%128", ""),
            ("table-divide", "var t:i64[2]=[n;2];if ok{t[0]=n+7;}", "t[0]%251", "division-chain"),
            ("other-cell", "var t:i64[2]=[n;2];if ok{t[0]=n+7;}", "t[1]%251", None),
            ("return", "if ok{return n+7;}", "n", ""),
            ("helper", "", "select(ok,n)%251", "division-chain"),
            ("return-same", "if ok{return n;}", "n", "unused-result"),
            ("print", "if ok{print(n);}", "n", ""),
            ("opaque", "if ok{work(n);}", "n", None),
        ]:
            for word in (False,True):
                with self.subTest(case=label, word=word):
                    queries = ("let ok=(word(s)&1)==0;" if word else
                               "let a=contains(s,q);let b=contains(s,q);let ok=a||b;")
                    rule = "wide-byte-load" if word else "duplicate-membership"
                    head = """import std;
struct R{a:i64,b:i64}
fn work(n:i64){print(n);}
fn select(ok:bool,n:i64)->i64 {if ok{return n+7;}return n;}
fn pass(x:i64)->i64{return x;}
"""
                    if word:
                        head += ("fn word(b:const u8[:])->u32{if b.len<4{return 0;}"
                                 "return b[0]+((b[1] as u32)<<8)+((b[2] as u32)<<16)"
                                 "+((b[3] as u32)<<24);}")
                    src = (head + "fn run(s:const u8[:],q:u8,n:i64)->i64{"+queries
                           +pick+"return "+result+";}"
                           'fn main(){print(run("zzzzabcd",97,31));}')
                    row = self.verify(src,rule,why=="",why)
                    if why=="division-chain":
                        where = row["evidence"]["blocker"]["range"]
                        self.assertIn(src[slice(*span(src.encode(),where))],("%","%="))

    def test_adjacent_position_in_loops(self):
        for before,key,after,ok,interval in (
            ("","1","",True,None),
            ("","2","",True,None),
            ("x[1]=0;","1","",True,None),
            ("x[2]=0;","1","",False,(2,7)),
            ("x[6]=0;","1","",False,(2,7)),
            ("x[7]=0;","1","",True,None),
            ("x[9]=0;","2","",False,(2,10)),
            ("x[10]=0;","2","",True,None),
            ("","1","x[6]=0;",False,(2,7)),
            ("","1","x[7]=0;",True,None),
            ("","2","x[9]=0;",False,(2,10)),
            ("","2","x[10]=0;",True,None),
            ("","1","put(x[1..]);",False,(2,7)),
            ("","1","put(x[2..]);",True,None),
            ("","1","put(z[1..]);",True,None),
            ("","1","if false{put(x[1..]);}",True,None),
            ("let c:u8=1;","c","",True,None),
            ("var c:u8=1;","c","",False,None),
            ("","(i%2) as! u8","",False,None),
            ("","x[11]","",False,None),
            ("x[9]=(i%2) as! u8;","((i+1)%2) as! u8","",False,None),
        ):
            with self.subTest(before=before,key=key,after=after):
                src=f"""import std;
fn put(x:u8[:]){{x[5]=0;}}
fn run(s:const u8[:],q:u8)->i64{{
    let a=position(s,q);let b=position(s,q);
    return a+b*3;
}}
fn via(q:u8,s:const u8[:])->i64{{return run(s,q);}}
fn main(){{
    var x:u8[12]=[9,0,0,0,0,0,1,0,0,0,0,0];var z:u8[12]=[0;12];
    var total=3;
    for i in 32{{{before}total+=via({key},x[2..10]);{after}}}
    print(total);
}}"""
                row=self.verify(src,"duplicate-scan",ok,"variable-scan")
                e=row["evidence"]
                if ok:
                    self.assertIn("fixed target",e["ownership"])
                    self.assertEqual((e["minimum"],e["threshold"]),(4,4))
                    self.assertEqual(e["checkedPaths"],1)
                    self.assertEqual(row["fix"]["newText"],"a")
                elif interval:
                    self.assertEqual(e["readBytes"],dict(start=interval[0],end=interval[1]))
                    if after:
                        self.assertTrue(e["backEdge"])

    def test_position_pairs_are_per_call(self):
        for calls,ok in (
            ("total+=via(x,k);",True),
            ("for i in 8{total+=via(x,k);}",False),
            ("total+=via(x,k);for i in 8{total+=via(x,2);}",True),
            ("for i in 8{total+=via(x,1);total+=via(z,2);}",True),
            ("for i in 8{total+=via(x,1);total+=via(z,k);}",False),
            ("for i in 8{total+=via(x,1);if false{total+=via(z,k);}}",True),
            ("for i in 8{total+=via(x,1);total+=via(z,2);z[4]=0;}",False),
            ("for i in 8{total+=via(x,1);total+=via(z,2);z[5]=0;}",True),
            ("for i in 8{total+=via(x[..0],1);}",False),
            ("for i in 8{total+=via(x,1);}if false{total+=unused(k);}",True),
            ("for i in 8{total+=via(x,1);}total+=unused(k);",False),
        ):
            with self.subTest(calls=calls):
                dead=('fn unused(k:u8)->i64{var n=0;for i in 8{n+=via("xyz",k);}return n;}'
                      if "unused" in calls else "")
                src=f"""import std;
{dead}
fn read(q:u8,s:const u8[:])->i64{{
    let a=position(s,q);let b=position(s,q);
    return a+b*3;
}}
fn via(s:const u8[:],q:u8)->i64{{let saved=q;return read(saved,s);}}
fn main(){{
    var x:u8[6]=[0;6];var z:u8[8]=[0,0,0,0,2,0,0,0];
    var k:u8=1;var total=3;{calls}print(total);
}}"""
                row=self.verify(src,"duplicate-scan",ok,"variable-scan")
                if not ok:
                    continue
                if "for" in calls:
                    self.assertEqual(row["evidence"]["checkedPaths"],calls.count("total+=")-int("false" in calls))
                else:
                    self.assertNotIn("checkedPaths",row["evidence"])

    def test_adjacent_position_early_and_mixed(self):
        for size in (1,3,4,5,16,127,128,255):
            for hit in (-1,0,1,3,4,8):
                if hit>=size:
                    continue
                values=["0"]*size
                if hit>=0:
                    values[hit]="2"
                for dual in (False,True):
                    with self.subTest(size=size,hit=hit,dual=dual):
                        extra="total+=read(x,1);" if dual else ""
                        src=f"""import std;
fn read(s:const u8[:],q:u8)->i64{{
    let a=position(s,q);let b=position(s,q);
    return a+b*3;
}}
fn main(){{
    var x:u8[{size}]=[{",".join(values)}];
    var total=3;
    for it in 32{{{extra}total+=read(x,2);}}
    print(total);
}}"""
                        ok=size>=4 and (hit<0 or hit>=4)
                        row=self.verify(src,"duplicate-scan",ok,"early-hit")
                        self.assertEqual(row["evidence"]["threshold"],4)
                        if ok:
                            self.assertEqual(row["evidence"]["checkedPaths"],1+int(dual))

    def test_duplicate_slice_caller_pairs(self):
        for op in ("starts_with","ends_with","find","rfind"):
            search=op in ("find","rfind")
            rule="duplicate-scan" if search else "duplicate-boundary"
            calc="a+b*3" if search else "(if a{1}else{0})+(if b{3}else{0})"
            constant="" if search else "repeated-input"
            for calls,reason,stats in (
                ('for i in 32{total+=relay("x","xyz");total+=relay(y,x);}',constant,(2,1,4)),
                ('for i in 32{total+=relay("a",x);total+=relay(y,x);}',"",(2,1,4)),
                ('total+=relay("","xyz");for i in 32{total+=relay(y,x);}',"",(2,None,None)),
                ('total+=relay("x","xyz");',"",None),
                ('for i in 32{total+=relay("x","xyz");}',constant,(1,1,1)),
                ('for i in 32{total+=relay(y,x);}',"",(1,4,4)),
                ('for i in 32{total+=relay(y,"xyz");}',"needle-size",None),
                ('for i in 32{total+=relay(x,y);}',"needle-size",None),
                ('for i in 32{total+=relay("",x);}',"needle-size",None),
                ('for i in 32{total+=relay("x",x);}',"",(1,1,1)),
                ('for i in 32{total+=relay(y,"abcdefgh");}',"",(1,4,4)),
                ('total+=relay("x","xyz");for i in 32{total+=relay(y,x);}',"",(2,1,4)),
                ('total+=relay(y,x);for i in 32{total+=relay("x","xyz");}',constant,(2,1,4)),
                ('for i in 32{total+=relay(y,x);if false{total+=relay("x","xyz");}}',"",(1,4,4)),
                ('for i in 32{total+=fixed();}',constant,(1,1,1)),
                ('total+=nested("x","xyz");',constant,(1,1,1)),
                ('total+=nested(y,x);',"",(1,4,4)),
            ):
                with self.subTest(op=op,calls=calls):
                    # Only include the helpers in use. Uncalled functions can
                    # themselves have unknown callers.
                    extra=""
                    if "fixed" in calls:
                        extra='fn fixed()->i64{return relay("x","xyz");}'
                    if "nested" in calls:
                        extra=('fn nested(t:const u8[:],s:const u8[:])->i64{'
                               'var n=0;for i in 32{n+=relay(t,s);}return n;}')
                    src=f"""import std;
fn pair(s:const u8[:],t:const u8[:])->i64{{
    let a={op}(s,t);let b={op}(s,t);
    return {calc};
}}
fn relay(t:const u8[:],s:const u8[:])->i64{{return pair(s,t);}}
{extra}
fn main(){{
    var x:u8[>..]=[];x.resize(8,97);var y:u8[>..]=[];y.resize(4,97);
    var total=3;{calls}print(total);
}}"""
                    row=self.verify(src,rule,not reason,reason)
                    if reason:
                        block=row["evidence"]["blocker"]["range"]
                        self.assertEqual(src[slice(*span(src.encode(),block))],"for")
                    elif stats:
                        e=row["evidence"]
                        self.assertEqual((e["checkedPaths"],e.get("needleBytesMin"),
                                          e.get("needleBytesMax")),stats)
                    else:
                        self.assertNotIn("checkedPaths",row["evidence"])

    def test_duplicate_search_zero_and_short_caller_counts(self):
        for op in ("find","rfind"):
            for calls,allow in (
                ('go("",0);',True),
                ('go("",1);',True),
                ('go("",2);',False),
                ('go("",0);go("a",12);',True),
                ('go("a",12);go("",1);',True),
                ('go("",2);go("a",12);',False),
                ('go("abcd",8);',False),
                ('for i in 8{go("",1);}',False),
                ('go("",n);',False),
                ('go("",n+1);',False),
            ):
                with self.subTest(op=op,calls=calls):
                    src=f"""import std;
fn pair(s:const u8[:],n:i64,t:const u8[:]){{
    for i in n{{
        let a={op}(s,t);let b={op}(s,t);print(a,b);
    }}
}}
fn pass(t:const u8[:],s:const u8[:],n:i64){{pair(s,n,t);}}
fn go(t:const u8[:],n:i64){{pass(t,"abc",n);}}
fn main(){{var n=2;{calls}}}"""
                    self.verify(src,"duplicate-scan",allow,"needle-size")

    def test_controlled_return(self):
        for use, reason in [
            ("print(read(b,3));", ""),
            ("print(read(b,3)%128);", ""),
            ("print(read(b,3)%251);", "division-chain"),
            ("print(read(b,3));print(read(b,5)%251);", "division-chain"),
            ("print(read(b,3));let dead=read(b,5);", "unused-result"),
        ]:
            with self.subTest(use=use):
                src = """import std;
fn read(s:const u8[:],q:u8)->i64{
 let a=contains(s,q);let b=contains(s,q);
 if a||b {return 31;}
 return 19;
}
fn main(){let b:const u8[:]="abcd";USE}""".replace("USE",use)
                self.verify(src,"duplicate-membership",not reason,reason)

    def test_query_division_consumers(self):
        for rule, first, second, numeric in [
            ("duplicate-membership", "contains(s,q)", "contains(s,q)", ""),
            ("duplicate-boundary", "starts_with(s,t)", "starts_with(s,t)", ""),
            ("reuse-prefix-test", "starts_with(s,t)", "find(s,t)==0", ""),
            ("reuse-search-hit", "rfind(s,t)>=0", "find(s,t)>=0", ""),
            ("reuse-byte-test", "contains(s,q)", "position(s,q)<0", ""),
            ("reuse-membership", "position(s,q)", "contains(s,q)", "a"),
            ("reuse-prefix", "find(s,t)", "starts_with(s,t)", "a"),
            ("reuse-suffix", "rfind(s,t)", "ends_with(s,t)", "a"),
            ("duplicate-comparison", "compare(s,t)", "compare(s,t)", "ab"),
            ("reverse-comparison", "compare(s,t)", "compare(t,s)", "ab"),
            ("duplicate-scan", "find(s,t)", "find(s,t)", "ab"),
            ("duplicate-reduction", "min(s)", "min(s)", "ab"),
        ]:
            for tag, use, take in [
                ("both", "print(A%257,B%241);", False),
                ("first", "print(through(A),B);", False),
                ("second", "print(A,through(B));", False),
                ("mask", "print(A%256,B%256);", True),
                ("unrelated", "print(A,B,through(19));", True),
            ]:
                with self.subTest(rule=rule, use=tag):
                    for key in ("a","b"):
                        value = (f"({key} as i64)" if rule=="duplicate-reduction" else key)
                        if key not in numeric:
                            value = f"(if {key}{{127}}else{{105}})"
                        use = use.replace(key.upper(), value)
                    source = ("import std;fn through(v:i64)->i64{return v%257;}"
                              "fn run(s:const u8[:],t:const u8[:],q:u8){"
                              f"let a={first};let b={second};{use}"
                              '}fn main(){run("zzzzabcd","zzzzabcd",97);}')
                    if rule == "duplicate-reduction":
                        source = source.replace("zzzzabcd","zzzzabcdzzzzabcd")
                    row = self.verify(source, rule, take, "division-chain")
                    if not take:
                        self.assertIn("blocker", row["evidence"])

    def test_cost_after_alias_proof(self):
        pre = """import std;
fn trial(a:u8[:],q:u8){
    let x:const u8[:]=a[..8];
    let b=contains(x,q);a[SLOT]=123;let c=contains(x,q);
    print((if b{13}else{17})%DIV,c);
}
fn main(){var v:u8[12]=[97;12];trial(v,NEEDLE);}"""
        for slot, mod, needle, why in [
            (8, 257, 98, "division-chain"),
            (8, 256, 98, None),
            (7, 257, 98, "overlapping-store"),
            (8, 256, 97, "early-hit"),
        ]:
            with self.subTest(slot=slot, mod=mod, needle=needle):
                src = pre.replace("SLOT", str(slot)).replace("DIV", str(mod))
                self.verify(src.replace("NEEDLE", str(needle)),
                            "duplicate-membership", why is None, why)

    def test_hash_division_cost(self):
        for label, body, allowed in [
            ("output", "print(a,b);", True),
            ("mask", "print(a%256,b/16);", True),
            ("one", "print(a%257,b);", False),
            ("two", "print(a%257,b%257);", False),
            ("second", "print(a,b%257);", False),
            ("alias", "let z=b;print(a,z/3);", False),
            ("relay", "print(a,consume(b));", False),
            ("also-dropped", "drop(a);print(a,b);", True),
            ("also-dropped-before", "drop(a);print(consume(a),b);", False),
            ("also-dropped-after", "print(a,consume(b));drop(b);", False),
            ("return", "print(a,pass(b)%257);", False),
            ("condition", "if a==b{print(1);}", True),
        ]:
            for width in (1, 3, 24, 25):
                with self.subTest(case=label, width=width):
                    source = """import std;
fn consume(v:u64)->u64{return v%257;}
fn drop(v:u64){}
fn pass(v:u64)->u64{return v;}
fn run(s:const u8[:]){let a=hash(s);let b=hash(s);BODY}
fn main(){run("TEXT");}""".replace("BODY", body).replace("TEXT", "a" * width)
                    keep = allowed or width >= 25
                    row = self.verify(source, "duplicate-hash", keep, "division-chain")
                    if not keep:
                        self.assertEqual(row["evidence"]["threshold"], 25)
                        self.assertEqual(row["evidence"]["minimum"], width)
                        self.assertIn("blocker", row["evidence"])
        mixed = """import std;
fn run(s:const u8[:]){let a=hash(s);let b=hash(s);print(a%257,b%257);}
fn main(){run("a");run("abcdefghijklmnopqrstuvwxyz");}"""
        self.verify(mixed, "duplicate-hash", False, "division-chain")

    def test_plausible_scans(self):
        for label, calls, ok in [
            ("fit", 'relay("xxxxab","ab");relay("000012345678","12345678");', True),
            ("bad-path", 'relay("xxxxab","ab");relay("1","1234");', False),
            ("empty", 'relay("data","");', False),
            ("longer", 'relay("data","items");', False),
            ("oversize", 'relay("12345678901234567","12345678901234567");', False),
            ("one", 'relay("longa","a");', True),
        ]:
            program = """import std;
fn query(s:const u8[:],t:const u8[:])->bool{return find(s,t)==0;}
fn relay(a:const u8[:],b:const u8[:]){print(query(a,b));}
fn main(){""" + calls + "}"
            with self.subTest(case=label):
                row = self.verify(program, "prefix-test", ok, "needle-size")
                if label == "fit":
                    self.assertEqual(row["evidence"]["checkedPaths"], 2)
                    self.assertEqual(row["evidence"]["needleBytesMin"], 2)
                    self.assertEqual(row["evidence"]["needleBytesMax"], 8)
                    self.assertEqual(row["evidence"]["minimum"], 4)

    def test_only_live_read_chains_count(self):
        for label, body, offer in [
            ("unused", "return if b {1}else{0};", False),
            ("direct", "return if a&&b {1}else{0};", True),
            ("alias", "let c=a;return if b {1}else{0};", False),
            ("alias2", "let c=a;let d=c;return if b {1}else{0};", False),
            ("alias-used", "let c=a;let d=c;return if b&&d {1}else{0};", True),
            ("expr", "let c=!a;return if b {1}else{0};", False),
            ("expr-used", "let c=!a;return if b||c {1}else{0};", True),
            ("expr-unused", "let c=a||false;return if b {1}else{0};", False),
            ("transitive", "let c=!a;let d=!c;return if d&&b {1}else{0};", True),
            ("tail-live", "return if b {if a {1}else{0}}else{0};", True),
            ("tail-dead", "let c=if b {a}else{false};return if b {1}else{0};", False),
            ("mutable", "var c=a;c=true;return if b&&c {1}else{0};", False),
            ("dead-arm", "if false {print(a);}return if b {1}else{0};", False),
            ("dead-right", "if false&&a {print(0);}return if b {1}else{0};", False),
            ("dead-loop", "for j in 0 {print(a);}return if b {1}else{0};", False),
            ("dead-while", "while false {print(a);}return if b {1}else{0};", False),
            ("dead-test", "if true {} else if a {print(42);}return if b {1}else{0};", False),
            ("return-before", "return if b {1}else{0};print(a);", False),
            ("earlier", "let c=a;print(c);return if b {1}else{0};", True),
            ("shadow", "let c=a;let d=c;return if b {let d=true;if d {1}else{0}}else{0};", False),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn trial(s:const u8[:],q:u8)->i64 {let a=position(s,q)>=0;let b=contains(s,q);BODY}
fn main(){print(trial("abcd",122));}""".replace("BODY", body)
                self.verify(source, "reuse-byte-test", offer, "unused-result")

    def test_head_search_result_demand(self):
        for rule, typed, search, arg in [
            ("prefix-test", "const u8[:]", "find(s,t)==0", '"ab"'),
            ("first-byte-test", "u8", "position(s,t)!=0", "122"),
        ]:
            for label, probe, main, offer in [
                ("kept", "let h=TEST;return !h;", "print(CALL);", True),
                ("local", "let h=TEST;return true;", "print(CALL);", False),
                ("copy", "let h=TEST;let other=!h;return false;", "print(CALL);", False),
                ("discarded", "return TEST;", "let v=CALL;print(1);", False),
                ("forward", "return TEST;", "print(pass(CALL));", True),
                ("other-call", "return TEST;", "let v=pass(CALL);print(pass(false));", False),
                ("unused-arg", "return TEST;", "print(ignore(CALL));", False),
                ("mixed-hot", "return TEST;", "print(CALL);for j in 128{let v=CALL;}", False),
                ("mixed-first", "return TEST;", "let v=CALL;print(CALL);", False),
                ("mixed-relay", "return TEST;", "print(pass(CALL));let v=pass(CALL);", False),
                ("both-live", "return TEST;", "print(CALL);print(pass(CALL));", True),
                ("two-level", "return TEST;", "print(pass(CALL));let v=if pass(CALL){1}else{0};", False),
                ("branch-empty", "if TEST{}return true;", "print(CALL);", False),
                ("branch-effect", "if TEST{print(1);}return true;", "print(CALL);", True),
                ("arm-dead", "let h=TEST;let k=if h{1}else{2};return true;", "print(CALL);", False),
                ("arm-live", "let h=TEST;let k=if h{1}else{2};return k==2;", "print(CALL);", True),
                ("arm-return", "let h=TEST;return if h{true}else{false};", "let v=CALL;", False),
                ("dead-call", "return TEST;", "print(CALL);if false{let v=CALL;}", True),
                ("empty-if-call", "return TEST;", "if CALL{}", False),
                ("condition", "if TEST{return true;}return false;", "print(CALL);", True),
            ]:
                with self.subTest(rule=rule, case=label):
                    source = ("import std;fn pass(b:bool)->bool{return b;}fn ignore(b:bool)->bool{return true;}"
                              f"fn probe(s:const u8[:],t:{typed})->bool{{{probe}}}"
                              f"fn main(){{{main}}}").replace("TEST", search).replace("CALL", f'probe("wwwwabcd",{arg})')
                    self.verify(source, rule, offer, "unused-result")
                    if "if TEST" not in probe:
                        # Keep a comment in the expression to force the advisory path.
                        alt = source.replace("(s,t)", "(s,/*keep*/t)")
                        self.verify(alt, rule.replace("-test", "-search"), offer, "unused-result", True)

    def test_invariant_needs_observed_accumulator(self):
        for rule, label, action in [
            ("invariant-value", "loop-scan", "n+=position(s,q);"),
            ("invariant-guard", "loop-membership", "if contains(s,q){n+=i;}"),
        ]:
            for tag, use, take in [
                ("print", "print(n);", True), ("copy", "let v=n;print(v);", True),
                ("dead", "print(0);", False), ("dead-copy", "let v=n;print(0);", False),
                ("overwritten", "n=9;print(n);", False),
                ("unrelated", "let k=pass(n);print(pass(12));", False),
                ("forward", "print(pass(n));", True),
            ]:
                for count in (8, 3):
                    with self.subTest(rule=rule, case=tag, count=count):
                        source = ("import std;fn pass(v:i64)->i64{return v;}"
                                  "fn work(s:const u8[:],q:u8){var n=0;"
                                  f"for i in {count}{{{action}}}{use}}}"
                                  'fn main(){work("abcd",122);}')
                        self.verify(source, rule if count == 8 else label, take, "unused-result", count == 3)

    def test_discarded_caller_location(self):
        module = self.path.with_name("probe.goose")
        module.write_text('import std;fn head(s:const u8[:],t:const u8[:])->bool{return find(s,t)==0;}')
        prefix = "    /* π 🪿 */ let discarded="
        source = ('import probe;\r\nfn main(){\r\n    print(head("abc","a"));\r\n'
                  + prefix + 'head("abc","a");\r\n}\r\n')
        row = self.verify(source, "prefix-test", False, "unused-result")
        self.assertEqual(row["path"], str(module))
        col = len(prefix.encode())
        self.assertEqual(row["evidence"]["blocker"], {
            "path": str(self.path),
            "range": {"start":{"line":3,"character":col}, "end":{"line":3,"character":col+4}},
        })
        status, text, err = lint("--performance-only", "--sarif", "--explain-skipped", self.path)
        self.assertEqual((status, err), (0, ""))
        blocker = json.loads(text)["runs"][0]["results"][0]["relatedLocations"][1]
        self.assertEqual(blocker["message"]["text"], "unused-result")
        where = blocker["physicalLocation"]
        self.assertEqual(where["artifactLocation"]["uri"], self.path.as_uri())
        self.assertEqual(where["region"]["startColumn"], 1 + len(prefix.encode("utf-16-le"))//2)

    def test_return_and_argument_demand(self):
        # The same helper is called multiple times. A use of the
        # result at one site must not keep an unrelated argument alive.
        for label, body, offer in [
            ("drop", "drop(a);print(b);", False),
            ("forward-drop", "forward(a);print(b);", False),
            ("unused-arg", "print(left(a,b));", False),
            ("read-args", "print(left(a,b),left(b,a));", True),
            ("used", "print(copy_value(a),copy_value(b));", True),
            ("discard", "let x=copy_value(a);print(copy_value(b));", False),
            ("later", "let x=copy_value(a);print(copy_value(b),x);", True),
            ("inner-discard", "discard_copy(a);print(b);", False),
            ("overwrite", "var v:u64=0;v=a;v=b;print(v);", False),
            ("read-store", "var v:u64=0;v=a;print(v,b);", True),
            ("compound", "var v:u64=0;v+=a;v+=b;print(v);", True),
            ("store-dead", "var v:u64=0;v+=a;print(b);", False),
            ("store-before", "var v:u64=0;print(v,b);v+=a;", False),
            ("never", "if false{print(a);}print(b);", False),
            ("loop-total", "var v:u64=0;for i in 2{v+=a;}print(v,b);", True),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn left(a:u64,b:u64)->u64{return a;}
fn drop(q:u64){}
fn forward(v:u64){drop(v);}
fn copy_value(x:u64)->u64{return x;}
fn discard_copy(x:u64){let z=copy_value(x);}
fn trial(s:const u8[:]){let a=hash(s);let b=hash(s);BODY}
fn main(){trial("abcdefgh");}""".replace("BODY", body)
                self.verify(source, "duplicate-hash", offer, "unused-result")
        for caller, offer in [
            ('print(run("abc"));', True),
            ('let t=run("abc");', False),
            ('let t=run("abc");let v=t;print("unused");', False),
            ('let t=run("abc");let v=t;print(v);', True),
            ('let t=run("abc");if false {print(run("def"));}', False),
        ]:
            with self.subTest(caller=caller):
                source = """import std;
fn run(s:const u8[:])->u64{let a=hash(s);let b=hash(s);return a^b;}
fn main(){BODY}""".replace("BODY", caller)
                self.verify(source, "duplicate-hash", offer, "unused-result")

    def test_query_result_uses(self):
        for rule, body in [
            ("reuse-byte-test", "let a=position(s,q)>=0;let b=contains(s,q);"),
            ("reuse-prefix-test", "let a=starts_with(s,t);let b=find(s,t)==0;"),
            ("duplicate-hash", "let a=hash(s);let b=hash(s);"),
        ]:
            for uses in ("q", "a", "b", "a,b"):
                with self.subTest(rule=rule, uses=uses):
                    source = """import std;
fn run(s:const u8[:],t:const u8[:],q:u8){BODY print(USES);}
fn main(){run("zzzzy","z",97);}""".replace("BODY", body).replace("USES", uses)
                    rows = self.run_lint(source, int(uses=="a,b"), "--explain-skipped")
                    row, = [r for r in rows if r["rule"] == rule]
                    if uses == "a,b":
                        self.assertIn("fix", row)
                    else:
                        self.assertEqual(row["evidence"]["skipped"], "unused-result")
                        self.assertNotIn("fix", row)
                        self.assertEqual(self.run_lint(source, 0), [])

    def test_materialized_source_does_not_alias_append_target(self):
        for rule, action in [
            ("append-copy", "out.append(copy(s));"),
            ("append-filter", "out.append(filter(s){it>0});"),
            ("append-map", "out.append(map(s){it^1});"),
            ("append-concat", "out.append(concat(s,t));"),
            ("append-concat", "let join=concat(s,t);out.append(join);"),
            ("contiguous-appends", "out.append(s[..n]);out.append(s[n..]);"),
        ]:
            for label, calls, allow in [
                ("other", "go(a,b,b,3);", True),
                ("first", "go(a,a,b,3);", False),
                ("mixed", "go(a,b,b,3);go(a,a,b,3);", False),
                ("second", "go(a,b,a,3);", rule != "append-concat"),
            ]:
                with self.subTest(case=label, rule=rule, action=action):
                    ty = "u8[>..]&" if rule == "append-copy" else "const u8[:]"
                    source = """import std;
fn go(out:u8[>..]&,s:TYPE,t:const u8[:],n:i64){ACTION}
fn main(){var a:u8[>..]=[];a.resize(64,0);var b:u8[>..]=[];b.resize(64,1);
CALLS print(a.len,b.len);}""".replace("TYPE", ty).replace("ACTION", action).replace("CALLS", calls)
                    row = self.verify(source, rule, allow, "possible-overlap", manual=True)
                    if rule == "append-concat" and allow:
                        self.assertEqual(row["evidence"]["ownership"], "both inputs separate from destination")

    def test_resize_then_copy_requires_separate_input(self):
        for owner in ("a", "b"):
            with self.subTest(owner=owner):
                original = """fn main(){
 var a:u8[>..]=[];a.resize(64,1);
 var b:u8[>..]=[];b.resize(64,1);
 let src=&SRC;
 a.clear();
 a.resize(8,0);
 for i in 8 {a[i]=src[i];}
 print(a,b.len);
}""".replace("SRC",owner)
                self.verify(original, "resize-copy", owner == "b", "possible-overlap", manual=True)

    def test_resize_advice_checks_loans_and_self_copy(self):
        for label, owner, allow in (("dst", "a", False), ("other", "b", True)):
            with self.subTest(case=label):
                source = """import std;
fn go(out:u8[>..]&,n:i64,q:u8){push_n(out,q,n);}
fn main(){var a:u8[>..]=[];a.resize(64,0);var b:u8[>..]=[];b.resize(64,1);
let v=OWNER[..];go(a,33,7);print(v,a.len,b.len);}""".replace("OWNER", owner)
                self.verify(source, "bulk-push", allow, "possible-loan", manual=True)
        for label, owner, allow in (("dst", "out", False), ("other", "s", True)):
            with self.subTest(case=label):
                source = """import std;
fn go(out:u8[>..]&,s:const u8[:],n:i64,k:i64){
 let off=out.len;out.resize(off+n,0);out[off..off+n].copy_from(OWNER[k..k+n]);
}
fn main(){var a:u8[>..]=[];a.resize(64,0);go(a,"12345",3,1);print(a.len);}""".replace("OWNER", owner)
                self.verify(source, "resize-tail-copy", allow, "possible-overlap", manual=True)

    def test_keep_the_prefix_check(self):
        for label, relation, inputs, allow in [
            ("first", "==", 'run("xya","a");', True),
            ("negate", "!=", 'run("abcd","ab");', True),
            ("long", "==", 'run("abcdefghi","k");', True),
            ("alias", "==", 'run(v[..113],v[1..3]);', True),
            ("repeated", "!=", 'for i in 12{run("xya","a");}', True),
            ("mixed", "==", 'run("abc","a");run("aaa","");', False),
            ("empty", "!=", 'run("abc","");', False),
            ("too-long", "==", 'run("abc","zzzz");', False),
        ]:
            with self.subTest(case=label):
                gap = "; // keep 🪿\r\n    /* same inputs */ let second = "
                pre = "import std;\r\nfn run(s:const u8[:],t:const u8[:]){\r\n    let first = "
                post = (";\r\n    print(first,second);\r\n}\r\nfn main(){"
                        "var v:u8[>..]=[];v.resize(113,97);" + inputs + "}\r\n")
                old = f"find(s, t) {relation} 0{gap}starts_with(s,t)"
                row = self.verify(pre + old + post, "reuse-prefix-test", allow, "needle-size")
                if not allow:
                    continue
                invert = "!" if relation == "!=" else ""
                expected = f"{invert}starts_with(s,t){gap}{invert}first"
                self.assertEqual(row["fix"]["newText"], expected)
                self.assertEqual(edit((pre+old+post).encode(), [row["fix"]]).decode(), pre+expected+post)
                self.assertEqual(row["evidence"]["fact"], "same prefix predicate in consecutive bindings")
                self.assertNotIn("ceiling",row["evidence"])
                self.assertEqual(row["range"]["start"], {"line":2, "character":len("    let first = ")})
                self.assertEqual(row["range"]["end"]["line"], 3)
                status, raw, _ = lint("--performance-only", "--json", "--explain-skipped", self.path)
                self.assertEqual((status, raw.strip()), (0, "[]"))

    def test_prefix_reuse_when_the_scan_stays(self):
        for label, inputs, maximum in [
            ("single", 'run("abcd","zzzz");', 1),
            ("second", 'run("abcd","bcd");', 2),
            ("overlap", "run(v[..113],v[1..3]);", 2),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn run(s:const u8[:],t:const u8[:]){
    let a=find(s,t)==0;let marker=3;let b=starts_with(s,t);print(a,b,marker);
}
fn main(){var v:u8[>..]=[];v.resize(113,97);INPUTS}""".replace("INPUTS", inputs)
                first, pair = self.run_lint(source,int(maximum==1),"--explain-skipped")
                self.assertEqual((first["rule"],pair["rule"]),("prefix-test","reuse-prefix-test"))
                self.assertNotIn("fix",first)
                self.assertEqual(pair["evidence"]["ceiling"],1)
                self.assertEqual(pair["evidence"]["maximum"],maximum)
                if maximum==1:
                    self.assertEqual(pair["fix"]["newText"],"a")
                else:
                    self.assertEqual(pair["evidence"]["skipped"],"search-window")
                    self.assertEqual(self.run_lint(source,0),[])

    def test_keep_prefix_limits(self):
        for label, first, second, between in [
            ("reversed", "rfind(s,t)==0", "starts_with(s,t)", ""),
            ("wrong", "find(s,t)>0", "starts_with(s,t)", ""),
            ("tail", "find(s,t)==0", "ends_with(s,t)", ""),
            ("different", "find(s,t)==0", "starts_with(t,s)", ""),
            ("note", "find(s,t)/*why*/==0", "starts_with(s,t)", ""),
            ("second-note", "find(s,t)==0", "starts_with(s,/*why*/t)", ""),
            ("gap", "find(s,t)!=0", "starts_with(s,t)", "let z=s.len;"),
            ("effect", "find(s,t)==0", "starts_with(s,t)", "print(a);"),
            ("view", "find(s,t)==0", "starts_with(v,t)", ""),
        ]:
            with self.subTest(case=label):
                source = f"""import std;
fn pair(s:const u8[:],t:const u8[:]){{
 let v=s[..];let a={first};{between}let b={second};print(a,b);
}}
fn main(){{pair("foo","bar");}}"""
                self.path.write_text(source)
                status, raw, err = lint("--performance-only","--json",self.path)
                self.assertIn(status,(0,1),(source,raw,err))
                self.assertTrue(all("starts_with(" not in r["fix"]["newText"] for r in json.loads(raw)))

    def test_inverted_prefix_reuse_needs_a_scan(self):
        for label, s, t, allow in [
            ("fits", "xyz", "xx", True),
            ("empty", "abc", "", False),
            ("longer", "aaaaaaaaaa", "aaaaaaaaaaa", False),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn run(s:const u8[:],t:const u8[:]) {
 let a=find(s,t)!=0;let b=starts_with(s,t);print(a,b);
}
fn main(){run("S","T");}""".replace('"S"', json.dumps(s)).replace('"T"', json.dumps(t))
                rows = self.run_lint(source, int(allow), "--explain-skipped")
                row, = [r for r in rows if r["rule"] == "reuse-prefix-test"]
                if allow:
                    self.assertEqual(row["fix"]["newText"], "!starts_with(s,t);let b=!a")
                else:
                    self.assertNotIn("fix", row)
                    self.assertEqual(row["evidence"]["skipped"], "needle-size")
                    self.assertEqual(self.run_lint(source, 0), [])

    def test_sibling_argument_effects(self):
        for label, arg, allow in [
            ("unchanged", "1", True),
            ("haystack", "reset(s)", False),
            ("needle", "reset(t)", False),
            ("conditional", "if s.len>0{reset(t)}else{0}", False),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn reset(b:u8[>..]&) ->i64 { b.clear();return 5; }
fn run(n:i64,s:const u8[:],t:const u8[:])->bool{ return find(s,t)==0; }
fn main(){var s:u8[>..]=[];s.resize(64,97);var t:u8[>..]=[];t.resize(4,98);
 print(run(ARG,s,t));}""".replace("ARG", arg)
                self.verify(source, "prefix-test", allow, "needle-size")

    def test_repeated_boundary_window(self):
        for rule,first,second in [
            ("reuse-prefix","find(s,t)","starts_with(s,t)"),
            ("reuse-suffix","rfind(s,t)","ends_with(s,t)"),
            ("reuse-search-hit","rfind(s,t)","find(s,t)>=0"),
            ("reuse-search-hit","find(s,t)","rfind(s,t)>=0"),
        ]:
            for label,calls,guard,maximum in [
                ("single","run(v,t);",False,2),
                ("once","relay(v,t,1);",False,2),
                ("one-start","relay(v[..128],t,8);",False,1),
                ("first-view","relay(v,v[..128],8);",first.startswith("rfind"),2 if first.startswith("rfind") else 1),
                ("last-view","relay(v,v[1..],8);",first.startswith("find"),2 if first.startswith("find") else 1),
                ("inner","relay(v,t,2);",True,2),
                ("outer","for i in 4{relay(v,t,1);}",True,2),
                ("mixed","relay(v,t,1);relay(v[..128],t,2);",False,2),
                ("mixed-back","relay(v[..128],t,2);relay(v,t,1);",False,2),
                ("unsafe-first","relay(v,t,8);relay(v[..128],t,1);",True,2),
                ("unsafe-last","relay(v[..128],t,1);relay(v,t,8);",True,2),
                ("direct","for i in 8{run(v,t);}",True,2),
                ("long","for i in 8{run(v,t[..127]);}",False,3),
            ]:
                source="""import std;
fn run(s:const u8[:],t:const u8[:]){
    let a=FIRST;let b=SECOND;print(a,b);
}
fn relay(v:const u8[:],t:const u8[:],n:i64){
    for j in n{run(v,t);}
}
fn main(){
    var v:u8[129]=[97;129];v[0]=98;
    var t:u8[128]=[97;128];
    CALLS
}""".replace("FIRST",first).replace("SECOND",second).replace("CALLS",calls)
                with self.subTest(rule=rule,first=first,case=label):
                    tight = guard and rule != "reuse-search-hit"
                    allowed = maximum<=2 and not tight
                    row=self.verify(source,rule,allowed,"search-window")
                    e=row["evidence"]
                    self.assertEqual(e["maximum"],maximum)
                    self.assertEqual(e["ceiling"],1 if tight else 2)
                    if tight:
                        self.assertIn("second candidate",row["message"])
                        self.assertIn(e["blocker"]["range"]["start"]["line"],(5,10))

    def test_first_search_window(self):
        for rule, before, after in [
            ("reuse-prefix", "find(s,t)", "starts_with(s,t)"),
            ("reuse-suffix", "rfind(s,t)", "ends_with(s,t)"),
            ("reuse-prefix-test", "find(s,t)==0", "starts_with(s,t)"),
            ("reuse-search-hit", "find(s,t)", "rfind(s,t)>=0"),
            ("reuse-search-hit", "rfind(s,t)", "find(s,t)>=0"),
        ]:
            reverse = before.startswith("rfind")
            near = 55 if reverse else 1
            far = 0 if reverse else 56
            for label, inputs, maximum in [
                ("fit", 'run("abcd","xxxx");', 1),
                ("small", 'run("abcde","wxyz");', 2),
                ("miss", 'run("abcdef","wxyz");', 3),
                ("aliases", f"run(v[..64],v[{near}..{near+8}]);", 2),
                ("wrong-edge", f"run(v[..64],v[{far}..{far+8}]);", 57),
                ("different", f"run(v[..64],w[{near}..{near+8}]);", 57),
                ("near-literal", (r'run("abcdefg\0z","\0");' if reverse else
                                  r'run("a\x00cdefghz","\0");'), 2),
                ("long-literal", 'run("abcdeffff","q");', 9),
                ("mixed", 'run("abc","def");run("abcdex","xy");', 5),
                ("dead", 'if false {run("abcdef","x");} run("abc","def");', 1),
            ]:
                source = """import std;
fn pair(s:const u8[:],t:const u8[:]){
    let a=FIRST;let b=SECOND;print(a,b);
}
fn run(a:const u8[:],b:const u8[:]){pair(a,b);}
fn main(){
 var v:u8[>..]=[];v.resize(80,97);var w:u8[>..]=[];w.resize(80,97);
 INPUTS
}""".replace("FIRST",before).replace("SECOND",after).replace("INPUTS",inputs)
                with self.subTest(rule=rule, before=before, case=label):
                    if rule == "reuse-prefix-test":
                        row = self.verify(source,rule,True)
                        self.assertEqual(row["fix"]["newText"], "starts_with(s,t);let b=a")
                        self.assertNotIn("ceiling",row["evidence"])
                        continue
                    row = self.verify(source, rule, maximum <= 2, "search-window")
                    evidence = row["evidence"]
                    self.assertEqual(evidence.get("ceiling"), 2)
                    self.assertEqual(evidence.get("maximum"), maximum)
                    self.assertEqual(evidence["minimum"], 1)
                    if maximum>2:
                        pos = evidence["blocker"]["range"]["start"]
                        self.assertEqual(pos["line"], 7)
                        self.assertEqual(pos["character"], 1+inputs.rindex("run("))

    def test_literal_search_in_a_loop(self):
        for label, top, helper, allow in [
            ("single", "run();", "CALL", True),
            ("two", "run();run();", "CALL", True),
            ("inner", "run();", "for i in 12{CALL}", False),
            ("outer", "for i in 12{run();}", "CALL", False),
            ("while", "var i=0;while i<12{run();i++;}", "CALL", False),
            ("loop", "loop{run();break;}", "CALL", False),
            ("mixed", "run();for i in 12{run();}", "CALL", False),
            ("dead", "run();if false{for i in 12{run();}}", "CALL", True),
            ("alias", "for i in 12{run();}", 'let s="abcda";pass(s,"d");', False),
            ("in-pair", "run();", "CALL", False),
            ("in-pass", "run();", "CALL", False),
            # The single literal call can take two starts. Keep the
            # second call independent. Its own repeated window matters.
            ("other", "run();for i in 12{data[0]=i as! u8;pass(data[..5],data[4..5]);}", "CALL", True),
            ("other-second", "run();for i in 12{data[0]=i as! u8;pass(data[..5],data[3..4]);}", "CALL", False),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn pair(s:const u8[:],t:const u8[:]){
    let a=rfind(s,t);let b=ends_with(s,t);print(a,b);
}
fn pass(x:const u8[:],y:const u8[:]){pair(x,y);}
fn run(){BODY}
fn main(){var data:u8[>..]=[];data.resize(5,97);TOP}"""
                if label == "in-pair":
                    source = source.replace("let a", "for i in 12{let a").replace("print(a,b);","print(a,b);}")
                if label == "in-pass":
                    source = source.replace("pair(x,y);", "for i in 12{pair(x,y);}")
                source = source.replace("TOP", top).replace("BODY", helper.replace("CALL",'pass("abcda","d");'))
                reason = "search-window" if label=="other-second" else "repeated-input"
                row = self.verify(source, "reuse-suffix", allow, reason)
                self.assertEqual(row["evidence"]["maximum"], 2)
                if not allow:
                    self.assertIn("blocker", row["evidence"])

    def test_search_repetition_location(self):
        module = self.path.with_name("probe.goose")
        module.write_text("""import std;
fn prefix(s:const u8[:],t:const u8[:]){
    let a=find(s,t);let b=starts_with(s,t);print(a,b);
}
""")
        prefix = "    /* π 🪿 */ "
        source = ('import probe;\r\nfn main(){\r\n    prefix("aa","a");\r\n'
                  + prefix + 'for i in 12{prefix("xayyy","a");}\r\n}\r\n')
        row = self.verify(source, "reuse-prefix", False, "repeated-input")
        proof = row["evidence"]
        col = len(prefix.encode())
        self.assertEqual(row["path"], str(module))
        self.assertEqual(proof["checkedPaths"], 2)
        self.assertEqual(proof["blocker"], {
            "path": str(self.path),
            "range": {"start":{"line":3,"character":col}, "end":{"line":3,"character":col+3}},
        })
        status, text, err = lint("--performance-only", "--explain-skipped", "--sarif", self.path)
        self.assertEqual((status, err), (0, ""))
        result, = json.loads(text)["runs"][0]["results"]
        self.assertNotIn("fixes", result)
        blocker = result["relatedLocations"][1]
        self.assertEqual(blocker["message"]["text"], "repeated-input")
        where = blocker["physicalLocation"]
        self.assertEqual(where["artifactLocation"]["uri"], self.path.as_uri())
        self.assertEqual(where["region"]["startColumn"], 1 + len(prefix.encode("utf-16-le"))//2)

    def test_search_window_location(self):
        module = self.path.with_name("probe.goose")
        module.write_text("""import std;
fn suffix(s:const u8[:],t:const u8[:]){
    let a=rfind(s,t);let b=ends_with(s,t);print(a,b);
}
""")
        prefix = "    /* π 🪿 */ "
        source = ('import probe;\r\nfn main(){\r\n    suffix("aaa","aa");\r\n'
                  + prefix + 'suffix("aaaaa","x");\r\n    suffix("abc","c");\r\n}\r\n')
        row = self.verify(source, "reuse-suffix", False, "search-window")
        self.assertEqual(row["path"], str(module))
        proof = row["evidence"]
        col = len(prefix.encode())
        self.assertEqual(proof["blocker"], {
            "path": str(self.path),
            "range": {"start":{"line":3,"character":col}, "end":{"line":3,"character":col+6}},
        })
        expected = {"minimum":1, "maximum":5, "ceiling":2, "checkedPaths":3}
        for key, value in expected.items():
            self.assertEqual(proof[key], value)
        options = ["--performance-only", "--explain-skipped"]
        status, text, err = lint(*options, self.path)
        self.assertEqual((status, err), (0, ""))
        self.assertIn("between 1 and 5 candidate starts in the first search (ceiling 2)", text)
        status, text, err = lint(*options, "--sarif", self.path)
        self.assertEqual((status, err), (0, ""))
        result, = json.loads(text)["runs"][0]["results"]
        self.assertNotIn("fixes", result)
        for key, value in expected.items():
            self.assertEqual(result["properties"]["evidence"][key], value)
        blocker = result["relatedLocations"][1]
        self.assertEqual(blocker["message"]["text"], "search-window")
        where = blocker["physicalLocation"]
        self.assertEqual(where["artifactLocation"]["uri"], self.path.as_uri())
        self.assertEqual(where["region"]["startColumn"], 1 + len(prefix.encode("utf-16-le"))//2)

    def test_search_cost_is_directional(self):
        for left, right, rule in [
            ("starts_with(s,t)", "find(s,t)==0", "reuse-prefix-test"),
            ("rfind(s,t)", "rfind(s,t)", "duplicate-scan"),
        ]:
            source = """import std;
fn run(s:const u8[:],t:const u8[:]){
    let a=FIRST;let b=SECOND;print(a,b);
}
fn main(){run("abcdefghijklmnop","k");}""".replace("FIRST",left).replace("SECOND",right)
            row = self.verify(source, rule, True)
            self.assertNotIn("ceiling",row["evidence"])

    def test_late_search_exits(self):
        for label, calls, allow in [
            ("equal", 'probe("xy","ab");', True),
            ("different-widths", 'probe("xy","a");probe("abcabc","abc");', True),
            ("empty", 'probe("xy","");', False),
            ("oversized", 'probe("aa","aaa");', False),
            ("one-short", 'probe("xy","a");probe("ab","aaa");', False),
        ]:
            with self.subTest(case=label):
                source = """import std;
fn probe(s:const u8[:],t:const u8[:]){
 let a=rfind(s,t);let b=ends_with(s,t);print(a,b);
}
fn main(){BODY}""".replace("BODY", calls)
                self.verify(source, "reuse-suffix", allow, "needle-size")
        for label, body in [
            ("forward", "let a=position(s,q)>=0;let b=contains(s,q);"),
            ("reverse", "let a=contains(s,q);let b=position(s,q)<0;"),
            ("opposite", "let a=position(s,q)<0;let b=position(s,q)>=0;"),
        ]:
            for setup, allow in [
                ('run("ab",99);', False),
                ('run("bbbbc",99);', True),
                ('run("bbbc",99);', False),
                ('run("bbbbc",99);run("cbcd",99);', False),
                ('var x:u8[>..]=[];x.resize(64,97);for i in 8{x[0]=(97+i%2) as! u8;run(x,97);}', False),
            ]:
                with self.subTest(case=label, setup=setup):
                    source = """import std;
fn run(s:const u8[:],q:u8){BODY print(a,b);}
fn main(){SETUP}""".replace("BODY", body).replace("SETUP", setup)
                    self.verify(source, "reuse-byte-test", allow, "early-hit")

    def test_short_seed_for_a_byte_probe_only(self):
        src = """import std;
fn probe(s:const u8[:],q:u8)->i64 {
    let a=position(s,q);let b=contains(s,q);return if b {a} else {-2};
}
fn main(){var x:u8[>..]=[];x.resize(N,97);BODY}"""
        for width, action, ok in [
            (3, "print(probe(x,98));", False),
            (4, "print(probe(x,98));", True),
            (4, "print(probe(x,97));", False),
            (4, "x.clear();x.resize(4,98);print(probe(x,98));", False),
            (5, "x[4]=98;print(probe(x,98));", True),
            (5, "let v=x[1..];v[2]=98;print(probe(x,98));", False),
            (6, "let v=x[1..];v[3]=98;print(probe(x,98));", True),
            (6, "let v=x[1..];v[3]=98;print(probe(v,98));", False),
        ]:
            with self.subTest(width=width, action=action):
                self.verify(src.replace("N", str(width)).replace("BODY", action), "reuse-membership", ok)
        load = """fn word(b:const u8[:])->i64{
 if b.len<2{return 0;}
 return b[0]+(b[1] as i64)*256;
}
fn main(){var a:u8[>..]=[];a.resize(N,97);print(word(a));}"""
        for width in (4, 8, 15, 16):
            with self.subTest(width=width):
                self.verify(load.replace("N", str(width)), "wide-byte-load", width >= 16)

    def test_byte_search_evidence(self):
        setup = """import std;
fn probe(s:const u8[:],q:u8)->i64 {
    let a=position(s,q);let b=contains(s,q);return if b {a} else {-2};
}
fn put(a:u8[:],i:i64){a[i]=1;}
fn main(){var a:u8[>..]=[];a.resize(64,97);
"""
        for label, body, ok in [
            ("literal", 'print(probe("ABCDX",88));', True),
            ("nul", 'print(probe("AB\\0CD",0));', False),
            ("too-short", 'print(probe("abc",88));', False),
            ("hit", 'print(probe(a,97));', False),
            ("miss", 'print(probe(a,98));', True),
            ("direct", 'a[3]=98;print(probe(a,98));', False),
            ("four", 'a[4]=98;print(probe(a,98));', True),
            ("alias", 'let v=a[2..];v[1]=98;print(probe(a,98));', False),
            ("helper", 'put(a,3);print(probe(a,1));', False),
            ("helper-safe", 'put(a,4);print(probe(a,1));', True),
            ("mixed", 'print(probe(a,1),probe("first",102));', False),
            ("later", 'print(probe(a,1));put(a,2);', True),
        ]:
            with self.subTest(case=label):
                row = self.verify(setup + body + "}", "reuse-membership", ok)
                if ok:
                    self.assertEqual(row["evidence"]["minimum"], 4)


if __name__ == "__main__":
    unittest.main()
