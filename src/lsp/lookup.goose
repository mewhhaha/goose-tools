// What a name in a checked program refers to.
import std;
import lsp.analysis;
import lsp.documents;
import syntax.parser;

// Where a declaration's name is: a file of the program and a token of it.
struct Target {
    source: i64,
    token: i64
}

const NO_TARGET: Target = Target {
    source: -1,
    token: -1
}

;

// Per token of the program, the node that says most about it.
var token_nodes: i32[>..] = [];
// Per token, whether a N_PATTERN node has it. A name there is a variant's.
var token_pattern: bool[>..] = [];

fn node_worth(n: const Node&) -> i64 {
    var w = 0;
    if n.symbol >= 0 {
        w += 4;
    }
    if n.type_id >= 0 {
        w += 2;
    }
    if n.kind == N_NAME || n.kind == N_MEMBER || n.kind == N_CALL {
        w += 1;
    }
    // Declarations say it outright.
    if n.kind == N_VARIABLE ||
        n.kind == N_PARAM ||
        n.kind == N_FUNCTION ||
        n.kind == N_FIELD ||
        n.kind == N_STRUCT ||
        n.kind == N_ENUM ||
        n.kind == N_VARIANT ||
        n.kind == N_ALIAS {
        w += 8;
    }
    return w;
}

fn index_nodes(p: const Program&) {
    lexed_source = -1;
    token_nodes.clear();
    token_nodes.resize(p.tokens.len, -1);
    token_pattern.clear();
    token_pattern.resize(p.tokens.len, false);
    for n, i in p.nodes {
        if n.token < 0 || n.token >= p.tokens.len { continue; }
        if n.kind == N_PATTERN {
            token_pattern[n.token] = true;
            continue;
        }
        if n.kind == N_TYPE_ARG || n.kind == N_EMPTY { continue; }
        let old = token_nodes[n.token];
        if old < 0 || node_worth(n) > node_worth(p.nodes[old]) {
            token_nodes[n.token] = i as i32;
        }
    }
}

fn source_path(p: const Program&, source: i64) -> const u8[:] {
    let s: const Source& = p.sources[source];
    return p.text[s.path_start..s.path_start + s.path_len];
}

fn source_text(p: const Program&, source: i64) -> const u8[:] {
    let s: const Source& = p.sources[source];
    return p.text[s.text_start..s.text_start + s.text_len];
}

fn find_source(p: const Program&, path: const u8[:]) -> i64 {
    for i in p.sources.len {
        if source_path(p, i) == path { return i; }
    }
    return -1;
}

// The identifier at a byte offset of a source's text, or just before it.
fn token_at(
    p: const Program&,
    source: i64,
    offset: i64
) -> i64 {
    let s: const Source& = p.sources[source];
    let at = s.text_start + offset;
    var lo = s.token_start;
    var hi = s.token_end;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if p.tokens[mid].start <= at {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    // lo is the first token that starts past the offset.
    for t in [lo - 1, lo - 2] {
        if t < s.token_start || t >= s.token_end { continue; }
        let k: const Token& = p.tokens[t];
        if k.kind == T_IDENT &&
            k.start <= at &&
            k.end >= at &&
            k.source == source { return t; }
    }
    return -1;
}

// Whether a node calls or names one of the compiler's own functions.
fn is_builtin(p: const Program&, n: const Node&) -> bool {
    return n.symbol >= 0 &&
        n.symbol < p.symbols.len &&
        (n.kind == N_CALL ||
            n.kind == N_NAME) &&
        (p.symbols[n.symbol].flags & S_BUILTIN) != 0;
}

fn target_of(p: const Program&, token: i64) -> Target {
    if token < 0 || token >= p.tokens.len || p.tokens[token].kind != T_IDENT {
        return NO_TARGET;
    }
    return Target {
        source: p.tokens[token].source,
        token: token
    };
}

fn same_word(
    p: const Program&,
    a: i64,
    b: i64
) -> bool {
    if a < 0 || b < 0 { return false; }
    let x: const Token& = p.tokens[a];
    let y: const Token& = p.tokens[b];
    return p.text[x.start..x.end] == p.text[y.start..y.end];
}

// The declaration that the name `token` refers to, by the checker's word.
fn resolve_token(p: const Program&, token: i64) -> Target {
    let at = token_nodes[token];
    if at < 0 { return NO_TARGET; }
    let n: const Node& = p.nodes[at];
    if n.kind == N_FUNCTION ||
        n.kind == N_PARAM ||
        n.kind == N_STRUCT ||
        n.kind == N_FIELD ||
        n.kind == N_ENUM ||
        n.kind == N_VARIANT ||
        n.kind == N_ALIAS ||
        n.kind == N_VARIABLE {
        return target_of(p, token);
    }
    if n.symbol >= 0 {
        // A member, a variant or a field of a literal has the declaring node
        // here, anything else a symbol.
        if n.symbol < p.nodes.len {
            let d: const Node& = p.nodes[n.symbol];
            let member = (d.kind == N_FIELD || d.kind == N_VARIANT) &&
                same_word(
                    p,
                    d.token,
                    token
                );
            if member &&
                (n.kind != N_NAME ||
                    token_pattern[token]) &&
                !(n.kind == N_BINDING &&
                    n.symbol < p.symbols.len &&
                    p.symbols[n.symbol].node == at) {
                return target_of(p, d.token);
            }
        }
        if n.symbol < p.symbols.len {
            let s: const Symbol& = p.symbols[n.symbol];
            if (s.flags & S_BUILTIN) != 0 { return NO_TARGET; }
            if same_word(p, s.name_token, token) {
                return target_of(p, s.name_token);
            }
        }
    }
    if n.type_id >= 0 &&
        (n.kind == N_TYPE_NAME ||
            n.kind == N_RECORD ||
            n.kind == N_NAME ||
            n.kind == N_MEMBER) {
        let t: const Type& = p.types[n.type_id];
        if t.declaration >= 0 &&
            t.declaration < p.nodes.len &&
            same_word(
                p,
                p.nodes[t.declaration].token,
                token
            ) {
            return target_of(p, p.nodes[t.declaration].token);
        }
        if same_word(p, t.name_token, token) {
            return target_of(p, t.name_token);
        }
    }
    return NO_TARGET;
}

// ---- Without the checker's word ----

// The locals and parameters in sight at token `at` of a file, by its tokens.
struct Local {
    token: i32,
    depth: i32
}

fn locals_at(
    l: const syn::Lexed&,
    t: const syn::Tree&,
    at: i64,
    out: Local[>..]&
) {
    out.clear();
    // The innermost top-level function around `at`.
    var first = -1;
    for d in t.decls {
        if d.kind == syn::D_FUNCTION &&
            d.parent < 0 &&
            d.first <= at &&
            (d.last >= at ||
                d.last <= d.header) {
            first = d.first;
        }
    }
    if first < 0 { return; }
    var depth = 0;
    var i = first;
    while i < at {
        let k = l.toks[i].kind;
        if k == syn::T_LCURLY {
            depth++;
            // A block's parameters: { a, b => ... }
            var j = i + 1;
            while l.toks[j].kind == syn::T_IDENT &&
                l.toks[j + 1].kind == syn::T_COMMA {
                j += 2;
            }
            if l.toks[j].kind == syn::T_IDENT &&
                l.toks[j + 1].kind == syn::T_FATARROW {
                for x in i + 1..j + 1 {
                    if l.toks[x].kind == syn::T_IDENT {
                        out.push(Local {
                            token: x as! i32,
                            depth: depth as! i32
                        });
                    }
                }
            }
        } else if k == syn::T_RCURLY {
            depth--;
            while out.len > 0 && out[out.len - 1].depth > depth {
                out.pop();
            }
        } else if k == syn::T_FN {
            var j = i + 1;
            if l.toks[j].kind == syn::T_IDENT {
                out.push(Local {
                    token: j as! i32,
                    depth: depth as! i32
                });
                j++;
            }
            // Parameters are in sight in the body, one level in.
            while j < at &&
                l.toks[j].kind != syn::T_LCURLY &&
                l.toks[j].kind != syn::T_SEMI {
                if l.toks[j].kind == syn::T_IDENT &&
                    l.toks[j + 1].kind == syn::T_COLON &&
                    (l.toks[j - 1].kind == syn::T_LPAREN ||
                        l.toks[j - 1].kind == syn::T_COMMA ||
                        l.toks[j - 1].kind == syn::T_VAR) {
                    out.push(Local {
                        token: j as! i32,
                        depth: (depth + 1) as! i32
                    });
                }
                j++;
            }
            i = j;
            continue;
        } else if k == syn::T_LET || k == syn::T_VAR || k == syn::T_FOR {
            // for a, b in ... { has its names one level in.
            let inner = if k == syn::T_FOR { 1 } else { 0 };
            var j = i + 1;
            var brackets = 0;
            while j < at {
                let x = l.toks[j].kind;
                if x == syn::T_IDENT && brackets == 0 {
                    out.push(Local {
                        token: j as! i32,
                        depth: (depth + inner) as! i32
                    });
                    j++;
                    // Over the type, if it has one.
                    if l.toks[j].kind == syn::T_COLON {
                        while j < at {
                            let y = l.toks[j].kind;
                            if y == syn::T_LBRACKET || y == syn::T_LPAREN || y == syn::T_LT {
                                brackets++;
                            }
                            else if y == syn::T_RBRACKET || y == syn::T_RPAREN || y == syn::T_GT {
                                brackets--;
                            }
                            else if y == syn::T_ASSIGN ||
                                y == syn::T_SEMI ||
                                y == syn::T_IN ||
                                y == syn::T_LCURLY ||
                                (y == syn::T_COMMA &&
                                    brackets <= 0) { break; }
                            j++;
                        }
                        brackets = 0;
                    }
                }
                if l.toks[j].kind != syn::T_COMMA { break; }
                j++;
            }
            i = max(j, i + 1);
            continue;
        }
        i++;
    }
}

// The source that lexed_text holds the tokens of, in the indexed program.
var lexed_source: i64 = -1;
var lexed_text = syn::Lexed {}

;
var lexed_tree = syn::Tree {}

;

// The declaration a name refers to: the checker's word where it has one, and
// otherwise the scopes of the text, as in a generic function nothing calls.
fn resolve_loosely(p: const Program&, token: i64) -> Target {
    let sure = resolve_token(p, token);
    if sure.token >= 0 { return sure; }
    let at = token_nodes[token];
    if at >= 0 && p.nodes[at].symbol >= 0 { return NO_TARGET; } // A builtin.
    let source = p.tokens[token].source as i64;
    let s: const Source& = p.sources[source];
    if token > s.token_start {
        let k = p.tokens[token - 1].kind;
        if k == T_DOT ||
            k == T_COLONCOLON ||
            k == T_IMPORT ||
            k == T_NAMESPACE { return NO_TARGET; }
    }
    let text = source_text(p, source);
    if lexed_source != source {
        var copy: u8[>..] = [];
        copy.append(text);
        syn::lex(copy, lexed_text);
        syn::parse(copy, lexed_text, lexed_tree);
        lexed_source = source;
    }
    let start = p.tokens[token].start - s.text_start;
    var i = 0;
    var hi = lexed_text.toks.len;
    while i < hi {
        let mid = (i + hi) / 2;
        if lexed_text.toks[mid].start < start {
            i = mid + 1;
        } else {
            hi = mid;
        }
    }
    var locals: Local[>..] = [];
    // One past the name, for where it is itself the declaration.
    locals_at(
        lexed_text,
        lexed_tree,
        i + 1,
        locals
    );
    let name = p.text[p.tokens[token].start..p.tokens[token].end];
    while locals.len > 0 {
        let k = lexed_text.toks[locals.pop().token];
        if text[k.start..k.end] == name {
            return target_of(p, token_at(p, source, k.start));
        }
    }
    // A top-level name, if it is the only one.
    var found = -1;
    for o in p.sources.len {
        let root = p.sources[o].root;
        if root < 0 { continue; }
        var d = p.nodes[root].first as i64;
        while d >= 0 {
            let n: const Node& = p.nodes[d];
            if (n.kind == N_FUNCTION ||
                n.kind == N_STRUCT ||
                n.kind == N_ENUM ||
                n.kind == N_ALIAS ||
                n.kind == N_VARIABLE) &&
                same_word(p, n.token, token) {
                if found >= 0 { return NO_TARGET; }
                found = n.token;
            }
            d = n.next;
        }
    }
    return target_of(p, found);
}

// ---- The same place in two versions of a text ----

// Where `offset` of `from` is in `to`, a version of the same text edited in
// one place, or -1 inside the edit.
fn carry_offset(
    from: const u8[:],
    to: const u8[:],
    offset: i64
) -> i64 {
    return carry(find_edit(from, to), offset);
}

// The same for many offsets: how much is alike before the edit, where what is
// alike after it starts, and how far that moved.
struct TextEdit {
    head: i64,
    tail: i64,
    shift: i64
}

fn find_edit(from: const u8[:], to: const u8[:]) -> TextEdit {
    let shorter = min(from.len, to.len);
    var head = 0;
    while head < shorter && from[head] == to[head] {
        head++;
    }
    var tail = 0;
    while tail < shorter - head &&
        from[from.len - 1 - tail] == to[to.len - 1 - tail] {
        tail++;
    }
    return TextEdit {
        head: head,
        tail: from.len - tail,
        shift: to.len - from.len
    };
}

fn carry(e: TextEdit, offset: i64) -> i64 {
    if offset <= e.head { return offset; }
    return if offset >= e.tail { offset + e.shift } else { -1 };
}

// Whether the bytes around `at` are the start and end of one same word.
fn word_around(text: const u8[:], at: i64) -> i64, i64 {
    var start = at;
    var end = at;
    while start > 0 && syn::is_ident(text[start - 1]) {
        start--;
    }
    while end < text.len && syn::is_ident(text[end]) {
        end++;
    }
    return start, end;
}
