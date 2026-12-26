// Inlay hints: the types that declarations leave out, and the parameters that
// literal arguments are for.
import std;
import lsp.analysis;
import lsp.describe;
import lsp.lookup;
import lsp.text;

const HINT_LENGTH: i64 = 48;

// Whether the value whose first token is `token` shows its type as it is: a
// literal, a struct's name, or a cast to the end of the statement.
fn shows_type(p: const Program&, token: i64) -> bool {
    var at = token;
    if token_kind(p, at) == T_MINUS {
        at++;
    }
    let k = token_kind(p, at);
    if (k == T_INTLIT ||
        k == T_FLTLIT ||
        k == T_STRLIT ||
        k == T_TRUE ||
        k == T_FALSE) &&
        token_kind(p, at + 1) == T_SEMI { return true; }
    if k == T_IDENT {
        while token_kind(p, at) == T_IDENT &&
            token_kind(p, at + 1) == T_COLONCOLON {
            at += 2;
        }
        let first = p.text[p.tokens[at].start];
        let after = token_kind(p, at + 1);
        if first >= 'A' &&
            first <= 'Z' &&
            (after == T_LCURLY ||
                after == T_LT ||
                after == T_DOT) { return true; }
    }
    at = token;
    while token_kind(p, at) != T_SEMI &&
        token_kind(p, at) != T_LCURLY &&
        token_kind(
            p,
            at
        ) != T_EOF {
        at++;
    }
    return token_kind(p, at) == T_SEMI &&
        (token_kind(p, at - 2) == T_AS ||
            (token_kind(
                p,
                at - 2
            ) == T_NOT && token_kind(p, at - 3) == T_AS));
}

// Whether the name `token` is declared with no type written.
fn untyped(
    p: const Program&,
    token: i64,
    loops: bool&
) -> bool {
    let after = token_kind(p, token + 1);
    var first = token;
    while token_kind(p, first - 1) == T_COMMA &&
        token_kind(p, first - 2) == T_IDENT {
        first -= 2;
    }
    var before = token_kind(p, first - 1);
    if before == T_BITAND {
        before = token_kind(p, first - 2);
    }
    loops = before == T_FOR;
    if loops {
        return after == T_COMMA || after == T_IN;
    }
    if before != T_LET && before != T_VAR && before != T_CONST { return false; }
    if after != T_ASSIGN && after != T_COMMA && after != T_DOTASSIGN { return false; }
    return first != token || after == T_COMMA || !shows_type(p, token + 2);
}

// The hints of `source` in from..to of `text`, the file as the editor has it.
fn put_hints(
    p: Program&,
    source: i64,
    text: const u8[:],
    from: i64,
    to: i64,
    out: u8[>..]&
) {
    let first = p.sources[source].token_start;
    let count = p.sources[source].token_end - first;
    let base = p.sources[source].text_start;
    // By token: the type to show, or the parameter to name. A generic
    // function has a copy for each use, and where they differ there is none.
    var types: i32[>..] = [];
    var names: i32[>..] = [];
    types.resize(count, -1);
    names.resize(count, -1);
    for n in p.nodes {
        let at = n.token - first;
        if at < 0 || at >= count { continue; }
        if (n.kind == N_VARIABLE || n.kind == N_BINDING) && n.type_id >= 0 {
            types[at] = if types[at] == -1 || types[at] == n.type_id { n.type_id } else {
                -2
            };
        } else if n.kind == N_CALL &&
            n.symbol >= 0 &&
            n.symbol < p.symbols.len &&
            (n.flags & F_PROPERTY) == 0 {
            let s: const Symbol& = p.symbols[n.symbol];
            if (s.flags & S_BUILTIN) != 0 ||
                s.node < 0 ||
                p.nodes[s.node].kind != N_FUNCTION { continue; }
            var formal = p.nodes[s.node].first as i64;
            var actual = n.first as i64;
            if formal < 0 || p.nodes[formal].next < 0 { continue; }
            while formal >= 0 && actual >= 0 {
                let a: const Node& = p.nodes[actual];
                let place = a.token - first;
                let literal = a.kind == N_INTEGER ||
                    a.kind == N_BOOL ||
                    a.kind == N_NULL ||
                    a.kind == N_FLOAT;
                if literal &&
                    a.token > n.token &&
                    place < count &&
                    p.nodes[formal].kind == N_PARAM {
                    let name = p.nodes[formal].token;
                    if names[place] == -1 ||
                        (names[place] >= 0 && same_word(
                            p,
                            names[place],
                            name
                        )) {
                        names[place] = name;
                    } else {
                        names[place] = -2;
                    }
                }
                formal = p.nodes[formal].next;
                actual = a.next;
            }
        }
    }
    let edit = find_edit(source_text(p, source), text);
    var c = LineCursor { text: text };
    var some = false;
    out.push('[');
    for i in 0..count {
        if types[i] < 0 && names[i] < 0 { continue; }
        let token = first + i;
        if p.tokens[token].kind != T_IDENT && names[i] < 0 { continue; }
        var label: u8[>..] = [];
        var at = -1;
        if names[i] >= 0 {
            let name = token_text(p, names[i]);
            if name.len < 2 { continue; }
            // Not where the source names it itself.
            let before = token_kind(p, token - 1);
            if before != T_LPAREN && before != T_COMMA { continue; }
            at = carry(edit, p.tokens[token].start - base);
            format(label, name, ":");
        } else {
            var loops = false;
            if !untyped(p, token, loops) || (loops && types[i] == TYPE_I64) {
                continue;
            }
            at = carry(edit, p.tokens[token].end - base);
            label.append(": ");
            put_type(p, types[i], label);
            if label.len > HINT_LENGTH {
                label.resize(HINT_LENGTH, 0);
                label.append("...");
            }
        }
        if at < from || at > to { continue; }
        if some {
            out.push(',');
        }
        some = true;
        out.append("{\"position\":");
        put_position(out, c, at);
        out.append(",\"label\":");
        put_string(out, label);
        out.append(if names[i] >= 0 {
                ",\"kind\":2,\"paddingRight\":true}"
            } else { ",\"kind\":1}" });
    }
    out.push(']');
}
