// Completion and signature help.
import std;
import json;
import lsp.analysis;
import lsp.describe;
import lsp.documents;
import lsp.lookup;
import lsp.text;
import syntax.parser;

// The protocol's CompletionItemKind.
const C_FUNCTION: i64 = 3;
const C_FIELD: i64 = 5;
const C_VARIABLE: i64 = 6;
const C_MODULE: i64 = 9;
const C_ENUM: i64 = 13;
const C_KEYWORD: i64 = 14;
const C_VARIANT: i64 = 20;
const C_CONSTANT: i64 = 21;
const C_STRUCT: i64 = 22;

const COMPLETION_LIMIT: i64 = 2000;

root struct Items {
    out: u8[>..] = [],
    names: u8[>..] = [],
    spans: PathSpan[>..] = []
}

fn put_item(
    items: Items&,
    name: const u8[:],
    prefix: const u8[:],
    kind: i64,
    detail: const u8[:],
    rank: u8,
    edit: const u8[:] = ""
) {
    if items.spans.len >= COMPLETION_LIMIT || name.len == 0 { return; }
    // The first letter must fit; the client does the rest of the matching.
    if prefix.len > 0 &&
        (name[0] | 0x20) != (prefix[0] | 0x20) &&
        !any_letter(name, prefix[0]) { return; }
    for s in items.spans {
        if items.names[s.start..s.end] == name { return; }
    }
    let start = items.names.len;
    items.names.append(name);
    items.spans.push(PathSpan {
        start: start,
        end: items.names.len
    });
    let out = items.out;
    if out.len > 0 {
        out.push(',');
    }
    out.append("{\"label\":");
    put_string(out, name);
    format(out, ",\"kind\":", kind);
    if detail.len > 0 {
        out.append(",\"detail\":");
        put_string(out, detail);
    }
    out.append(",\"sortText\":\"");
    out.push(rank);
    out.append(name);
    out.push('"');
    if edit.len > 0 {
        format(
            out,
            ",\"additionalTextEdits\":[",
            edit,
            "]"
        );
    }
    out.push('}');
}

fn any_letter(name: const u8[:], letter: u8) -> bool {
    for c in name {
        if (c | 0x20) == (letter | 0x20) { return true; }
    }
    return false;
}

// Calls F with each top-level declaration of a source.
fn each_declaration<F>(p: Program&, source: i64) {
    let root = p.sources[source].root;
    if root >= 0 {
        var d = p.nodes[root].first as i64;
        while d >= 0 {
            let next = p.nodes[d].next as i64;
            F(d);
            d = next;
        }
    }
}

fn declaration_kind(n: const Node&) -> i64 {
    if n.kind == N_FUNCTION { return C_FUNCTION; }
    if n.kind == N_STRUCT { return C_STRUCT; }
    if n.kind == N_ENUM { return C_ENUM; }
    if n.kind == N_ALIAS { return C_STRUCT; }
    if n.kind == N_VARIABLE {
        return if (n.flags & F_VAR) != 0 { C_VARIABLE } else { C_CONSTANT };
    }
    return 0;
}

// The declarations that `prefix` may start, of every source in `space` (a
// namespace with its `::`, or empty for those outside any).
fn put_declarations(
    p: Program&,
    items: Items&,
    space: const u8[:],
    prefix: const u8[:]
) {
    for s in p.sources.len {
        var own: u8[>..] = [];
        put_namespace(p, s, own);
        if own != space { continue; }
        each_declaration(p, s) { d =>
            let n = p.nodes[d];
            let kind = declaration_kind(n);
            if kind != 0 && n.token >= 0 {
                let name = token_text(p, n.token);
                var detail: u8[>..] = [];
                if kind == C_FUNCTION {
                    describe(
                        p,
                        n.token,
                        -1,
                        detail
                    );
                }
                put_item(
                    items,
                    name,
                    prefix,
                    kind,
                    detail,
                    if p.sources[s].library { '5' } else { '3' }
                );
            }
        };
    }
}

fn put_namespaces(
    p: Program&,
    items: Items&,
    prefix: const u8[:]
) {
    for s in p.sources.len {
        var own: u8[>..] = [];
        put_namespace(p, s, own);
        if own.len > 2 {
            put_item(
                items,
                own[..own.len - 2],
                prefix,
                C_MODULE,
                "namespace",
                '4'
            );
        }
    }
}

// The members of a declaration: a struct's or variant's fields, an enum's
// variants.
fn put_members(
    p: Program&,
    items: Items&,
    declaration: i64,
    prefix: const u8[:]
) {
    var m = p.nodes[declaration].first as i64;
    while m >= 0 {
        let n = p.nodes[m];
        if n.token >= 0 && (n.kind == N_FIELD || n.kind == N_VARIANT) {
            var detail: u8[>..] = [];
            describe(
                p,
                n.token,
                n.type_id,
                detail
            );
            put_item(
                items,
                token_text(p, n.token),
                prefix,
                if n.kind == N_FIELD { C_FIELD } else { C_VARIANT },
                detail,
                '1'
            );
        }
        m = n.next;
    }
}

// The functions callable as `value.name(...)`: those whose first parameter's
// type names the value's. Whether the call checks is left to the checker.
fn put_methods(
    p: Program&,
    items: Items&,
    type_id: i64,
    prefix: const u8[:]
) {
    var at = type_id;
    while at >= 0 && p.types[at].kind == TY_REF {
        at = p.types[at].element;
    }
    if at < 0 { return; }
    let list = p.types[at].kind == TY_ARRAY || p.types[at].kind == TY_SLICE;
    var element = at;
    if list {
        element = p.types[at].element;
    }
    var want: u8[>..] = [];
    if element >= 0 {
        put_type(p, element, want);
    }
    var base = want.len;
    for c, i in want {
        if c == '<' && i < base {
            base = i;
        }
    }
    if starts_with(want, "const ") {
        remove_front(want, 6);
        base -= 6;
    }
    var space = 0;
    for c, i in want[..max(base, 0)] {
        if c == ':' {
            space = i + 1;
        }
    }
    remove_front(want, space);
    base -= space;
    let number = p.types[at].kind == TY_INT || p.types[at].kind == TY_FLOAT;
    for s in p.sources.len {
        each_declaration(p, s) { d =>
            let n = p.nodes[d];
            if n.kind == N_FUNCTION {
                // The first parameter: after the `(`, past `name :`.
                var t = n.token as i64;
                while token_kind(p, t) != T_LPAREN &&
                    token_kind(p, t) != T_EOF &&
                    token_kind(
                        p,
                        t
                    ) != T_LCURLY {
                    t++;
                }
                if token_kind(p, t) == T_LPAREN &&
                    token_kind(p, t + 1) == T_IDENT &&
                    token_kind(
                        p,
                        t + 2
                    ) == T_COLON {
                    t += 3;
                    if token_kind(p, t) == T_CONST {
                        t++;
                    }
                    let name = token_text(p, t);
                    let generic = (list ||
                        number) &&
                        name.len == 1 &&
                        name[0] >= 'A' &&
                        name[0] <= 'Z';
                    // A qualified type's last name is the type's.
                    while token_kind(p, t + 1) == T_COLONCOLON {
                        t += 2;
                    }
                    let array = token_kind(p, t + 1) == T_LBRACKET;
                    let own = token_text(p, t);
                    let fits = if array == list {
                        own == want[..base] || generic
                    } else { false };
                    if fits {
                        var detail: u8[>..] = [];
                        describe(
                            p,
                            n.token,
                            -1,
                            detail
                        );
                        var label: u8[>..] = [];
                        label.append(token_text(p, n.token));
                        put_item(
                            items,
                            label,
                            prefix,
                            C_FUNCTION,
                            detail,
                            '2'
                        );
                    }
                }
            }
        };
    }
    if list {
        let array = p.types[at];
        for name in ["len", "copy"] {
            put_item(
                items,
                name,
                prefix,
                C_FUNCTION,
                "builtin",
                '2'
            );
        }
        if array.kind == TY_ARRAY && array.array_kind != A_FIXED as u8 {
            for name in [
                "push",
                "append",
                "pop",
                "pop_n",
                "resize",
                "clear",
                "cap"
            ] {
                put_item(
                    items,
                    name,
                    prefix,
                    C_FUNCTION,
                    "builtin",
                    '2'
                );
            }
        }
    }
}

fn remove_front(s: u8[>..]&, n: i64) {
    for i in n..s.len {
        s[i - n] = s[i];
    }
    s.resize(s.len - n, 0);
}

// What completes after `value.`, where the value's last token is `token`.
fn put_value_members(
    p: Program&,
    items: Items&,
    type_id: i64,
    prefix: const u8[:]
) {
    var at = type_id;
    while at >= 0 && p.types[at].kind == TY_REF {
        at = p.types[at].element;
    }
    if at < 0 { return; }
    let t = p.types[at];
    if (t.kind == TY_STRUCT || t.kind == TY_ENUM) && t.declaration >= 0 {
        put_members(
            p,
            items,
            t.declaration,
            prefix
        );
    }
    put_methods(
        p,
        items,
        at,
        prefix
    );
}

// The type of the value whose text ends at `end`, from the nodes there.
fn type_ending_at(
    p: const Program&,
    source: i64,
    end: i64
) -> i64 {
    let stop = p.sources[source].text_start + end;
    var best = -1;
    let s: const Source& = p.sources[source];
    var last = -1;
    for t in s.token_start..s.token_end {
        if p.tokens[t].end == stop {
            last = t;
            break;
        }
        if p.tokens[t].start > stop { break; }
    }
    if last < 0 { return -1; }
    let k = token_kind(p, last);
    var at = last;
    if k == T_RPAREN || k == T_RBRACKET || k == T_RCURLY {
        // A call's node has its name's token, an index or slice its bracket.
        var depth = 0;
        while at > s.token_start {
            let x = token_kind(p, at);
            if x == T_RPAREN || x == T_RBRACKET || x == T_RCURLY {
                depth++;
            }
            else if x == T_LPAREN || x == T_LBRACKET || x == T_LCURLY {
                depth--;
                if depth == 0 { break; }
            }
            at--;
        }
        if k == T_RPAREN {
            at--;
            if token_kind(p, at) == T_GT {
                while at > s.token_start && token_kind(p, at) != T_LT {
                    at--;
                }
                at--;
            }
        }
    }
    // Clones of one node agree but for generic code, where any will do. A
    // call and its callee share a token: the call's result is wanted.
    for n in p.nodes {
        if n.token != at || n.type_id < 0 { continue; }
        if k == T_RPAREN && n.kind != N_CALL && at == last { continue; }
        if k == T_RPAREN && n.kind == N_CALL { return n.type_id; }
        if k == T_RBRACKET && (n.kind == N_INDEX || n.kind == N_SLICE) {
            return n.type_id;
        }
        if n.kind == N_NAME ||
            n.kind == N_MEMBER ||
            n.kind == N_SELF ||
            n.kind == N_STRING ||
            n.kind == N_RECORD {
            best = n.type_id;
        }
        else if best < 0 {
            best = n.type_id;
        }
    }
    return best;
}

const KEYWORDS: const u8[:] =
    "as block break const continue defer else enum export extern false fn for guard if import in let loop match namespace null recursive return self struct true type var while bool f32 f64 i16 i32 i64 i8 u16 u32 u64 u8 varint ";

fn put_keywords(items: Items&, prefix: const u8[:]) {
    var from = 0;
    for c, i in KEYWORDS {
        if c == ' ' {
            put_item(
                items,
                KEYWORDS[from..i],
                prefix,
                C_KEYWORD,
                "",
                '6'
            );
            from = i + 1;
        }
    }
}

// ---- Signature help ----

// The call around token `at` (the last one before the cursor): its callee's
// name token and the argument the cursor is in. -1 outside a call.
fn call_around(l: const syn::Lexed&, at: i64) -> i64, i64 {
    var depth = 0;
    var commas = 0;
    var i = at;
    while i >= 0 {
        let k = l.toks[i].kind;
        if k == syn::T_RPAREN || k == syn::T_RBRACKET || k == syn::T_RCURLY {
            depth++;
        }
        else if k == syn::T_LPAREN || k == syn::T_LBRACKET || k == syn::T_LCURLY {
            if depth > 0 {
                depth--;
            }
            else if k == syn::T_LPAREN {
                var name = i - 1;
                if name >= 0 && l.toks[name].kind == syn::T_GT {
                    while name > 0 && l.toks[name].kind != syn::T_LT {
                        name--;
                    }
                    name--;
                }
                if name >= 0 && l.toks[name].kind == syn::T_IDENT {
                    return name, commas;
                }
                commas = 0;
            } else { return -1, 0; }
        } else if k == syn::T_COMMA && depth == 0 {
            commas++;
        }
        else if k == syn::T_SEMI && depth == 0 { return -1, 0; }
        i--;
    }
    return -1, 0;
}

// A function's parameters as spans of its description, which starts at `base`
// in the program's text only if it is on one line; so they are found again.
fn put_signature(
    p: Program&,
    token: i64,
    out: u8[>..]&
) -> i64 {
    var label: u8[>..] = [];
    describe(
        p,
        token,
        -1,
        label
    );
    out.append("{\"label\":");
    put_string(out, label);
    var docs: u8[>..] = [];
    put_docs(p, token, docs);
    if docs.len > 0 {
        out.append(",\"documentation\":");
        put_string(out, docs);
    }
    out.append(",\"parameters\":[");
    var count = 0;
    var depth = 0;
    var from = -1;
    let name = token_text(p, token);
    var at = find(label, name) + name.len;
    while at < label.len {
        let c = label[at];
        let arrow = c == '>' &&
            at > 0 &&
            (label[at - 1] == '-' ||
                label[at - 1] == '=');
        if from < 0 {
            if c == '(' {
                from = at + 1;
            }
            at++;
            continue;
        }
        if (c == ')' &&
            depth == 0) ||
            (c == ',' &&
                depth == 0) {
            if at > from {
                if count > 0 {
                    out.push(',');
                }
                var start = from;
                while start < at && label[start] == ' ' {
                    start++;
                }
                out.append("{\"label\":");
                put_string(out, label[start..at]);
                out.push('}');
                count++;
            }
            from = at + 1;
            if c == ')' { break; }
        } else if c == '(' ||
            c == '[' ||
            c == '<' ||
            c == '{' {
            depth++;
        }
        else if (c == ')' ||
            c == ']' ||
            c == '>' ||
            c == '}') &&
            !arrow {
            depth--;
        }
        at++;
    }
    out.append("]}");
    return count;
}
