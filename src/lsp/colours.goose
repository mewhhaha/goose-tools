// Semantic tokens: what each word of a file is, for an editor to colour.
// The editor needs no grammar of its own with these.
import std;
import lsp.analysis;
import lsp.lookup;
import lsp.text;
import syntax.parser;

const K_NAMESPACE: i64 = 0;
const K_TYPE: i64 = 1;
const K_STRUCT: i64 = 2;
const K_ENUM: i64 = 3;
const K_TYPE_PARAM: i64 = 4;
const K_PARAMETER: i64 = 5;
const K_VARIABLE: i64 = 6;
const K_PROPERTY: i64 = 7;
const K_ENUM_MEMBER: i64 = 8;
const K_FUNCTION: i64 = 9;
const K_KEYWORD: i64 = 10;
const K_COMMENT: i64 = 11;
const K_STRING: i64 = 12;
const K_NUMBER: i64 = 13;

const M_DECLARATION: i64 = 1;
const M_READONLY: i64 = 2;
const M_LIBRARY: i64 = 4;

const COLOUR_LEGEND: const u8[:] =
    "{\"tokenTypes\":[\"namespace\",\"type\",\"struct\",\"enum\",\"typeParameter\",\"parameter\",\"variable\",\"property\",\"enumMember\",\"function\",\"keyword\",\"comment\",\"string\",\"number\"],\"tokenModifiers\":[\"declaration\",\"readonly\",\"defaultLibrary\"]}";

struct Colour {
    kind: i64,
    marks: i64
}

// What the checker says the name `token` is. Its kind is -1 if it does not.
fn checked_colour(p: const Program&, token: i64) -> Colour {
    let none = Colour {
        kind: -1,
        marks: 0
    };
    let at = token_nodes[token];
    if at < 0 { return none; }
    if is_builtin(p, p.nodes[at]) {
        return Colour {
            kind: K_FUNCTION,
            marks: M_LIBRARY
        };
    }
    if p.nodes[at].kind == N_TYPE_PARAM {
        return Colour {
            kind: K_TYPE_PARAM,
            marks: 0
        };
    }
    let target = resolve_token(p, token);
    if target.token < 0 { return none; }
    let node = token_nodes[target.token];
    if node < 0 { return none; }
    let n: const Node& = p.nodes[node];
    var marks = if target.token == token { M_DECLARATION } else { 0 };
    if p.sources[target.source].library {
        marks |= M_LIBRARY;
    }
    if n.kind == N_FUNCTION {
        return Colour {
            kind: K_FUNCTION,
            marks: marks
        };
    }
    if n.kind == N_PARAM {
        return Colour {
            kind: K_PARAMETER,
            marks: marks
        };
    }
    if n.kind == N_STRUCT {
        return Colour {
            kind: K_STRUCT,
            marks: marks
        };
    }
    if n.kind == N_ENUM {
        return Colour {
            kind: K_ENUM,
            marks: marks
        };
    }
    if n.kind == N_ALIAS {
        return Colour {
            kind: K_TYPE,
            marks: marks
        };
    }
    if n.kind == N_FIELD {
        return Colour {
            kind: K_PROPERTY,
            marks: marks
        };
    }
    if n.kind == N_VARIANT {
        return Colour {
            kind: K_ENUM_MEMBER,
            marks: marks
        };
    }
    if n.kind == N_VARIABLE {
        return Colour {
            kind: K_VARIABLE,
            marks: if (n.flags & F_VAR) != 0 { marks } else { marks | M_READONLY }
        };
    }
    if n.kind == N_BINDING {
        return Colour {
            kind: K_VARIABLE,
            marks: marks
        };
    }
    return none;
}

// What the name at token `i` looks to be by the tokens around it.
fn plain_colour(
    text: const u8[:],
    l: const syn::Lexed&,
    i: i64,
    importing: bool
) -> Colour {
    let t = l.toks[i];
    let before = if i > 0 {
        l.toks[i - 1].kind as i64
    } else { syn::T_EOF };
    let after = l.toks[i + 1].kind as i64;
    if importing || after == syn::T_COLONCOLON {
        return Colour {
            kind: K_NAMESPACE,
            marks: 0
        };
    }
    // `yield`, and words such as `coro` before `fn`.
    if (t.roles & syn::R_UNARY) != 0 ||
        after == syn::T_FN ||
        after == syn::T_STRUCT ||
        after == syn::T_RECURSIVE {
        return Colour {
            kind: K_KEYWORD,
            marks: 0
        };
    }
    if before == syn::T_FN {
        return Colour {
            kind: K_FUNCTION,
            marks: M_DECLARATION
        };
    }
    if before == syn::T_STRUCT {
        return Colour {
            kind: K_STRUCT,
            marks: M_DECLARATION
        };
    }
    if before == syn::T_ENUM {
        return Colour {
            kind: K_ENUM,
            marks: M_DECLARATION
        };
    }
    if after == syn::T_LPAREN {
        return Colour {
            kind: K_FUNCTION,
            marks: 0
        };
    }
    let capital = text[t.start] >= 'A' && text[t.start] <= 'Z';
    if capital && t.end - t.start == 1 {
        return Colour {
            kind: K_TYPE_PARAM,
            marks: 0
        };
    }
    var small = false;
    for c in text[t.start..t.end] {
        if c >= 'a' && c <= 'z' {
            small = true;
        }
    }
    if capital && small {
        return Colour {
            kind: if before == syn::T_DOT { K_ENUM_MEMBER } else { K_TYPE },
            marks: 0
        };
    }
    if before == syn::T_DOT {
        return Colour {
            kind: K_PROPERTY,
            marks: 0
        };
    }
    return Colour {
        kind: K_VARIABLE,
        marks: 0
    };
}

struct Painter {
    text: const u8[:],
    lines: const i32[:],
    out: i64[>..]&,
    line: i64 = 0,
    column: i64 = 0
}

// Appends the five numbers of each line's part of start..end.
fn paint(
    w: Painter&,
    l: const syn::Lexed&,
    start: i64,
    end: i64,
    colour: Colour
) {
    var line = syn::line_of(l, start);
    var from = start;
    while from < end {
        var to = end;
        if line + 1 < w.lines.len && w.lines[line + 1] < end {
            to = w.lines[line + 1];
        }
        var stop = to;
        while stop > from &&
            (w.text[stop - 1] == '\n' ||
                    w.text[stop - 1] == '\r') {
            stop--;
        }
        if stop > from {
            let column = column_of(w.text[w.lines[line]..from]);
            w.out.push(line - w.line);
            w.out.push(if line == w.line { column - w.column } else { column });
            w.out.push(column_of(w.text[from..stop]));
            w.out.push(colour.kind);
            w.out.push(colour.marks);
            w.line = line;
            w.column = column;
        }
        from = to;
        line++;
    }
}

// The semantic tokens of `text` between two offsets. `source` is the file in
// the program last checked, whose text may be somewhat older, or -1.
fn colour_text(
    p: const Program&,
    source: i64,
    text: const u8[:],
    from: i64,
    to: i64,
    out: i64[>..]&
) {
    var l = syn::Lexed {};
    var t = syn::Tree {};
    syn::lex(text, l);
    syn::parse(text, l, t);
    let old = if source >= 0 {
        source_text(p, source)
    } else { "" };
    let edit = find_edit(text, old);
    var w = Painter {
        text: text,
        lines: l.lines,
        out: out
    };
    var comment = 0;
    var token = if source >= 0 {
        p.sources[source].token_start
    } else { 0 };
    let last = if source >= 0 {
        p.sources[source].token_end
    } else { 0 };
    let base = if source >= 0 {
        p.sources[source].text_start
    } else { 0 };
    var importing = false;
    for k, i in l.toks {
        while comment < l.comments.len &&
            (l.comments[comment].start < k.start ||
                    k.kind == syn::T_EOF) {
            let c = l.comments[comment];
            if c.end > from && c.start < to {
                paint(
                    w,
                    l,
                    c.start,
                    c.end,
                    Colour {
                        kind: K_COMMENT,
                        marks: 0
                    }
                );
            }
            comment++;
        }
        if k.kind == syn::T_IMPORT || k.kind == syn::T_NAMESPACE {
            importing = true;
        }
        if k.kind == syn::T_SEMI || k.kind == syn::T_ASSIGN {
            importing = false;
        }
        if k.end <= from || k.kind == syn::T_EOF { continue; }
        if k.start >= to { break; }
        var colour = Colour {
            kind: -1,
            marks: 0
        };
        if k.kind == syn::T_IDENT {
            let there = if source >= 0 { carry(edit, k.start) } else { -1 };
            if there >= 0 {
                while token < last && p.tokens[token].start - base < there {
                    token++;
                }
                if token < last &&
                    p.tokens[token].start - base == there &&
                    p.tokens[token].kind == T_IDENT &&
                    p.text[p.tokens[token].start..p.tokens[token].end] == text[k.start..k.end] {
                    colour = checked_colour(p, token);
                }
            }
            if colour.kind < 0 {
                colour = plain_colour(
                    text,
                    l,
                    i,
                    importing
                );
            }
        } else if k.kind == syn::T_STR {
            colour.kind = K_STRING;
        }
        else if k.kind == syn::T_INT || k.kind == syn::T_FLT {
            colour.kind = if text[k.start] == '\'' { K_STRING } else { K_NUMBER };
        }
        else if k.kind >= syn::T_BOOL && k.kind <= syn::T_F64 {
            colour = Colour {
                kind: K_TYPE,
                marks: M_LIBRARY
            };
        }
        else if k.kind >= syn::T_IMPORT && k.kind <= syn::T_SELF {
            colour.kind = K_KEYWORD;
        }
        if colour.kind >= 0 {
            paint(
                w,
                l,
                k.start,
                k.end,
                colour
            );
        }
    }
}

// ---- Differences ----

// The tokens last sent in full, for an answer that says only what changed.
var sent_colours: i64[>..] = [];
var sent_path: u8[>..] = [];
var sent_number: i64 = 0;

fn put_numbers(out: u8[>..]&, numbers: const i64[:]) {
    out.push('[');
    for n, i in numbers {
        if i > 0 {
            out.push(',');
        }
        format(out, n);
    }
    out.push(']');
}

fn put_colours(
    path: const u8[:],
    colours: const i64[:],
    previous: const u8[:],
    out: u8[>..]&
) {
    let known = previous.len > 0 &&
        sent_path == path &&
        previous == str(sent_number);
    format(
        out,
        "{\"resultId\":\"",
        sent_number + 1,
        "\","
    );
    if known {
        let shorter = min(colours.len, sent_colours.len);
        var head = 0;
        while head < shorter && colours[head] == sent_colours[head] {
            head++;
        }
        head -= head % 5;
        var tail = 0;
        while tail < shorter - head &&
            colours[colours.len - 1 - tail] == sent_colours[sent_colours.len - 1 - tail] {
            tail++;
        }
        tail -= tail % 5;
        out.append("\"edits\":[");
        if head + tail < max(colours.len, sent_colours.len) {
            format(
                out,
                "{\"start\":",
                head,
                ",\"deleteCount\":",
                sent_colours.len - head - tail,
                ",\"data\":"
            );
            put_numbers(out, colours[head..colours.len - tail]);
            out.push('}');
        }
        out.append("]}");
    } else {
        out.append("\"data\":");
        put_numbers(out, colours);
        out.push('}');
    }
    sent_number++;
    sent_path.clear();
    sent_path.append(path);
    sent_colours.clear();
    sent_colours.append(colours);
}
