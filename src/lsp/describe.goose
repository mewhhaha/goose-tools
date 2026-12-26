// Declarations as text: what hover, completion and signature help show.
import std;
import lsp.analysis;
import lsp.lookup;
import frontend.checker_rendering;

fn token_kind(p: const Program&, token: i64) -> i64 {
    return if token >= 0 && token < p.tokens.len { p.tokens[token].kind } else { T_EOF };
}

// The first token of the declaration whose name is `name`.
fn declaration_start(p: const Program&, name: i64) -> i64 {
    let s: const Source& = p.sources[p.tokens[name].source];
    var at = name;
    while at > s.token_start {
        let k = token_kind(p, at - 1);
        if k == T_SEMI ||
            k == T_RCURLY ||
            k == T_LCURLY ||
            k == T_COMMA { break; }
        at--;
    }
    return at;
}

// The last token of a declaration with a body in braces, or before its `;`.
fn declaration_end(
    p: const Program&,
    from: i64,
    header: bool
) -> i64 {
    let s: const Source& = p.sources[p.tokens[from].source];
    var depth = 0;
    var at = from;
    while at < s.token_end {
        let k = token_kind(p, at);
        if k == T_LCURLY || k == T_LAZY_BODY {
            if header && depth == 0 { return at - 1; }
            if k == T_LAZY_BODY { return at; }
            depth++;
        } else if k == T_LPAREN || k == T_LBRACKET {
            depth++;
        } else if k == T_RCURLY || k == T_RPAREN || k == T_RBRACKET {
            depth--;
            if depth == 0 && k == T_RCURLY { return at; }
            if depth < 0 { return at - 1; }
        } else if k == T_SEMI && depth == 0 {
            return at - 1;
        } else if k == T_ASSIGN && depth == 0 && header {
            return at - 1;
        }
        at++;
    }
    return max(from, at - 1);
}

// The text of tokens first..last on one line.
fn put_tokens_text(
    p: const Program&,
    first: i64,
    last: i64,
    out: u8[>..]&
) {
    if first > last { return; }
    var space = false;
    for c in p.text[p.tokens[first].start..p.tokens[last].end] {
        if c == ' ' ||
            c == '\n' ||
            c == '\r' ||
            c == '\t' {
            space = true;
            continue;
        }
        if space {
            out.push(' ');
            space = false;
        }
        out.push(c);
    }
}

fn put_type(
    p: Program&,
    type_id: i64,
    out: u8[>..]&
) {
    if type_id < 0 || type_id >= p.types.len { return; }
    render_type_name(p, type_id, out);
}

// The namespace a source declares, with its `::`.
fn put_namespace(
    p: const Program&,
    source: i64,
    out: u8[>..]&
) {
    let root = p.sources[source].root;
    if root < 0 { return; }
    var d = p.nodes[root].first as i64;
    while d >= 0 {
        let n: const Node& = p.nodes[d];
        if n.kind == N_NAMESPACE {
            // A qualified namespace has its other names after the first.
            var at = n.token as i64;
            if token_kind(p, at) == T_NAMESPACE {
                at++;
            }
            while token_kind(p, at) == T_IDENT {
                out.append(token_text_ro(p, at));
                out.append("::");
                if token_kind(p, at + 1) != T_COLONCOLON { break; }
                at += 2;
            }
            return;
        }
        d = n.next;
    }
}

// The node that declares the name at `token`, or -1.
fn declaring_node(p: const Program&, token: i64) -> i64 {
    if token < 0 { return -1; }
    return token_nodes[token];
}

// The nominal declaration whose member list holds the field or variant `node`.
fn owner_name(
    p: const Program&,
    node: i64,
    out: u8[>..]&
) {
    let token = p.nodes[node].token as i64;
    let s: const Source& = p.sources[p.tokens[token].source];
    var depth = 0;
    var at = token - 1;
    var member: u8[>..] = [];
    while at >= s.token_start {
        let k = token_kind(p, at);
        if k == T_RCURLY || k == T_RPAREN || k == T_RBRACKET {
            depth++;
        }
        else if k == T_LCURLY &&
            depth > 0 ||
            k == T_LPAREN ||
            k == T_LBRACKET {
            depth--;
        }
        else if k == T_LCURLY {
            // The name before this brace, over any generic parameters.
            at--;
            var angles = 0;
            while at > s.token_start {
                let x = token_kind(p, at);
                if x == T_GT {
                    angles++;
                } else if x == T_LT {
                    angles--;
                }
                else if x == T_SHR {
                    angles += 2;
                }
                else if angles == 0 { break; }
                at--;
            }
            if token_kind(p, at) != T_IDENT { return; }
            let before = token_kind(p, at - 1);
            if before == T_STRUCT || before == T_ENUM || before == T_COLONCOLON {
                out.append(token_text_ro(p, at));
                if member.len > 0 {
                    out.push('.');
                    out.append(member);
                }
                return;
            }
            member.clear();
            member.append(token_text_ro(p, at));
        }
        at--;
    }
}

// One line that says what the declaration at `token` is, with the type
// `use_type` where the use has one of its own (a generic function's names).
fn describe(
    p: Program&,
    token: i64,
    use_type: i64,
    out: u8[>..]&
) {
    let node = declaring_node(p, token);
    if node < 0 { return; }
    let n = p.nodes[node];
    let type_id = if use_type >= 0 { use_type } else { n.type_id as i64 };
    let name = token_text(p, token);
    if n.kind == N_FUNCTION {
        put_tokens_text(
            p,
            declaration_start(p, token),
            declaration_end(p, token, true),
            out
        );
    } else if n.kind == N_STRUCT || n.kind == N_ENUM {
        let first = declaration_start(p, token);
        let last = declaration_end(p, token, false);
        let body = p.text[p.tokens[first].start..p.tokens[last].end];
        var lines = 0;
        for c in body {
            if c == '\n' {
                lines++;
            }
        }
        if lines <= 30 {
            out.append(body);
        }
        else {
            put_tokens_text(
                p,
                first,
                declaration_end(p, token, true),
                out
            );
            out.append(" { ... }");
        }
    } else if n.kind == N_ALIAS {
        put_tokens_text(
            p,
            declaration_start(p, token),
            declaration_end(p, token, false),
            out
        );
    } else if n.kind == N_VARIANT {
        owner_name(p, node, out);
        out.push('.');
        if token_kind(p, token + 1) == T_LCURLY {
            put_tokens_text(
                p,
                token,
                declaration_end(p, token, false),
                out
            );
        }
        else {
            out.append(name);
        }
    } else {
        if n.kind == N_FIELD {
            owner_name(p, node, out);
            out.push('.');
        }
        else if n.kind == N_PARAM {
            out.append("(parameter) ");
        }
        else if n.kind == N_VARIABLE {
            out.append(
                if (n.flags & F_VAR) != 0 { "var " } else if (n.flags & F_CONST) != 0 {
                    "const "
                } else { "let " }
            );
        }
        out.append(name);
        if type_id >= 0 {
            out.append(": ");
            put_type(p, type_id, out);
        }
        else if n.kind == N_FIELD || n.kind == N_PARAM {
            let last = declaration_end(p, token, true);
            put_tokens_text(
                p,
                token + 1,
                last,
                out
            );
        }
    }
}

// The `//` lines right above the declaration at `token`, and one after it on
// a field's own line.
fn put_docs(
    p: const Program&,
    token: i64,
    out: u8[>..]&
) {
    let source = p.tokens[token].source;
    let text = source_text(p, source);
    let base = p.sources[source].text_start;
    let node = declaring_node(p, token);
    let first = p.tokens[declaration_start(p, token)].start - base;
    var start = first;
    while start > 0 && text[start - 1] != '\n' {
        start--;
    }
    // Only a declaration that starts its line has the lines above it.
    for c in text[start..first] {
        if c != ' ' && c != '\t' { return; }
    }
    var top = start;
    while top > 0 {
        var line = top - 1;
        while line > 0 && text[line - 1] != '\n' {
            line--;
        }
        var at = line;
        while at < top && (text[at] == ' ' || text[at] == '\t') {
            at++;
        }
        if at + 1 >= top || text[at] != '/' || text[at + 1] != '/' { break; }
        top = line;
    }
    var at = top;
    while at < start {
        while text[at] == ' ' || text[at] == '\t' {
            at++;
        }
        while text[at] == '/' {
            at++;
        }
        if text[at] == ' ' {
            at++;
        }
        while text[at] != '\n' {
            if text[at] != '\r' {
                out.push(text[at]);
            }
            at++;
        }
        at++;
        out.push('\n');
    }
    if node >= 0 &&
        (p.nodes[node].kind == N_FIELD ||
                p.nodes[node].kind == N_VARIANT) {
        var end: i64 = p.tokens[token].end - base;
        while end < text.len && text[end] != '\n' {
            if text[end] == '/' && end + 1 < text.len && text[end + 1] == '/' {
                end += 2;
                while end < text.len && text[end] == ' ' {
                    end++;
                }
                let from = end;
                while end < text.len && text[end] != '\n' && text[end] != '\r' {
                    end++;
                }
                out.append(text[from..end]);
                break;
            }
            end++;
        }
    }
}
