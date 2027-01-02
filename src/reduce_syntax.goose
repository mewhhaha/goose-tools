// `goose-tools syntax-spans`: emit compact JSON describing structural UTF-8
// byte spans [start, end) of a Goose file using the real lexer and parser.
import std;
import os;
import paths;
import syntax.tokens;
import syntax.lexer;
import syntax.parser;
import lsp.text;

const SYNTAX_SPANS_USAGE: const u8[:] = """
    usage: goose-tools syntax-spans [FILE | -]

    Parse a Goose source file (or standard input when omitted or -) with
    src/syntax and print compact JSON describing exact UTF-8 byte spans
    [start, end) of top-level declarations, blocks, statements, control-flow
    constructs, and comma-separated lists.

    Exit status: 0 on JSON output (check "ok" for parse cleanliness), 2 on CLI/IO error.

    """;

const BK_NONE: u8 = 0;
const BK_BLOCK: u8 = 1;
const BK_FN: u8 = 2;
const BK_CONTROL: u8 = 3;
const BK_FUNVAL: u8 = 4;
const BK_EXTERN: u8 = 5;
const BK_VARIANT: u8 = 6;
const BK_OTHER: u8 = 7;
const BK_ENUM: u8 = 8;

struct TokSpan {
    first: i64,
    last: i64
}

struct BranchInfo {
    kind: u8, // 0=if, 1=else_if, 2=else
    else_tok: i64,
    cond_first: i64,
    cond_last: i64,
    open: i64,
    close: i64
}

fn spans_error(
    message: const u8[:],
    detail: const u8[:] = ""
) {
    write_stderr("goose-tools syntax-spans: ");
    write_stderr(message);
    write_stderr(detail);
    write_stderr("\n");
}

fn tok_text(
    src: const u8[:],
    l: const syn::Lexed&,
    idx: i64
) -> const u8[:] {
    if idx < 0 || idx >= l.toks.len { return ""; }
    let t = l.toks[idx];
    return src[t.start..t.end];
}

fn is_matching_bracket(open_kind: u8, close_kind: u8) -> bool {
    if open_kind == syn::T_LPAREN {
        return close_kind == syn::T_RPAREN;
    }
    if open_kind == syn::T_LBRACKET {
        return close_kind == syn::T_RBRACKET;
    }
    if open_kind == syn::T_LCURLY {
        return close_kind == syn::T_RCURLY;
    }
    return false;
}

fn compute_matches(
    l: const syn::Lexed&,
    ntoks: i64,
    match_tok: i64[>..]&
) {
    match_tok.clear();
    match_tok.resize(l.toks.len, -1);
    var stack: i64[>..] = [];
    for i in 0..ntoks {
        let k = l.toks[i].kind;
        if k == syn::T_LPAREN || k == syn::T_LBRACKET || k == syn::T_LCURLY {
            stack.push(i);
        } else if k == syn::T_RPAREN || k == syn::T_RBRACKET || k == syn::T_RCURLY {
            var found = stack.len - 1;
            while found >= 0 && !is_matching_bracket(l.toks[stack[found]].kind, k) {
                found--;
            }
            if found >= 0 {
                let open = stack[found];
                match_tok[open] = i;
                match_tok[i] = open;
                stack.resize(found, 0);
            }
        }
    }
}

fn put_pair(
    out: u8[>..]&,
    a: i64,
    b: i64
) {
    format(
        out,
        "[",
        a,
        ",",
        b,
        "]"
    );
}

fn collect_list_tok_spans(
    l: const syn::Lexed&,
    match_tok: const i64[:],
    open: i64,
    close: i64,
    items: TokSpan[>..]&
) {
    items.clear();
    var p = open + 1;
    var item_start = -1;
    var angle_depth = 0;
    while p < close {
        let t = l.toks[p];
        if angle_depth == 0 && t.kind == syn::T_COMMA {
            if item_start >= 0 {
                items.push(TokSpan {
                    first: item_start,
                    last: p - 1
                });
                item_start = -1;
            }
            p++;
            continue;
        }
        if item_start < 0 {
            item_start = p;
        }
        if (t.roles & syn::R_ANGLE_OPEN) != 0 {
            angle_depth++;
        }
        if (t.roles & syn::R_ANGLE_CLOSE) != 0 {
            angle_depth = max(0, angle_depth - t.closes);
        }
        if (t.kind == syn::T_LPAREN ||
            t.kind == syn::T_LBRACKET ||
            t.kind == syn::T_LCURLY) &&
            match_tok[p] > p &&
            match_tok[p] < close {
            p = match_tok[p] + 1;
            continue;
        }
        p++;
    }
    if item_start >= 0 && close - 1 >= item_start {
        items.push(TokSpan {
            first: item_start,
            last: close - 1
        });
    }
}

const CONTROL_DEPTH_LIMIT: i64 = 512;

recursive fn skip_nested_control(
    l: const syn::Lexed&,
    match_tok: const i64[:],
    p: i64,
    ntoks: i64,
    depth: i64
) -> i64 {
    if depth >= CONTROL_DEPTH_LIMIT || p < 0 || p >= ntoks { return -1; }
    let k = l.toks[p].kind;
    if k == syn::T_IF {
        let open = find_body_curly_d(
            l,
            match_tok,
            p + 1,
            ntoks,
            syn::R_CONTROL,
            depth + 1
        );
        if open < 0 || match_tok[open] <= open { return -1; }
        var close = match_tok[open];
        loop {
            if close + 1 < ntoks && l.toks[close + 1].kind == syn::T_ELSE {
                if close + 2 < ntoks && l.toks[close + 2].kind == syn::T_IF {
                    let nopen = find_body_curly_d(
                        l,
                        match_tok,
                        close + 3,
                        ntoks,
                        syn::R_CONTROL,
                        depth + 1
                    );
                    if nopen < 0 || match_tok[nopen] <= nopen { return -1; }
                    close = match_tok[nopen];
                    continue;
                }
                if close + 2 < ntoks &&
                    l.toks[close + 2].kind == syn::T_LCURLY &&
                    (l.toks[close + 2].roles & syn::R_CONTROL) != 0 &&
                    match_tok[close + 2] > close + 2 {
                    close = match_tok[close + 2];
                }
            }
            break;
        }
        return close + 1;
    }
    if k == syn::T_MATCH {
        let open = find_body_curly_d(
            l,
            match_tok,
            p + 1,
            ntoks,
            syn::R_ARMS,
            depth + 1
        );
        if open < 0 || match_tok[open] <= open { return -1; }
        return match_tok[open] + 1;
    }
    if k == syn::T_WHILE || k == syn::T_FOR {
        let open = find_body_curly_d(
            l,
            match_tok,
            p + 1,
            ntoks,
            syn::R_CONTROL,
            depth + 1
        );
        if open < 0 || match_tok[open] <= open { return -1; }
        return match_tok[open] + 1;
    }
    if k == syn::T_LOOP || k == syn::T_BLOCK {
        if p + 1 < ntoks &&
            l.toks[p + 1].kind == syn::T_LCURLY &&
            match_tok[p + 1] > p + 1 {
            return match_tok[p + 1] + 1;
        }
        return -1;
    }
    if k == syn::T_CONST && p + 1 < ntoks {
        if l.toks[p + 1].kind == syn::T_IF {
            let open = find_body_curly_d(
                l,
                match_tok,
                p + 2,
                ntoks,
                0,
                depth + 1
            );
            if open < 0 || match_tok[open] <= open { return -1; }
            var close = match_tok[open];
            loop {
                if close + 1 < ntoks && l.toks[close + 1].kind == syn::T_ELSE {
                    if close + 3 < ntoks &&
                        l.toks[close + 2].kind == syn::T_CONST &&
                        l.toks[close + 3].kind == syn::T_IF {
                        let nopen = find_body_curly_d(
                            l,
                            match_tok,
                            close + 4,
                            ntoks,
                            0,
                            depth + 1
                        );
                        if nopen < 0 || match_tok[nopen] <= nopen { return -1; }
                        close = match_tok[nopen];
                        continue;
                    }
                    if close + 2 < ntoks &&
                        l.toks[close + 2].kind == syn::T_LCURLY &&
                        match_tok[close + 2] > close + 2 {
                        close = match_tok[close + 2];
                    }
                }
                break;
            }
            return close + 1;
        }
        if l.toks[p + 1].kind == syn::T_FOR {
            let open = find_body_curly_d(
                l,
                match_tok,
                p + 2,
                ntoks,
                0,
                depth + 1
            );
            if open < 0 || match_tok[open] <= open { return -1; }
            return match_tok[open] + 1;
        }
    }
    return -1;
}

recursive fn find_body_curly_d(
    l: const syn::Lexed&,
    match_tok: const i64[:],
    from: i64,
    ntoks: i64,
    required_role: u16,
    depth: i64
) -> i64 {
    if depth >= CONTROL_DEPTH_LIMIT { return -1; }
    var p = from;
    var angle_depth = 0;
    while p < ntoks {
        let t = l.toks[p];
        if angle_depth == 0 && t.kind == syn::T_LCURLY {
            if required_role == 0 || (t.roles & required_role) != 0 {
                return p;
            }
        }
        if angle_depth == 0 && (t.kind == syn::T_SEMI || t.kind == syn::T_RCURLY) {
            return -1;
        }
        if angle_depth == 0 &&
            (t.kind == syn::T_IF ||
                t.kind == syn::T_MATCH ||
                t.kind == syn::T_WHILE ||
                t.kind == syn::T_FOR ||
                t.kind == syn::T_LOOP ||
                t.kind == syn::T_BLOCK ||
                (t.kind == syn::T_CONST &&
                    p + 1 < ntoks &&
                    (l.toks[p + 1].kind == syn::T_IF ||
                        l.toks[p + 1].kind == syn::T_FOR))) {
            let next_p = skip_nested_control(
                l,
                match_tok,
                p,
                ntoks,
                depth
            );
            if next_p <= p { return -1; }
            p = next_p;
            continue;
        }
        if (t.roles & syn::R_ANGLE_OPEN) != 0 {
            angle_depth++;
        }
        if (t.roles & syn::R_ANGLE_CLOSE) != 0 {
            angle_depth = max(0, angle_depth - t.closes);
        }
        if (t.kind == syn::T_LPAREN ||
            t.kind == syn::T_LBRACKET ||
            t.kind == syn::T_LCURLY) &&
            match_tok[p] > p {
            p = match_tok[p] + 1;
            continue;
        }
        p++;
    }
    return -1;
}

fn find_body_curly(
    l: const syn::Lexed&,
    match_tok: const i64[:],
    from: i64,
    ntoks: i64,
    required_role: u16
) -> i64 {
    return find_body_curly_d(
        l,
        match_tok,
        from,
        ntoks,
        required_role,
        0
    );
}

fn find_fatarrow(
    l: const syn::Lexed&,
    match_tok: const i64[:],
    first: i64,
    last: i64
) -> i64 {
    var p = first;
    var angle_depth = 0;
    while p <= last {
        let t = l.toks[p];
        if angle_depth == 0 && t.kind == syn::T_FATARROW {
            return p;
        }
        if (t.roles & syn::R_ANGLE_OPEN) != 0 {
            angle_depth++;
        }
        if (t.roles & syn::R_ANGLE_CLOSE) != 0 {
            angle_depth = max(0, angle_depth - t.closes);
        }
        if (t.kind == syn::T_LPAREN ||
            t.kind == syn::T_LBRACKET ||
            t.kind == syn::T_LCURLY) &&
            match_tok[p] > p &&
            match_tok[p] <= last {
            p = match_tok[p] + 1;
            continue;
        }
        p++;
    }
    return -1;
}

fn decl_qualified_name(
    src: const u8[:],
    l: const syn::Lexed&,
    name_tok: i64
) -> const u8[:] {
    if name_tok < 0 || name_tok >= l.toks.len { return ""; }
    if name_tok >= 2 &&
        l.toks[name_tok - 1].kind == syn::T_COLONCOLON &&
        l.toks[name_tok - 2].kind == syn::T_IDENT {
        return src[l.toks[name_tok - 2].start..l.toks[name_tok].end];
    }
    return tok_text(src, l, name_tok);
}

fn field_item_name(
    src: const u8[:],
    l: const syn::Lexed&,
    first: i64,
    last: i64
) -> const u8[:] {
    var p = first;
    if p <= last && l.toks[p].kind == syn::T_PAD { return ""; }
    if p <= last && (l.toks[p].kind == syn::T_CONST || l.toks[p].kind == syn::T_LET) {
        p++;
    }
    if p <= last && l.toks[p].kind == syn::T_IDENT {
        return tok_text(src, l, p);
    }
    return "";
}

fn emit_field_items(
    out: u8[>..]&,
    src: const u8[:],
    l: const syn::Lexed&,
    match_tok: const i64[:],
    open: i64,
    close: i64,
    bom: i64
) {
    var items: TokSpan[>..] = [];
    collect_list_tok_spans(l, match_tok, open, close, items);
    out.append(",\"fields_inner\":");
    put_pair(out, l.toks[open].end + bom, l.toks[close].start + bom);
    out.append(",\"fields\":[");
    for it, idx in items {
        if idx > 0 {
            out.push(',');
        }
        out.append("{\"name\":");
        put_string(out, field_item_name(src, l, it.first, it.last));
        format(
            out,
            ",\"start\":",
            l.toks[it.first].start + bom,
            ",\"end\":",
            l.toks[it.last].end + bom,
            "}"
        );
    }
    out.push(']');
}

fn find_fn_params_open(
    l: const syn::Lexed&,
    first: i64,
    header: i64
) -> i64 {
    var p = first;
    while p <= header && p < l.toks.len {
        if l.toks[p].kind == syn::T_LPAREN && (l.toks[p].roles & syn::R_PARAMS) != 0 {
            return p;
        }
        p++;
    }
    return -1;
}

fn find_fn_return_span(
    src: const u8[:],
    l: const syn::Lexed&,
    params_close: i64,
    header: i64,
    bom: i64
) -> i64, i64 {
    if params_close < 0 || params_close + 1 > header { return -1, -1; }
    if l.toks[params_close + 1].kind != syn::T_ARROW { return -1, -1; }
    let rt_start_tok = params_close + 2;
    if rt_start_tok > header { return -1, -1; }
    var rt_end_tok = header;
    var p = rt_start_tok;
    while p <= header {
        if l.toks[p].kind == syn::T_IDENT {
            let word = tok_text(src, l, p);
            if word == "yield" || word == "resume" {
                rt_end_tok = p - 1;
                break;
            }
        }
        p++;
    }
    if rt_end_tok < rt_start_tok { return -1, -1; }
    return l.toks[rt_start_tok].start + bom, l.toks[rt_end_tok].end + bom;
}

fn emit_fn_params(
    out: u8[>..]&,
    l: const syn::Lexed&,
    match_tok: const i64[:],
    params_open: i64,
    bom: i64
) {
    if params_open < 0 || match_tok[params_open] < 0 { return; }
    let params_close = match_tok[params_open];
    var items: TokSpan[>..] = [];
    collect_list_tok_spans(l, match_tok, params_open, params_close, items);
    out.append(",\"params_inner\":");
    put_pair(out, l.toks[params_open].end + bom, l.toks[params_close].start + bom);
    out.append(",\"params\":[");
    for it, idx in items {
        if idx > 0 {
            out.push(',');
        }
        format(
            out,
            "{\"start\":",
            l.toks[it.first].start + bom,
            ",\"end\":",
            l.toks[it.last].end + bom,
            "}"
        );
    }
    out.push(']');
}

fn global_kind(
    l: const syn::Lexed&,
    first: i64,
    last: i64
) -> const u8[:] {
    var p = first;
    while p <= last && p < l.toks.len {
        let k = l.toks[p].kind;
        if k == syn::T_CONST || k == syn::T_LET { return "const"; }
        if k == syn::T_VAR { return "var"; }
        p++;
    }
    return "var";
}

fn block_kind_name(k: u8) -> const u8[:] {
    match k {
        BK_BLOCK => "block",
        BK_FN => "fn",
        BK_CONTROL => "control",
        BK_FUNVAL => "funval",
        _ => "other",
    }
}

fn ident_before(
    src: const u8[:],
    l: const syn::Lexed&,
    idx: i64,
    allow_member: bool
) -> const u8[:] {
    var p = idx - 1;
    if p < 0 { return src[..0]; }
    if (l.toks[p].roles & syn::R_ANGLE_CLOSE) != 0 {
        var depth = 0;
        while p >= 0 {
            if (l.toks[p].roles & syn::R_ANGLE_CLOSE) != 0 {
                depth += l.toks[p].closes;
            }
            if (l.toks[p].roles & syn::R_ANGLE_OPEN) != 0 {
                depth--;
                if depth <= 0 {
                    p--;
                    break;
                }
            }
            p--;
        }
    }
    if p < 0 || l.toks[p].kind != syn::T_IDENT { return src[..0]; }
    if !allow_member && p >= 1 && l.toks[p - 1].kind == syn::T_DOT { return src[..0]; }
    return tok_text(src, l, p);
}

fn emit_syntax_spans(raw: const u8[:], out: u8[>..]&) {
    let bom = if starts_with(raw, "\xEF\xBB\xBF") { 3 } else { 0 };
    let src = raw[bom..];
    var l = syn::Lexed {};
    var tree = syn::Tree {};
    syn::lex(src, l);
    syn::parse(src, l, tree);

    let n = l.toks.len;
    let ntoks = max(n - 1, 0);
    var match_tok: i64[>..] = [];
    compute_matches(l, ntoks, match_tok);

    // Map top-level declaration start tokens to their Decl indices.
    var decl_at_first: i64[>..] = [];
    decl_at_first.resize(n, -1);
    var fn_decl_of_block: i64[>..] = [];
    fn_decl_of_block.resize(n, -1);
    var block_kind: u8[>..] = [];
    block_kind.resize(n, BK_NONE);

    for d, di in tree.decls {
        if d.first >= 0 && d.first < ntoks && d.parent < 0 && decl_at_first[d.first] < 0 {
            decl_at_first[d.first] = di;
        }
        if d.kind == syn::D_FUNCTION && d.header >= 0 && d.header + 1 < ntoks {
            let open = d.header + 1;
            if l.toks[open].kind == syn::T_LCURLY && match_tok[open] > open {
                block_kind[open] = BK_FN;
                fn_decl_of_block[open] = di;
            }
        } else if d.kind == syn::D_ENUM && d.header >= 0 && d.header + 1 < ntoks {
            let open = d.header + 1;
            if l.toks[open].kind == syn::T_LCURLY && match_tok[open] > open {
                block_kind[open] = BK_ENUM;
            }
        } else if d.kind == syn::D_VARIANT && d.name >= 0 && d.name + 1 < ntoks && d.last > d.name {
            let open = d.name + 1;
            if l.toks[open].kind == syn::T_LCURLY && match_tok[open] > open {
                block_kind[open] = BK_VARIANT;
            }
        }
    }

    // Collect top-level declaration first tokens.
    var top_firsts: i64[>..] = [];
    for i in 0..ntoks {
        if (l.toks[i].roles & syn::R_DECLARATION) != 0 {
            top_firsts.push(i);
        }
    }

    // Mark extern { ... } blocks so they are not treated as code blocks.
    for first in top_firsts {
        if l.toks[first].kind == syn::T_EXTERN && decl_at_first[first] < 0 {
            let open = if first + 1 < ntoks && l.toks[first + 1].kind == syn::T_STR {
                first + 2
            } else { first + 1 };
            if open < ntoks && l.toks[open].kind == syn::T_LCURLY && match_tok[open] > open {
                block_kind[open] = BK_EXTERN;
            }
        }
    }

    // Classify remaining curly-brace blocks.
    for i in 0..ntoks {
        if l.toks[i].kind != syn::T_LCURLY || match_tok[i] <= i { continue; }
        if block_kind[i] != BK_NONE { continue; }
        let r = l.toks[i].roles;
        if (r & (syn::R_LIST | syn::R_ARMS | syn::R_FIELDS)) != 0 { continue; }
        if (r & syn::R_FUNVAL) != 0 {
            block_kind[i] = BK_FUNVAL;
        } else if (r & syn::R_CONTROL) != 0 {
            block_kind[i] = BK_CONTROL;
        } else if i > 0 &&
            (l.toks[i - 1].kind == syn::T_DEFER ||
                l.toks[i - 1].kind == syn::T_ELSE ||
                l.toks[i - 1].kind == syn::T_BLOCK) {
            block_kind[i] = BK_OTHER;
        } else {
            block_kind[i] = BK_BLOCK;
        }
    }

    // Pre-scan `const if` / `const for` bodies so their blocks are marked BK_OTHER
    // rather than standalone unwrappable blocks.
    for i in 0..ntoks {
        if l.toks[i].kind != syn::T_CONST || i + 1 >= ntoks { continue; }
        if l.toks[i + 1].kind == syn::T_FOR {
            let open = find_body_curly(l, match_tok, i + 2, ntoks, 0);
            if open >= 0 && match_tok[open] > open && block_kind[open] == BK_BLOCK {
                block_kind[open] = BK_OTHER;
            }
        } else if l.toks[i + 1].kind == syn::T_IF {
            let open = find_body_curly(l, match_tok, i + 2, ntoks, 0);
            if open >= 0 && match_tok[open] > open && block_kind[open] == BK_BLOCK {
                block_kind[open] = BK_OTHER;
            }
        }
    }

    // Emit JSON header.
    out.clear();
    out.append("{\"ok\":");
    out.append(if l.diags.len == 0 { "true" } else { "false" });
    format(
        out,
        ",\"errors\":",
        l.diags.len,
        ",\"bytes\":",
        raw.len,
        ",\"decls\":["
    );

    // 1. Top-level declarations.
    var emitted_decls = 0;
    for first, ti in top_firsts {
        let last = if ti + 1 < top_firsts.len { top_firsts[ti + 1] - 1 } else { ntoks - 1 };
        if last < first { continue; }
        if emitted_decls > 0 {
            out.push(',');
        }
        emitted_decls++;

        let di = decl_at_first[first];
        let start_b = l.toks[first].start + bom;
        let end_b = l.toks[last].end + bom;

        if di >= 0 {
            let d = tree.decls[di];
            if d.kind == syn::D_IMPORT {
                out.append("{\"kind\":\"import\",\"name\":");
                var imp_buf: u8[>..] = [];
                if d.name >= 0 && d.header >= d.name && d.header < ntoks {
                    var ip = d.name;
                    while ip <= d.header {
                        if l.toks[ip].kind == syn::T_IDENT {
                            if imp_buf.len > 0 {
                                imp_buf.push('.');
                            }
                            imp_buf.append(tok_text(src, l, ip));
                        }
                        ip++;
                    }
                }
                put_string(out, imp_buf);
                if d.name > first && l.toks[d.name - 1].kind == syn::T_DOT {
                    out.append(",\"relative\":true");
                }
                if d.header + 2 <= last &&
                    l.toks[d.header + 1].kind == syn::T_IDENT &&
                    tok_text(src, l, d.header + 1) == "from" &&
                    l.toks[d.header + 2].kind == syn::T_STR {
                    out.append(",\"source\":");
                    put_string(out, tok_text(src, l, d.header + 2));
                }
                format(
                    out,
                    ",\"start\":",
                    start_b,
                    ",\"end\":",
                    end_b,
                    "}"
                );
            } else if d.kind == syn::D_NAMESPACE {
                out.append("{\"kind\":\"namespace\",\"name\":");
                put_string(out, tok_text(src, l, d.name));
                format(
                    out,
                    ",\"start\":",
                    start_b,
                    ",\"end\":",
                    end_b,
                    "}"
                );
            } else if d.kind == syn::D_ALIAS {
                out.append("{\"kind\":\"type\",\"name\":");
                put_string(out, decl_qualified_name(src, l, d.name));
                format(
                    out,
                    ",\"start\":",
                    start_b,
                    ",\"end\":",
                    end_b,
                    "}"
                );
            } else if d.kind == syn::D_GLOBAL {
                format(
                    out,
                    "{\"kind\":\"",
                    global_kind(l, first, d.name),
                    "\",\"name\":"
                );
                put_string(out, decl_qualified_name(src, l, d.name));
                format(
                    out,
                    ",\"start\":",
                    start_b,
                    ",\"end\":",
                    end_b,
                    "}"
                );
            } else if d.kind == syn::D_STRUCT {
                out.append("{\"kind\":\"struct\",\"name\":");
                put_string(out, decl_qualified_name(src, l, d.name));
                format(
                    out,
                    ",\"start\":",
                    start_b,
                    ",\"end\":",
                    end_b
                );
                let open = d.header + 1;
                if open >= 0 &&
                    open < ntoks &&
                    l.toks[open].kind == syn::T_LCURLY &&
                    match_tok[open] > open {
                    emit_field_items(out, src, l, match_tok, open, match_tok[open], bom);
                }
                out.push('}');
            } else if d.kind == syn::D_ENUM {
                out.append("{\"kind\":\"enum\",\"name\":");
                put_string(out, decl_qualified_name(src, l, d.name));
                format(
                    out,
                    ",\"start\":",
                    start_b,
                    ",\"end\":",
                    end_b
                );
                let open = d.header + 1;
                if open >= 0 &&
                    open < ntoks &&
                    l.toks[open].kind == syn::T_LCURLY &&
                    match_tok[open] > open {
                    let close = match_tok[open];
                    var vitems: TokSpan[>..] = [];
                    collect_list_tok_spans(l, match_tok, open, close, vitems);
                    out.append(",\"variants_inner\":");
                    put_pair(out, l.toks[open].end + bom, l.toks[close].start + bom);
                    out.append(",\"variants\":[");
                    for vit, vi in vitems {
                        if vi > 0 {
                            out.push(',');
                        }
                        out.append("{\"name\":");
                        put_string(out, tok_text(src, l, vit.first));
                        format(
                            out,
                            ",\"start\":",
                            l.toks[vit.first].start + bom,
                            ",\"end\":",
                            l.toks[vit.last].end + bom
                        );
                        if vit.first + 1 <= vit.last &&
                            l.toks[vit.first + 1].kind == syn::T_LCURLY &&
                            match_tok[vit.first + 1] == vit.last {
                            emit_field_items(
                                out,
                                src,
                                l,
                                match_tok,
                                vit.first + 1,
                                vit.last,
                                bom
                            );
                        }
                        out.push('}');
                    }
                    out.push(']');
                }
                out.push('}');
            } else if d.kind == syn::D_FUNCTION {
                let body_open = d.header + 1;
                let has_body = body_open >= 0 &&
                    body_open < ntoks &&
                    l.toks[body_open].kind == syn::T_LCURLY &&
                    match_tok[body_open] > body_open;
                format(
                    out,
                    "{\"kind\":\"",
                    if has_body { "fn" } else { "extern" },
                    "\",\"name\":"
                );
                put_string(out, decl_qualified_name(src, l, d.name));
                format(
                    out,
                    ",\"start\":",
                    start_b,
                    ",\"end\":",
                    end_b
                );
                let params_open = find_fn_params_open(l, first, d.header);
                emit_fn_params(out, l, match_tok, params_open, bom);
                if params_open >= 0 && match_tok[params_open] >= 0 {
                    let rts, rte = find_fn_return_span(
                        src,
                        l,
                        match_tok[params_open],
                        d.header,
                        bom
                    );
                    if rts >= 0 {
                        out.append(",\"return_type\":");
                        put_pair(out, rts, rte);
                    }
                }
                if has_body {
                    let body_close = match_tok[body_open];
                    out.append(",\"body\":");
                    put_pair(out, l.toks[body_open].start + bom, l.toks[body_close].end + bom);
                    out.append(",\"inner\":");
                    put_pair(out, l.toks[body_open].end + bom, l.toks[body_close].start + bom);
                }
                out.push('}');
            } else {
                out.append("{\"kind\":\"other\",\"name\":\"\",\"start\":");
                format(out, start_b, ",\"end\":", end_b, "}");
            }
        } else if l.toks[first].kind == syn::T_NAMESPACE {
            // `namespace alias = target;`
            out.append("{\"kind\":\"namespace\",\"name\":");
            let nname = if first + 1 <= last && l.toks[first + 1].kind == syn::T_IDENT {
                tok_text(src, l, first + 1)
            } else { "" };
            put_string(out, nname);
            format(
                out,
                ",\"start\":",
                start_b,
                ",\"end\":",
                end_b,
                "}"
            );
        } else if l.toks[first].kind == syn::T_EXTERN {
            // `extern ["..."] { fn ...; ... }`
            out.append("{\"kind\":\"extern\",\"name\":\"\",\"start\":");
            format(out, start_b, ",\"end\":", end_b);
            let open = if first + 1 < ntoks && l.toks[first + 1].kind == syn::T_STR {
                first + 2
            } else { first + 1 };
            if open < ntoks && l.toks[open].kind == syn::T_LCURLY && match_tok[open] > open {
                let close = match_tok[open];
                out.append(",\"members\":[");
                var em = 0;
                for d in tree.decls {
                    if d.kind == syn::D_FUNCTION && d.first > open && d.last < close && d.last >= d.first {
                        if em > 0 {
                            out.push(',');
                        }
                        em++;
                        out.append("{\"name\":");
                        put_string(out, decl_qualified_name(src, l, d.name));
                        format(
                            out,
                            ",\"start\":",
                            l.toks[d.first].start + bom,
                            ",\"end\":",
                            l.toks[d.last].end + bom,
                            "}"
                        );
                    }
                }
                out.push(']');
            }
            out.push('}');
        } else {
            out.append("{\"kind\":\"other\",\"name\":\"\",\"start\":");
            format(out, start_b, ",\"end\":", end_b, "}");
        }
    }

    // 2. Code blocks and their direct statements.
    out.append("],\"blocks\":[");
    var emitted_blocks = 0;
    var stmt_starts: i64[>..] = [];
    for i in 0..ntoks {
        let bk = block_kind[i];
        if bk != BK_BLOCK &&
            bk != BK_FN &&
            bk != BK_CONTROL &&
            bk != BK_FUNVAL &&
            bk != BK_OTHER {
            continue;
        }
        let close = match_tok[i];
        if close <= i { continue; }
        if emitted_blocks > 0 {
            out.push(',');
        }
        emitted_blocks++;
        format(
            out,
            "{\"kind\":\"",
            block_kind_name(bk),
            "\",\"start\":",
            l.toks[i].start + bom,
            ",\"end\":",
            l.toks[close].end + bom,
            ",\"inner\":"
        );
        put_pair(out, l.toks[i].end + bom, l.toks[close].start + bom);
        if bk == BK_FN && fn_decl_of_block[i] >= 0 {
            let d = tree.decls[fn_decl_of_block[i]];
            out.append(",\"name\":");
            put_string(out, decl_qualified_name(src, l, d.name));
            let params_open = find_fn_params_open(l, d.first, d.header);
            if params_open >= 0 && match_tok[params_open] >= 0 {
                let rts, rte = find_fn_return_span(src, l, match_tok[params_open], d.header, bom);
                if rts >= 0 {
                    out.append(",\"return_type\":");
                    put_pair(out, rts, rte);
                }
            }
        }
        stmt_starts.clear();
        var p = i + 1;
        while p < close {
            if (l.toks[p].roles & syn::R_STATEMENT) != 0 {
                stmt_starts.push(p);
            }
            let k = l.toks[p].kind;
            if (k == syn::T_LPAREN || k == syn::T_LBRACKET || k == syn::T_LCURLY) &&
                match_tok[p] > p &&
                match_tok[p] < close {
                p = match_tok[p] + 1;
                continue;
            }
            p++;
        }
        out.append(",\"stmts\":[");
        for st, si in stmt_starts {
            let st_end = if si + 1 < stmt_starts.len { stmt_starts[si + 1] - 1 } else { close - 1 };
            if st_end < st { continue; }
            if si > 0 {
                out.push(',');
            }
            format(
                out,
                "{\"start\":",
                l.toks[st].start + bom,
                ",\"end\":",
                l.toks[st_end].end + bom,
                "}"
            );
        }
        out.append("]}");
    }

    // 3. Control-flow constructs.
    out.append("],\"control_flow\":[");
    var emitted_cf = 0;
    var branches: BranchInfo[>..] = [];
    var arm_starts: i64[>..] = [];
    for i in 0..ntoks {
        let k = l.toks[i].kind;
        if k == syn::T_IF {
            // Skip `else if` (part of outer `if`) and `const if` (handled at T_CONST).
            if i > 0 && (l.toks[i - 1].kind == syn::T_ELSE || l.toks[i - 1].kind == syn::T_CONST) {
                continue;
            }
            branches.clear();
            var cur = i;
            var else_tok = -1;
            var bkind: u8 = 0;
            var end_tok = -1;
            loop {
                let open = find_body_curly(l, match_tok, cur + 1, ntoks, syn::R_CONTROL);
                if open < 0 || match_tok[open] <= open { break; }
                let close = match_tok[open];
                branches.push(BranchInfo {
                    kind: bkind,
                    else_tok: else_tok,
                    cond_first: cur + 1,
                    cond_last: open - 1,
                    open: open,
                    close: close
                });
                end_tok = close;
                if close + 1 < ntoks && l.toks[close + 1].kind == syn::T_ELSE {
                    else_tok = close + 1;
                    if close + 2 < ntoks && l.toks[close + 2].kind == syn::T_IF {
                        cur = close + 2;
                        bkind = 1;
                        continue;
                    }
                    if close + 2 < ntoks &&
                        l.toks[close + 2].kind == syn::T_LCURLY &&
                        (l.toks[close + 2].roles & syn::R_CONTROL) != 0 &&
                        match_tok[close + 2] > close + 2 {
                        let eopen = close + 2;
                        let eclose = match_tok[eopen];
                        branches.push(BranchInfo {
                            kind: 2,
                            else_tok: else_tok,
                            cond_first: -1,
                            cond_last: -1,
                            open: eopen,
                            close: eclose
                        });
                        end_tok = eclose;
                    }
                }
                break;
            }
            if branches.len > 0 && end_tok >= i {
                if emitted_cf > 0 {
                    out.push(',');
                }
                emitted_cf++;
                format(
                    out,
                    "{\"kind\":\"if\",\"start\":",
                    l.toks[i].start + bom,
                    ",\"end\":",
                    l.toks[end_tok].end + bom
                );
                let first_b = branches[0];
                if first_b.cond_first <= first_b.cond_last {
                    out.append(",\"cond\":");
                    put_pair(
                        out,
                        l.toks[first_b.cond_first].start + bom,
                        l.toks[first_b.cond_last].end + bom
                    );
                }
                out.append(",\"branches\":[");
                for b, bi in branches {
                    if bi > 0 {
                        out.push(',');
                    }
                    let bname = if b.kind == 0 { "if" } else if b.kind == 1 { "else_if" } else {
                        "else"
                    };
                    format(out, "{\"kind\":\"", bname, "\"");
                    if b.else_tok >= 0 {
                        format(out, ",\"else_start\":", l.toks[b.else_tok].start + bom);
                    }
                    if b.cond_first >= 0 && b.cond_first <= b.cond_last {
                        out.append(",\"cond\":");
                        put_pair(
                            out,
                            l.toks[b.cond_first].start + bom,
                            l.toks[b.cond_last].end + bom
                        );
                    }
                    out.append(",\"body\":");
                    put_pair(out, l.toks[b.open].start + bom, l.toks[b.close].end + bom);
                    out.append(",\"inner\":");
                    put_pair(out, l.toks[b.open].end + bom, l.toks[b.close].start + bom);
                    out.push('}');
                }
                out.append("]}");
            }
        } else if k == syn::T_CONST && i + 1 < ntoks && l.toks[i + 1].kind == syn::T_IF {
            if i > 0 && l.toks[i - 1].kind == syn::T_ELSE { continue; }
            branches.clear();
            var cur = i + 1;
            var else_tok = -1;
            var bkind: u8 = 0;
            var end_tok = -1;
            var is_stmt_cf = true;
            loop {
                let open = find_body_curly(l, match_tok, cur + 1, ntoks, 0);
                if open < 0 || match_tok[open] <= open { break; }
                if (l.toks[open].roles & (syn::R_LIST | syn::R_ARMS)) != 0 {
                    is_stmt_cf = false;
                    break;
                }
                let close = match_tok[open];
                branches.push(BranchInfo {
                    kind: bkind,
                    else_tok: else_tok,
                    cond_first: cur + 1,
                    cond_last: open - 1,
                    open: open,
                    close: close
                });
                end_tok = close;
                if close + 1 < ntoks && l.toks[close + 1].kind == syn::T_ELSE {
                    else_tok = close + 1;
                    if close + 3 < ntoks &&
                        l.toks[close + 2].kind == syn::T_CONST &&
                        l.toks[close + 3].kind == syn::T_IF {
                        cur = close + 3;
                        bkind = 1;
                        continue;
                    }
                    if close + 2 < ntoks &&
                        l.toks[close + 2].kind == syn::T_LCURLY &&
                        (l.toks[close + 2].roles & (syn::R_LIST | syn::R_ARMS)) == 0 &&
                        match_tok[close + 2] > close + 2 {
                        let eopen = close + 2;
                        let eclose = match_tok[eopen];
                        branches.push(BranchInfo {
                            kind: 2,
                            else_tok: else_tok,
                            cond_first: -1,
                            cond_last: -1,
                            open: eopen,
                            close: eclose
                        });
                        end_tok = eclose;
                    }
                }
                break;
            }
            if is_stmt_cf && branches.len > 0 && end_tok >= i {
                if emitted_cf > 0 {
                    out.push(',');
                }
                emitted_cf++;
                format(
                    out,
                    "{\"kind\":\"const_if\",\"start\":",
                    l.toks[i].start + bom,
                    ",\"end\":",
                    l.toks[end_tok].end + bom,
                    ",\"branches\":["
                );
                for b, bi in branches {
                    if bi > 0 {
                        out.push(',');
                    }
                    let bname = if b.kind == 0 { "if" } else if b.kind == 1 { "else_if" } else {
                        "else"
                    };
                    format(out, "{\"kind\":\"", bname, "\"");
                    if b.else_tok >= 0 {
                        format(out, ",\"else_start\":", l.toks[b.else_tok].start + bom);
                    }
                    if b.cond_first >= 0 && b.cond_first <= b.cond_last {
                        out.append(",\"cond\":");
                        put_pair(
                            out,
                            l.toks[b.cond_first].start + bom,
                            l.toks[b.cond_last].end + bom
                        );
                    }
                    out.append(",\"body\":");
                    put_pair(out, l.toks[b.open].start + bom, l.toks[b.close].end + bom);
                    out.append(",\"inner\":");
                    put_pair(out, l.toks[b.open].end + bom, l.toks[b.close].start + bom);
                    out.push('}');
                }
                out.append("]}");
            }
        } else if k == syn::T_WHILE {
            let open = find_body_curly(l, match_tok, i + 1, ntoks, syn::R_CONTROL);
            if open >= 0 && match_tok[open] > open {
                let close = match_tok[open];
                if emitted_cf > 0 {
                    out.push(',');
                }
                emitted_cf++;
                format(
                    out,
                    "{\"kind\":\"while\",\"start\":",
                    l.toks[i].start + bom,
                    ",\"end\":",
                    l.toks[close].end + bom
                );
                if i + 1 <= open - 1 {
                    out.append(",\"cond\":");
                    put_pair(out, l.toks[i + 1].start + bom, l.toks[open - 1].end + bom);
                }
                out.append(",\"body\":");
                put_pair(out, l.toks[open].start + bom, l.toks[close].end + bom);
                out.append(",\"inner\":");
                put_pair(out, l.toks[open].end + bom, l.toks[close].start + bom);
                out.push('}');
            }
        } else if k == syn::T_FOR {
            if i > 0 && l.toks[i - 1].kind == syn::T_CONST {
                // `const for`
                let open = find_body_curly(l, match_tok, i + 1, ntoks, 0);
                if open >= 0 &&
                    match_tok[open] > open &&
                    (l.toks[open].roles & (syn::R_LIST | syn::R_ARMS)) == 0 {
                    let close = match_tok[open];
                    if emitted_cf > 0 {
                        out.push(',');
                    }
                    emitted_cf++;
                    format(
                        out,
                        "{\"kind\":\"const_for\",\"start\":",
                        l.toks[i - 1].start + bom,
                        ",\"end\":",
                        l.toks[close].end + bom,
                        ",\"body\":"
                    );
                    put_pair(out, l.toks[open].start + bom, l.toks[close].end + bom);
                    out.append(",\"inner\":");
                    put_pair(out, l.toks[open].end + bom, l.toks[close].start + bom);
                    out.push('}');
                }
                continue;
            }
            var start_tok = i;
            if start_tok > 0 && l.toks[start_tok - 1].kind == syn::T_SIMD {
                start_tok--;
            }
            if start_tok > 0 &&
                l.toks[start_tok - 1].kind == syn::T_IDENT &&
                tok_text(src, l, start_tok - 1) == "par" {
                start_tok--;
            }
            let open = find_body_curly(l, match_tok, i + 1, ntoks, syn::R_CONTROL);
            if open >= 0 && match_tok[open] > open {
                let close = match_tok[open];
                if emitted_cf > 0 {
                    out.push(',');
                }
                emitted_cf++;
                format(
                    out,
                    "{\"kind\":\"for\",\"start\":",
                    l.toks[start_tok].start + bom,
                    ",\"end\":",
                    l.toks[close].end + bom,
                    ",\"body\":"
                );
                put_pair(out, l.toks[open].start + bom, l.toks[close].end + bom);
                out.append(",\"inner\":");
                put_pair(out, l.toks[open].end + bom, l.toks[close].start + bom);
                out.push('}');
            }
        } else if k == syn::T_LOOP {
            if i + 1 < ntoks &&
                l.toks[i + 1].kind == syn::T_LCURLY &&
                (l.toks[i + 1].roles & syn::R_CONTROL) != 0 &&
                match_tok[i + 1] > i + 1 {
                let open = i + 1;
                let close = match_tok[open];
                if emitted_cf > 0 {
                    out.push(',');
                }
                emitted_cf++;
                format(
                    out,
                    "{\"kind\":\"loop\",\"start\":",
                    l.toks[i].start + bom,
                    ",\"end\":",
                    l.toks[close].end + bom,
                    ",\"body\":"
                );
                put_pair(out, l.toks[open].start + bom, l.toks[close].end + bom);
                out.append(",\"inner\":");
                put_pair(out, l.toks[open].end + bom, l.toks[close].start + bom);
                out.push('}');
            }
        } else if k == syn::T_BLOCK {
            if i + 1 < ntoks && l.toks[i + 1].kind == syn::T_LCURLY && match_tok[i + 1] > i + 1 {
                let open = i + 1;
                let close = match_tok[open];
                if emitted_cf > 0 {
                    out.push(',');
                }
                emitted_cf++;
                format(
                    out,
                    "{\"kind\":\"block\",\"start\":",
                    l.toks[i].start + bom,
                    ",\"end\":",
                    l.toks[close].end + bom,
                    ",\"body\":"
                );
                put_pair(out, l.toks[open].start + bom, l.toks[close].end + bom);
                out.append(",\"inner\":");
                put_pair(out, l.toks[open].end + bom, l.toks[close].start + bom);
                out.push('}');
            }
        } else if k == syn::T_MATCH {
            let open = find_body_curly(l, match_tok, i + 1, ntoks, syn::R_ARMS);
            if open >= 0 && match_tok[open] > open {
                let close = match_tok[open];
                if emitted_cf > 0 {
                    out.push(',');
                }
                emitted_cf++;
                format(
                    out,
                    "{\"kind\":\"match\",\"start\":",
                    l.toks[i].start + bom,
                    ",\"end\":",
                    l.toks[close].end + bom
                );
                if i + 1 <= open - 1 {
                    out.append(",\"scrutinee\":");
                    put_pair(out, l.toks[i + 1].start + bom, l.toks[open - 1].end + bom);
                }
                out.append(",\"arms_inner\":");
                put_pair(out, l.toks[open].end + bom, l.toks[close].start + bom);
                arm_starts.clear();
                var p = open + 1;
                while p < close {
                    if (l.toks[p].roles & syn::R_ARM) != 0 {
                        arm_starts.push(p);
                    }
                    let tk = l.toks[p].kind;
                    if (tk == syn::T_LPAREN || tk == syn::T_LBRACKET || tk == syn::T_LCURLY) &&
                        match_tok[p] > p &&
                        match_tok[p] < close {
                        p = match_tok[p] + 1;
                        continue;
                    }
                    p++;
                }
                out.append(",\"arms\":[");
                var emitted_arms = 0;
                for a, ai in arm_starts {
                    var b = if ai + 1 < arm_starts.len { arm_starts[ai + 1] - 1 } else { close - 1 };
                    if b >= a && l.toks[b].kind == syn::T_COMMA {
                        b--;
                    }
                    if b < a { continue; }
                    if emitted_arms > 0 {
                        out.push(',');
                    }
                    emitted_arms++;
                    format(
                        out,
                        "{\"start\":",
                        l.toks[a].start + bom,
                        ",\"end\":",
                        l.toks[b].end + bom
                    );
                    let arrow = find_fatarrow(l, match_tok, a, b);
                    if arrow >= 0 && arrow < b {
                        out.append(",\"expr\":");
                        put_pair(out, l.toks[arrow + 1].start + bom, l.toks[b].end + bom);
                    }
                    out.push('}');
                }
                out.append("]}");
            }
        }
    }

    // 4. Comma-separated lists: calls, arrays, init lists, params, fields, variants.
    out.append("],\"lists\":[");
    var emitted_lists = 0;
    var items: TokSpan[>..] = [];
    for i in 0..ntoks {
        let t = l.toks[i];
        if (t.roles & syn::R_LIST) == 0 &&
            (t.roles & syn::R_PARAMS) == 0 &&
            (t.roles & syn::R_FIELDS) == 0 {
            continue;
        }
        if (t.roles & syn::R_ARMS) != 0 { continue; }
        let close = match_tok[i];
        if close <= i { continue; }
        var kind: const u8[:] = "";
        var callee: const u8[:] = src[..0];
        var type_name: const u8[:] = src[..0];
        if t.kind == syn::T_LPAREN {
            if (t.roles & syn::R_PARAMS) != 0 {
                kind = "params";
            } else if i > 0 && (l.toks[i - 1].kind == syn::T_FN || l.toks[i - 1].kind == syn::T_ARROW) {
                kind = "type_list";
            } else if i > 0 && l.toks[i - 1].kind == syn::T_AS {
                kind = "yield_variants";
            } else {
                kind = "call_args";
                callee = ident_before(src, l, i, false);
            }
        } else if t.kind == syn::T_LBRACKET {
            kind = "array";
        } else if t.kind == syn::T_LCURLY {
            if block_kind[i] == BK_VARIANT {
                kind = "variant_fields";
            } else if block_kind[i] == BK_ENUM {
                kind = "variants";
            } else if (t.roles & syn::R_FIELDS) != 0 {
                kind = "fields";
            } else {
                kind = "init_list";
                type_name = ident_before(src, l, i, true);
            }
        } else {
            continue;
        }
        collect_list_tok_spans(l, match_tok, i, close, items);
        if emitted_lists > 0 {
            out.push(',');
        }
        emitted_lists++;
        format(
            out,
            "{\"kind\":\"",
            kind,
            "\",\"start\":",
            t.start + bom,
            ",\"end\":",
            l.toks[close].end + bom,
            ",\"inner\":"
        );
        put_pair(out, t.end + bom, l.toks[close].start + bom);
        if callee.len > 0 {
            out.append(",\"callee\":");
            put_string(out, callee);
        }
        if type_name.len > 0 {
            out.append(",\"type_name\":");
            put_string(out, type_name);
        }
        out.append(",\"items\":[");
        for it, idx in items {
            if idx > 0 {
                out.push(',');
            }
            put_pair(out, l.toks[it.first].start + bom, l.toks[it.last].end + bom);
        }
        out.append("]}");
    }
    out.append("]}\n");
}

fn reduce_syntax_main(arguments: u8[:][:]) -> i64 {
    var use_stdin = arguments.len == 0;
    var path_arg: u8[>..] = [];
    var has_path = false;
    for a in arguments {
        if a == "--help" || a == "-h" {
            write_stdout(SYNTAX_SPANS_USAGE);
            return 0;
        }
        if a == "-" {
            if has_path {
                spans_error("- takes no other files");
                return 2;
            }
            use_stdin = true;
            continue;
        }
        if a.len > 1 && a[0] == '-' {
            spans_error("unknown option ", a);
            return 2;
        }
        if has_path || use_stdin {
            spans_error("expected a single file or -");
            return 2;
        }
        path_arg.append(a);
        has_path = true;
    }

    var input: u8[>..] = [];
    if use_stdin {
        read_all_stdin(input);
    } else {
        var resolved: u8[>..] = [];
        if !plain_path(path_arg, resolved) {
            spans_error("the working directory is unknown ($PWD is not set): ", path_arg);
            return 2;
        }
        if is_dir(resolved) || !file_exists(resolved) || !read_file(resolved, input) {
            spans_error("cannot read ", path_arg);
            return 2;
        }
    }

    var out: u8[>..] = [];
    emit_syntax_spans(input, out);
    write_stdout(out);
    return 0;
}
