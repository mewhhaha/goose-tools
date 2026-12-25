// The function around a place, for the call hierarchy.
import std;
import lsp.analysis;
import lsp.lookup;
import lsp.text;
import syntax.parser;

// The top-level function that has token `at`, or -1. Its declaration's tokens
// are from..to of `l`.
fn function_around(l: const syn::Lexed&, t: const syn::Tree&, offset: i64) -> i64 {
    for d, i in t.decls {
        if d.kind == syn::D_FUNCTION && d.parent < 0 && l.toks[d.first].start <= offset && l.toks[d.last].end >= offset { return i; }
    }
    return -1;
}

// A call hierarchy item without its uri's closing: the caller gives both.
fn put_function(text: const u8[:], l: const syn::Lexed&, d: syn::Decl, uri: const u8[:], out: u8[>..]&) {
    var c = LineCursor { text: text };
    let name = l.toks[d.name];
    out.append("{\"name\":");
    put_string(out, text[name.start..name.end]);
    format(out, ",\"kind\":12,\"uri\":", uri, ",\"range\":");
    put_range(out, c, l.toks[d.first].start, l.toks[d.last].end);
    out.append(",\"selectionRange\":");
    put_range(out, c, name.start, name.end);
    out.push('}');
}
