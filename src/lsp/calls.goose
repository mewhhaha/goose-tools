// The functions of a file, for the call hierarchy.
import std;
import lsp.analysis;
import lsp.lookup;
import lsp.text;
import syntax.lexer;

// A function with a name, by its tokens. One may be inside another.
struct FunctionSpan {
    name: i64,
    first: i64,
    last: i64
}

fn find_functions(l: const syn::Lexed&, out: FunctionSpan[>..]&) {
    for t, i in l.toks {
        if t.kind != syn::T_FN && t.kind != syn::T_THREAD_FN { continue; }
        let name = if l.toks[i + 1].kind == syn::T_COLONCOLON { i + 2 } else { i + 1 };
        if name >= l.toks.len || l.toks[name].kind != syn::T_IDENT { continue; }
        // `export`, `recursive` and words such as `inline`.
        var first = i;
        while first > 0 {
            let k = l.toks[first - 1].kind;
            if k != syn::T_IDENT &&
                k != syn::T_EXPORT &&
                k != syn::T_RECURSIVE &&
                k != syn::T_EXTERN { break; }
            first--;
        }
        var last = name;
        var depth = 0;
        while l.toks[last].kind != syn::T_EOF {
            let k = l.toks[last].kind;
            if k == syn::T_LCURLY || k == syn::T_LPAREN || k == syn::T_LBRACKET {
                depth++;
            }
            else if k == syn::T_RCURLY || k == syn::T_RPAREN || k == syn::T_RBRACKET {
                depth--;
                if depth == 0 && k == syn::T_RCURLY { break; }
            }
            else if k == syn::T_SEMI && depth == 0 { break; }
            last++;
        }
        out.push(FunctionSpan {
            name: name,
            first: first,
            last: last
        });
    }
}

// The function named at `offset`, or else the innermost around it, or -1.
fn function_around(
    l: const syn::Lexed&,
    functions: const FunctionSpan[:],
    offset: i64
) -> i64 {
    var best = -1;
    for f, i in functions {
        if l.toks[f.name].start == offset { return i; }
        // An inner one starts later, and so comes later.
        if l.toks[f.first].start <= offset && l.toks[f.last].end > offset {
            best = i;
        }
    }
    return best;
}

fn put_function(
    text: const u8[:],
    l: const syn::Lexed&,
    f: FunctionSpan,
    uri: const u8[:],
    out: u8[>..]&
) {
    var c = LineCursor { text: text };
    let name = l.toks[f.name];
    out.append("{\"name\":");
    put_string(out, text[name.start..name.end]);
    format(
        out,
        ",\"kind\":12,\"uri\":",
        uri,
        ",\"range\":"
    );
    put_range(
        out,
        c,
        l.toks[f.first].start,
        l.toks[f.last].end
    );
    out.append(",\"selectionRange\":");
    put_range(
        out,
        c,
        name.start,
        name.end
    );
    out.push('}');
}
