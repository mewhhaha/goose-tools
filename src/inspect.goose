// Shared inspection utilities for `goose-tools expand` and `goose-tools audit`.
import std;
import os;
import fmt;
import lsp.analysis;
import lsp.lookup;
import lsp.text;
import syntax.lexer;
import syntax.parser;
import syntax.format;
import frontend.model;

struct TextSpan {
    start: i64 = 0,
    len: i64 = 0,
}

fn span_push(buf: u8[>..]&, s: const u8[:]) -> TextSpan {
    let start = buf.len;
    buf.append(s);
    return TextSpan {
        start: start,
        len: s.len,
    };
}

fn span_text(buf: const u8[:], sp: TextSpan) -> const u8[:] {
    if sp.len <= 0 { return ""; }
    return buf[sp.start..sp.start + sp.len];
}

// Sanitize compiler-synthetic `#` identifiers (e.g. `frame#`, `coro#`, `result#0`)
// into valid Goose identifiers for readable output and syntax formatting.
fn inspect_clean_ident(raw: const u8[:], out: u8[>..]&) {
    if raw == "frame#" {
        out.append("frame");
        return;
    }
    if raw == "coro#" {
        out.append("coro_state");
        return;
    }
    if raw == "tag#" {
        out.append("tag");
        return;
    }
    if raw == "resumed#" {
        out.append("resumed");
        return;
    }
    if raw == "sub#" {
        out.append("sub_coro");
        return;
    }
    if raw == "y#" {
        out.append("yielded");
        return;
    }
    if raw == "more#" {
        out.append("more");
        return;
    }
    for c in raw {
        if c == '#' {
            out.push('_');
        } else {
            out.push(c);
        }
    }
}

fn inspect_has_hash(s: const u8[:]) -> bool {
    for c in s {
        if c == '#' { return true; }
    }
    return false;
}

// Render a nominal declaration's namespace prefix + name (read-only Program&).
fn inspect_decl_name(
    p: const Program&,
    declaration: i64,
    out: u8[>..]&
) {
    if declaration < 0 || declaration >= p.nodes.len { return; }
    let token = p.nodes[declaration].token as i64;
    if token < 0 || token >= p.tokens.len { return; }
    if token >= 2 && p.tokens[token - 1].kind == T_COLONCOLON {
        let prev = token_text_ro(p, token - 2);
        if prev.len > 0 {
            out.append(prev);
            out.append("::");
        }
    } else {
        let source = p.tokens[token].source as i64;
        if source >= 0 && source < p.sources.len {
            let module = p.sources[source].root;
            if module >= 0 {
                var item = p.nodes[module].first as i64;
                while item >= 0 {
                    if p.nodes[item].kind == N_NAMESPACE &&
                        (p.nodes[item].flags & F_REFERENCE) == 0 {
                        out.append(token_text_ro(p, p.nodes[item].token));
                        out.append("::");
                        break;
                    }
                    item = p.nodes[item].next;
                }
            }
        }
    }
    inspect_clean_ident(token_text_ro(p, token), out);
}

fn inspect_storage_name(
    p: const Program&,
    symbol: i64,
    out: u8[>..]&
) {
    if symbol < 0 || symbol >= p.symbols.len { return; }
    let owner = p.symbols[symbol].component_owner as i64;
    if owner >= 0 && owner < p.symbols.len {
        out.append(token_text_ro(p, p.symbols[owner].name_token));
        out.push('.');
    }
    out.append(token_text_ro(p, p.symbols[symbol].name_token));
}

// Complete read-only type renderer covering all TY_* kinds including TY_EXTENT,
// TY_TUPLE, and TY_FN.
recursive fn inspect_render_type(
    p: const Program&,
    type_id: i64,
    out: u8[>..]&,
    depth: i64 = 0,
    top_const: bool = true
) {
    if type_id < 0 || type_id >= p.types.len || depth > 64 {
        out.append("<unknown>");
        return;
    }
    let t: const Type& = p.types[type_id];
    if (t.flags & TF_LINEAR) != 0 {
        out.append("linear ");
    }
    if top_const && (t.flags & TF_CONST) != 0 {
        out.append("const ");
    }
    if t.kind == TY_INT {
        if t.storage == 1 {
            out.append("varint");
        } else {
            out.push(if (t.flags & TF_UNSIGNED) != 0 { 'u' } else { 'i' });
            out.format(t.count);
        }
        if t.index_type >= 0 && t.pool >= 0 && t.pool < p.symbols.len {
            out.append(if (t.flags & F_BOUND_TYPE) != 0 { " upto " } else { " in " });
            inspect_storage_name(p, t.pool, out);
        }
    } else if t.kind == TY_FLOAT {
        out.push('f');
        out.format(t.count);
    } else if t.kind == TY_BOOL {
        out.append("bool");
    } else if t.kind == TY_VOID {
        out.append("void");
    } else if t.kind == TY_EXTENT {
        out.format(t.count);
    } else if t.kind == TY_STRUCT || t.kind == TY_ENUM {
        if t.pool >= 0 && t.declaration >= 0 && p.nodes[t.declaration].kind == N_VARIANT {
            inspect_render_type(
                p,
                t.pool,
                out,
                depth + 1
            );
            out.push('.');
            out.append(token_text_ro(p, p.nodes[t.declaration].token));
            return;
        }
        inspect_decl_name(p, t.declaration, out);
        var arg = t.arguments as i64;
        if arg >= 0 {
            out.push('<');
        }
        while arg >= 0 {
            inspect_render_type(
                p,
                p.nodes[arg].type_id,
                out,
                depth + 1
            );
            arg = p.nodes[arg].next;
            if arg >= 0 {
                out.append(", ");
            } else {
                out.push('>');
            }
        }
        if t.kind == TY_ENUM && (t.flags & F_VARIABLE_MODE) != 0 {
            out.append("..");
        }
    } else if t.kind == TY_ARRAY || t.kind == TY_SLICE {
        inspect_render_type(
            p,
            t.element,
            out,
            depth + 1
        );
        if t.kind == TY_SLICE {
            out.append("[:]");
        } else if t.array_kind == A_FIXED {
            out.push('[');
            out.format(t.count);
            out.push(']');
        } else if t.array_kind == A_VAR {
            out.push('[');
            if t.length_explicit {
                if t.length_storage == 0 {
                    out.append("varint");
                } else {
                    out.push('u');
                    out.format((t.length_storage as i64) * 8);
                }
            }
            out.push(']');
        } else if t.array_kind == A_LIMITED {
            out.append("[..");
            if t.count >= 0 {
                out.format(t.count);
            }
            out.push(']');
        } else if t.array_kind == A_GROW {
            out.append("[>..]");
        } else {
            out.append("[>..<]");
        }
    } else if t.kind == TY_REF {
        inspect_render_type(
            p,
            t.element,
            out,
            depth + 1
        );
        if t.length_storage >= 0 {
            out.append("&<");
            if t.length_storage == 0 {
                out.append("varint");
            } else {
                out.push('u');
                out.format((t.length_storage as i64) * 8);
            }
            if t.pool >= 0 && t.pool < p.symbols.len {
                out.append(" in ");
                inspect_storage_name(p, t.pool, out);
            }
            out.push('>');
            if (t.flags & TF_OPTIONAL) != 0 {
                out.push('?');
            }
        } else if (t.flags & TF_OPTIONAL) != 0 {
            out.push('?');
        } else {
            out.push('&');
        }
    } else if t.kind == TY_TUPLE {
        var part = t.first as i64;
        var idx = 0;
        while part >= 0 {
            if idx > 0 {
                out.append(", ");
            }
            inspect_render_type(
                p,
                p.nodes[part].type_id,
                out,
                depth + 1
            );
            part = p.nodes[part].next;
            idx++;
        }
    } else if t.kind == TY_FN {
        out.append("fn(");
        var param = t.first as i64;
        var idx = 0;
        while param >= 0 {
            if idx > 0 {
                out.append(", ");
            }
            inspect_render_type(
                p,
                p.nodes[param].type_id,
                out,
                depth + 1
            );
            param = p.nodes[param].next;
            idx++;
        }
        out.push(')');
        if t.element >= 0 && t.element != TYPE_VOID {
            out.append(" -> ");
            if p.types[t.element].kind == TY_TUPLE {
                out.push('(');
                inspect_render_type(
                    p,
                    t.element,
                    out,
                    depth + 1
                );
                out.push(')');
            } else {
                inspect_render_type(
                    p,
                    t.element,
                    out,
                    depth + 1
                );
            }
        }
    } else if t.kind == TY_GENERIC && t.declaration >= 0 {
        out.append(token_text_ro(p, p.nodes[t.declaration].token));
    } else if t.kind == TY_NAME && t.declaration >= 0 {
        inspect_render_type(
            p,
            t.element,
            out,
            depth + 1
        );
        out.push('.');
        out.append(token_text_ro(p, p.nodes[t.declaration].token));
    } else {
        out.append("<unknown>");
    }
}

// Render an unresolved AST type syntax node when `type_id < 0`.
recursive fn inspect_render_syntax_type(
    p: const Program&,
    node: i64,
    out: u8[>..]&,
    depth: i64 = 0
) {
    if node < 0 || node >= p.nodes.len || depth > 64 {
        out.append("<unknown>");
        return;
    }
    let n: const Node& = p.nodes[node];
    if n.type_id >= 0 && n.type_id < p.types.len && p.types[n.type_id].kind != TY_UNKNOWN {
        inspect_render_type(
            p,
            n.type_id,
            out,
            depth + 1
        );
        return;
    }
    if (n.flags & F_LINEAR) != 0 {
        out.append("linear ");
    }
    if (n.flags & TF_CONST) != 0 {
        out.append("const ");
    }
    if n.kind == N_TYPE_NAME {
        if n.left >= 0 {
            inspect_render_syntax_type(
                p,
                n.left,
                out,
                depth + 1
            );
            out.push('.');
            out.append(token_text_ro(p, n.token));
        } else if n.aux > 1 && n.integer >= 0 {
            for k in 0..n.aux as i64 {
                out.append(token_text_ro(p, n.integer + k));
            }
        } else {
            out.append(token_text_ro(p, n.token));
        }
        if n.first >= 0 {
            out.push('<');
            var arg = n.first as i64;
            var idx = 0;
            while arg >= 0 {
                if idx > 0 {
                    out.append(", ");
                }
                inspect_render_syntax_type(
                    p,
                    arg,
                    out,
                    depth + 1
                );
                arg = p.nodes[arg].next;
                idx++;
            }
            out.push('>');
        }
        if (n.flags & F_VARIABLE_MODE) != 0 {
            out.append("..");
        }
    } else if n.kind == N_TYPE_ARRAY {
        inspect_render_syntax_type(
            p,
            n.left,
            out,
            depth + 1
        );
        if n.integer == A_SLICE {
            out.append("[:]");
        } else if n.integer == A_VAR {
            out.push('[');
            if n.third >= 0 {
                out.append(token_text_ro(p, p.nodes[n.third].token));
            }
            out.push(']');
        } else if n.integer == A_GROW {
            out.append("[>..]");
        } else if n.integer == A_GROWSHRINK {
            out.append("[>..<]");
        } else if n.integer == A_LIMITED {
            out.append("[..");
            if n.right >= 0 {
                out.append(token_text_ro(p, p.nodes[n.right].token));
            }
            out.push(']');
        } else {
            out.push('[');
            if n.right >= 0 {
                out.append(token_text_ro(p, p.nodes[n.right].token));
            }
            out.push(']');
        }
    } else if n.kind == N_TYPE_REF {
        inspect_render_syntax_type(
            p,
            n.left,
            out,
            depth + 1
        );
        if n.right >= 0 {
            out.append("&<");
            out.append(token_text_ro(p, p.nodes[n.right].token));
            out.push('>');
            if (n.flags & TF_OPTIONAL) != 0 {
                out.push('?');
            }
        } else if (n.flags & TF_OPTIONAL) != 0 {
            out.push('?');
        } else {
            out.push('&');
        }
    } else if n.kind == N_TYPE_FN {
        out.append("fn(");
        var arg = n.first as i64;
        var idx = 0;
        while arg >= 0 {
            if idx > 0 {
                out.append(", ");
            }
            inspect_render_syntax_type(
                p,
                arg,
                out,
                depth + 1
            );
            arg = p.nodes[arg].next;
            idx++;
        }
        out.push(')');
        if n.left >= 0 {
            out.append(" -> ");
            var ret = n.left as i64;
            var ridx = 0;
            while ret >= 0 {
                if ridx > 0 {
                    out.append(", ");
                }
                inspect_render_syntax_type(
                    p,
                    ret,
                    out,
                    depth + 1
                );
                ret = p.nodes[ret].next;
                ridx++;
            }
        }
    } else {
        out.append(token_text_ro(p, n.token));
    }
}

// Clamped (source, start_byte, end_byte) inside the source file for a token.
fn inspect_token_span(p: const Program&, token: i64) -> i64, i64, i64 {
    if token < 0 || token >= p.tokens.len { return 0, 0, 0; }
    let t: const Token& = p.tokens[token];
    let src = t.source as i64;
    if src < 0 || src >= p.sources.len { return 0, 0, 0; }
    let s: const Source& = p.sources[src];
    let base = s.text_start;
    let text = source_text(p, src);
    var start = t.start - base;
    var end = t.end - base;
    if start < 0 || start > text.len || end < start || end > text.len {
        start = min(line_start(text, (t.line as i64) - 1), text.len);
        end = start;
    }
    return src, start, end;
}

// Scan forward from a `{` token to its matching `}` within the same source.
fn inspect_brace_end(p: const Program&, open_tok: i64) -> i64 {
    if open_tok < 0 || open_tok >= p.tokens.len { return open_tok; }
    let src = p.tokens[open_tok].source as i64;
    if src < 0 || src >= p.sources.len { return open_tok; }
    let limit = p.sources[src].token_end;
    var depth = 0;
    var at = open_tok;
    while at < limit {
        let k = p.tokens[at].kind as i64;
        if k == T_LCURLY || k == T_LAZY_BODY {
            if k == T_LAZY_BODY && depth == 0 { return at; }
            depth++;
        } else if k == T_RCURLY {
            depth--;
            if depth <= 0 { return at; }
        }
        at++;
    }
    return max(open_tok, limit - 1);
}

// Source byte range of a top-level declaration given its name token.
fn inspect_decl_span(p: const Program&, name_tok: i64) -> i64, i64, i64 {
    if name_tok < 0 || name_tok >= p.tokens.len { return 0, 0, 0; }
    let src = p.tokens[name_tok].source as i64;
    if src < 0 || src >= p.sources.len { return 0, 0, 0; }
    let s: const Source& = p.sources[src];
    let text = source_text(p, src);
    if name_tok < s.token_start || name_tok >= s.token_end {
        return inspect_token_span(p, name_tok);
    }
    var first = name_tok;
    while first > s.token_start {
        let k = p.tokens[first - 1].kind as i64;
        if k == T_SEMI || k == T_RCURLY || k == T_LCURLY || k == T_COMMA { break; }
        first--;
    }
    var depth = 0;
    var last = first;
    while last < s.token_end {
        let k = p.tokens[last].kind as i64;
        if k == T_LCURLY || k == T_LAZY_BODY {
            if k == T_LAZY_BODY && depth == 0 { break; }
            depth++;
        } else if k == T_LPAREN || k == T_LBRACKET {
            depth++;
        } else if k == T_RCURLY || k == T_RPAREN || k == T_RBRACKET {
            depth--;
            if depth == 0 && k == T_RCURLY { break; }
            if depth < 0 {
                last = max(first, last - 1);
                break;
            }
        } else if k == T_SEMI && depth == 0 {
            break;
        }
        last++;
    }
    if last >= s.token_end {
        last = max(first, s.token_end - 1);
    }
    let start = max(0, min(p.tokens[first].start - s.text_start, text.len));
    var end = p.tokens[last].end - s.text_start;
    if p.tokens[last].kind == T_LAZY_BODY {
        end = (p.tokens[last].integer) - s.text_start + 1;
    }
    end = max(start, min(end, text.len));
    return src, start, end;
}

// Name a malformed companion `.build` source 0 before printing diagnostics.
fn inspect_name_build_source(p: Program&, entry: const u8[:]) {
    if p.sources.len > 0 && p.sources[0].path_len == 0 && ends_with(entry, ".goose") {
        p.sources[0].path_start = p.text.len;
        p.text.append(entry[..entry.len - 6]);
        p.text.append(".build");
        p.sources[0].path_len = p.text.len - p.sources[0].path_start;
    }
}

// Print front-end diagnostics cleanly on check failure (exit code 2).
fn inspect_print_errors(
    p: const Program&,
    tool: const u8[:],
    json_mode: bool
) {
    utf8_columns = true;
    var out: u8[>..] = [];
    if json_mode {
        out.append("{\"error\":\"check failed\",\"diagnostics\":[");
        for d, i in p.diagnostics {
            if i > 0 {
                out.push(',');
            }
            let src = d.source;
            let path = if src >= 0 && src < p.sources.len { source_path(p, src) } else { "" };
            let text = if src >= 0 && src < p.sources.len { source_text(p, src) } else { "" };
            let base = if src >= 0 && src < p.sources.len { p.sources[src].text_start } else { 0 };
            let start, end = diagnostic_span(text, base, d);
            var c = LineCursor { text: text };
            out.append("{\"path\":");
            put_string(out, path);
            out.append(",\"range\":");
            put_range(
                out,
                c,
                start,
                end
            );
            out.append(",\"message\":");
            put_string(out, p.messages[d.message_start..d.message_start + d.message_len]);
            out.push('}');
        }
        out.append("]}\n");
        write_stdout(out);
        return;
    }
    for d in p.diagnostics {
        out.clear();
        let src = d.source;
        let path = if src >= 0 && src < p.sources.len { source_path(p, src) } else { tool };
        let text = if src >= 0 && src < p.sources.len { source_text(p, src) } else { "" };
        let base = if src >= 0 && src < p.sources.len { p.sources[src].text_start } else { 0 };
        let start, end = diagnostic_span(text, base, d);
        var c = LineCursor { text: text };
        let sc = seek_column(c, start);
        let sl = c.line + 1;
        let ec = seek_column(c, end);
        let el = c.line + 1;
        format(
            out,
            path,
            ":",
            sl,
            ":",
            sc + 1,
            "-",
            el,
            ":",
            ec + 1,
            ": error: ",
            p.messages[d.message_start..d.message_start + d.message_len],
            "\n"
        );
        write_stderr(out);
    }
}

// Format a rendered Goose snippet via `src/syntax/format.goose`.
// For expression/statement fragments, wraps inside a dummy function and unwraps
// cleanly; falls back gracefully to `raw` if formatting fails.
fn inspect_format_snippet(
    raw: const u8[:],
    out: u8[>..]&,
    is_fragment: bool
) {
    out.clear();
    if raw.len == 0 { return; }
    var lexed = syn::Lexed {};
    var tree = syn::Tree {};
    var y = syn::Layout {};
    if !is_fragment {
        syn::lex(raw, lexed);
        syn::parse(raw, lexed, tree);
        if lexed.diags.len == 0 {
            syn::layout(
                raw,
                lexed,
                y,
                out
            );
            return;
        }
    }
    var wrapped: u8[>..] = [];
    wrapped.append("fn __expand_wrap() {\n");
    wrapped.append(raw);
    if raw[raw.len - 1] != '\n' {
        wrapped.push('\n');
    }
    wrapped.append("}\n");
    syn::lex(wrapped, lexed);
    syn::parse(wrapped, lexed, tree);
    if lexed.diags.len == 0 {
        var formatted: u8[>..] = [];
        syn::layout(
            wrapped,
            lexed,
            y,
            formatted
        );
        let prefix = "fn __expand_wrap() {\n";
        let suffix = "}\n";
        if starts_with(formatted, prefix) &&
            ends_with(formatted, suffix) &&
            formatted.len >= prefix.len + suffix.len {
            let inner = formatted[prefix.len..formatted.len - suffix.len];
            var line_start_at = 0;
            while line_start_at < inner.len {
                var line_end = line_start_at;
                while line_end < inner.len && inner[line_end] != '\n' {
                    line_end++;
                }
                let line = inner[line_start_at..line_end];
                if starts_with(line, "    ") {
                    out.append(line[4..]);
                } else {
                    out.append(line);
                }
                out.push('\n');
                line_start_at = line_end + 1;
            }
            return;
        }
    }
    out.append(raw);
    if out.len > 0 && out[out.len - 1] != '\n' {
        out.push('\n');
    }
}

fn inspect_put_pos_text(
    text: const u8[:],
    offset: i64,
    out: u8[>..]&
) {
    utf8_columns = true;
    var c = LineCursor { text: text };
    let col = seek_column(c, offset);
    format(out, c.line + 1, ":", col + 1);
}
