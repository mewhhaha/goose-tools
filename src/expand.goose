// `goose-tools expand`: inspect monomorphized generics, evaluated const if/for,
// and lowered coro fn state machines without executing user code.
import std;
import os;
import fmt;
import paths;
import lsp.analysis;
import lsp.lookup;
import lsp.text;
import inspect;
import frontend.model;

const EXPAND_USAGE: const u8[:] = """
    usage: goose-tools expand [--kind all|const|generic|coro] [--filter NAME] [--include-stdlib] [--no-format] [--json] [--stdlib dir] ENTRY.goose

    Inspect compile-time expansions from the embedded Goose front end without
    executing user code.

      --kind KIND       Select expansion kind: all (default), const, generic, coro.
      --filter NAME     Only include expansions whose name contains NAME.
      --include-stdlib  Include expansions originating in the standard library.
      --no-format       Emit raw AST rendering without running the formatter.
      --json            Emit a sorted JSON array of expansion records.
      --stdlib dir      Override the bundled standard library.

    Exit 0 on success, 2 on bad arguments, unreadable input, or check errors.

    """;

const EXPAND_GENERIC: i64 = 0;
const EXPAND_CONST: i64 = 1;
const EXPAND_CORO: i64 = 2;

struct ExpandOptions {
    want_generic: bool = true,
    want_const: bool = true,
    want_coro: bool = true,
    kind_set: bool = false,
    include_stdlib: bool = false,
    no_format: bool = false,
    json: bool = false,
}

struct ExpandItem {
    kind: i64 = 0,
    name: TextSpan = TextSpan {},
    source: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    origin_source: i64 = 0,
    origin_start: i64 = 0,
    origin_end: i64 = 0,
    args_start: i64 = 0,
    args_len: i64 = 0,
    code: TextSpan = TextSpan {},
}

root struct ExpandOut {
    buf: u8[>..] = [],
    arg_spans: TextSpan[>..] = [],
    items: ExpandItem[>..] = [],
}

fn expand_kind_name(kind: i64) -> const u8[:] {
    if kind == EXPAND_GENERIC { return "generic"; }
    if kind == EXPAND_CONST { return "const"; }
    return "coro";
}

// ---- AST -> Goose source pretty-printer ----

fn render_quoted_string(bytes: const u8[:], out: u8[>..]&) {
    out.push('"');
    for c in bytes {
        if c == '\n' {
            out.append("\\n");
        } else if c == '\r' {
            out.append("\\r");
        } else if c == '\t' {
            out.append("\\t");
        } else if c == '\\' {
            out.append("\\\\");
        } else if c == '"' {
            out.append("\\\"");
        } else if c == 0 {
            out.append("\\0");
        } else if c < 32 || c == 127 {
            out.append("\\x");
            out.push("0123456789abcdef"[c >> 4]);
            out.push("0123456789abcdef"[c & 15]);
        } else {
            out.push(c);
        }
    }
    out.push('"');
}

fn render_indent(out: u8[>..]&, depth: i64) {
    let n = min(depth, 32);
    for _ in 0..n {
        out.append("    ");
    }
}

fn binary_op_text(op: i64) -> const u8[:] {
    if op == T_OROR { return "||"; }
    if op == T_ANDAND { return "&&"; }
    if op == T_EQ { return "=="; }
    if op == T_NEQ { return "!="; }
    if op == T_DOTEQ { return ".=="; }
    if op == T_DOTNEQ { return ".!="; }
    if op == T_LT { return "<"; }
    if op == T_GT { return ">"; }
    if op == T_LTEQ { return "<="; }
    if op == T_GTEQ { return ">="; }
    if op == T_BITOR { return "|"; }
    if op == T_XOR { return "^"; }
    if op == T_BITAND { return "&"; }
    if op == T_SHL { return "<<"; }
    if op == T_SHR { return ">>"; }
    if op == T_PLUS { return "+"; }
    if op == T_MINUS { return "-"; }
    if op == T_MUL { return "*"; }
    if op == T_DIV { return "/"; }
    if op == T_MOD { return "%"; }
    return "?";
}

fn binary_op_prec(op: i64) -> i64 {
    if op == T_OROR { return 1; }
    if op == T_ANDAND { return 2; }
    if op == T_EQ || op == T_NEQ || op == T_DOTEQ || op == T_DOTNEQ { return 3; }
    if op == T_LT || op == T_GT || op == T_LTEQ || op == T_GTEQ { return 4; }
    if op == T_BITOR { return 5; }
    if op == T_XOR { return 6; }
    if op == T_BITAND { return 7; }
    if op == T_SHL || op == T_SHR { return 8; }
    if op == T_PLUS || op == T_MINUS { return 9; }
    if op == T_MUL || op == T_DIV || op == T_MOD { return 10; }
    return 11;
}

fn assign_op_text(op: i64) -> const u8[:] {
    if op == T_ASSIGN { return "="; }
    if op == T_DOTASSIGN { return ".="; }
    if op == T_PLUSEQ { return "+="; }
    if op == T_MINUSEQ { return "-="; }
    if op == T_MULEQ { return "*="; }
    if op == T_DIVEQ { return "/="; }
    if op == T_MODEQ { return "%="; }
    if op == T_ANDEQ { return "&="; }
    if op == T_OREQ { return "|="; }
    if op == T_XOREQ { return "^="; }
    if op == T_SHLEQ { return "<<="; }
    if op == T_SHREQ { return ">>="; }
    return "=";
}

fn stmt_needs_semi(kind: i32) -> bool {
    return kind != N_BLOCK &&
        kind != N_IF &&
        kind != N_WHILE &&
        kind != N_FOR &&
        kind != N_LOOP &&
        kind != N_MATCH &&
        kind != N_FUNCTION &&
        kind != N_DEFER &&
        kind != N_EMPTY;
}

// Render a yield point inside a lowered coroutine resume function as valid Goose
// statements showing kept state saves, tag update, suspension, and restore comment.
recursive fn render_coro_yield_stmt(
    p: const Program&,
    node: i64,
    out: u8[>..]&,
    indent: i64,
    coro_inst: i64
) {
    let n: const Node& = p.nodes[node];
    let yi = n.aux as i64;
    if yi < 0 || yi >= p.coro.yields.len {
        render_indent(out, indent);
        out.append("// yield\n");
        return;
    }
    let y: const CoroYield& = p.coro.yields[yi];
    render_indent(out, indent);
    format(out, "// suspend at yield point (state tag = ", y.tag as i64, ")");
    if y.for_call_fn >= 0 && y.for_call_fn < p.nodes.len {
        out.append(" via coro fn ");
        inspect_clean_ident(token_text_ro(p, p.nodes[y.for_call_fn].token), out);
    }
    if y.accepts_len > 0 && coro_inst >= 0 && coro_inst < p.coro.insts.len {
        let rt = p.coro.insts[coro_inst].resume_type as i64;
        if rt >= 0 && rt < p.types.len && p.types[rt].kind == TY_ENUM {
            out.append(" accepting ");
            for ai in 0..y.accepts_len as i64 {
                if ai > 0 {
                    out.append(", ");
                }
                let want = p.coro.accepts[y.accepts_start + ai] as i64;
                var v = p.types[rt].first as i64;
                while v >= 0 {
                    if p.nodes[v].integer == want {
                        out.append(token_text_ro(p, p.nodes[v].token));
                        break;
                    }
                    v = p.nodes[v].next;
                }
            }
        }
    }
    out.push('\n');
    let kstart = y.kept_start as i64;
    let klen = y.kept_len as i64;
    for ki in kstart..kstart + klen {
        let kp: const CoroKept& = p.coro.kept[ki];
        if kp.store_node >= 0 {
            render_stmt(
                p,
                kp.store_node,
                out,
                indent,
                coro_inst,
                false
            );
        }
    }
    render_indent(out, indent);
    format(out, "frame.coro_state.tag = ", y.tag as i64, ";\n");
    render_indent(out, indent);
    if n.left >= 0 {
        out.append("return ");
        render_expr(
            p,
            n.left,
            out,
            indent,
            0,
            coro_inst
        );
        out.append(", true;\n");
    } else {
        out.append("return true;\n");
    }
    if klen > 0 {
        render_indent(out, indent);
        format(out, "// resume at tag == ", y.tag as i64, ": restore ");
        var shown = 0;
        for ki in kstart..kstart + klen {
            let kp: const CoroKept& = p.coro.kept[ki];
            if kp.load_node < 0 || kp.sym < 0 || kp.sym >= p.symbols.len { continue; }
            if shown > 0 {
                out.append(", ");
            }
            inspect_clean_ident(token_text_ro(p, p.symbols[kp.sym].name_token), out);
            out.append(" = ");
            render_expr(
                p,
                kp.load_node,
                out,
                indent,
                0,
                coro_inst
            );
            shown++;
        }
        if shown == 0 {
            out.append("(var parameters reloaded in prologue)");
        }
        out.push('\n');
    }
}

// Render an expression-position yield inside a lowered coroutine resume function.
recursive fn render_coro_yield_expr(
    p: const Program&,
    node: i64,
    out: u8[>..]&,
    indent: i64,
    coro_inst: i64
) {
    let n: const Node& = p.nodes[node];
    let yi = n.aux as i64;
    out.append("{\n");
    render_coro_yield_stmt(
        p,
        node,
        out,
        indent + 1,
        coro_inst
    );
    if yi >= 0 && yi < p.coro.yields.len && p.coro.yields[yi].resumed_sym >= 0 {
        render_indent(out, indent + 1);
        out.append("resumed\n");
    }
    render_indent(out, indent);
    out.push('}');
}

recursive fn render_name_node(p: const Program&, node: i64, out: u8[>..]&) {
    let n: const Node& = p.nodes[node];
    if n.aux > 1 && n.integer >= 0 && n.integer + n.aux <= p.tokens.len {
        var ok = true;
        for k in 0..n.aux as i64 {
            let tk = p.tokens[n.integer + k].kind as i64;
            if tk != T_IDENT && tk != T_COLONCOLON {
                ok = false;
                break;
            }
        }
        if ok {
            for k in 0..n.aux as i64 {
                inspect_clean_ident(token_text_ro(p, n.integer + k), out);
            }
            return;
        }
    }
    if n.token >= 0 && n.token < p.tokens.len {
        let raw = token_text_ro(p, n.token);
        if raw == "resume" || raw == "result" {
            out.append(raw);
            return;
        }
    }
    if n.symbol >= 0 && n.symbol < p.symbols.len {
        let st = p.symbols[n.symbol].name_token as i64;
        if st >= 0 && st < p.tokens.len {
            let sraw = token_text_ro(p, st);
            if sraw.len > 0 {
                inspect_clean_ident(sraw, out);
                return;
            }
        }
    }
    if n.token >= 0 && n.token < p.tokens.len {
        let raw = token_text_ro(p, n.token);
        if raw.len > 0 {
            inspect_clean_ident(raw, out);
        }
    }
}

recursive fn render_pattern(
    p: const Program&,
    node: i64,
    out: u8[>..]&,
    indent: i64,
    coro_inst: i64
) {
    if node < 0 || node >= p.nodes.len { return; }
    let pat: const Node& = p.nodes[node];
    if (pat.flags & F_DEFAULT) != 0 {
        out.push('_');
        return;
    }
    var item = pat.first as i64;
    var idx = 0;
    while item >= 0 {
        if idx > 0 {
            out.append(", ");
        }
        let it: const Node& = p.nodes[item];
        var printed_variant = false;
        if it.symbol >= 0 && it.symbol < p.nodes.len && p.nodes[it.symbol].kind == N_VARIANT {
            out.append(token_text_ro(p, p.nodes[it.symbol].token));
            printed_variant = true;
        } else if it.kind == N_INTEGER &&
            it.type_id >= 0 &&
            it.type_id < p.types.len &&
            p.types[it.type_id].kind == TY_ENUM {
            var v = p.types[it.type_id].first as i64;
            while v >= 0 {
                if p.nodes[v].integer == it.integer {
                    out.append(token_text_ro(p, p.nodes[v].token));
                    printed_variant = true;
                    break;
                }
                v = p.nodes[v].next;
            }
        }
        if !printed_variant {
            render_expr(
                p,
                item,
                out,
                indent,
                0,
                coro_inst
            );
        }
        item = p.nodes[item].next;
        idx++;
    }
    if pat.left >= 0 {
        let b: const Node& = p.nodes[pat.left];
        out.push(' ');
        if (b.flags & F_REFERENCE) != 0 {
            out.push('&');
        }
        inspect_clean_ident(token_text_ro(p, b.token), out);
    }
}

recursive fn render_expr(
    p: const Program&,
    node: i64,
    out: u8[>..]&,
    indent: i64,
    parent_prec: i64,
    coro_inst: i64
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    let k = n.kind;
    if k == N_RESULT {
        render_expr(
            p,
            n.left,
            out,
            indent,
            parent_prec,
            coro_inst
        );
        return;
    }
    if k == N_INTEGER {
        if (n.flags & F_UNSIGNED) != 0 {
            out.format(n.integer as! u64);
        } else {
            out.format(n.integer);
        }
        return;
    }
    if k == N_FLOAT {
        if n.token >= 0 && n.token < p.tokens.len && p.tokens[n.token].kind == T_FLTLIT {
            let txt = token_text_ro(p, n.token);
            if txt.len > 0 {
                out.append(txt);
                return;
            }
        }
        out.format(node_float(n));
        return;
    }
    if k == N_STRING {
        if n.token >= 0 && n.token < p.tokens.len {
            let t: const Token& = p.tokens[n.token];
            if t.text_start >= 0 && (t.text_start as i64) + t.text_len <= p.text.len {
                render_quoted_string(p.text[t.text_start..t.text_start + t.text_len], out);
                return;
            }
        }
        out.append("\"\"");
        return;
    }
    if k == N_BOOL {
        out.append(if n.integer != 0 { "true" } else { "false" });
        return;
    }
    if k == N_NULL {
        out.append("null");
        return;
    }
    if k == N_SELF {
        out.append("self");
        return;
    }
    if k == N_NAME {
        render_name_node(p, node, out);
        if n.first >= 0 {
            out.push('<');
            var ta = n.first as i64;
            var idx = 0;
            while ta >= 0 {
                if idx > 0 {
                    out.append(", ");
                }
                inspect_render_syntax_type(p, ta, out);
                ta = p.nodes[ta].next;
                idx++;
            }
            out.push('>');
        }
        return;
    }
    if k == N_UNARY {
        if n.integer == T_MUL {
            // Auto-deref inserted by checker; Goose source has implicit deref.
            render_expr(
                p,
                n.left,
                out,
                indent,
                parent_prec,
                coro_inst
            );
            return;
        }
        let need_paren = parent_prec > 11;
        if need_paren {
            out.push('(');
        }
        if n.integer == T_MINUS {
            out.push('-');
        } else if n.integer == T_NOT {
            out.push('!');
        } else if n.integer == T_BITNOT {
            out.push('~');
        } else if n.integer == T_BITAND {
            out.push('&');
        }
        render_expr(
            p,
            n.left,
            out,
            indent,
            11,
            coro_inst
        );
        if need_paren {
            out.push(')');
        }
        return;
    }
    if k == N_BINARY {
        let prec = binary_op_prec(n.integer);
        let need_paren = prec < parent_prec;
        if need_paren {
            out.push('(');
        }
        render_expr(
            p,
            n.left,
            out,
            indent,
            prec,
            coro_inst
        );
        out.push(' ');
        out.append(binary_op_text(n.integer));
        out.push(' ');
        render_expr(
            p,
            n.right,
            out,
            indent,
            prec + 1,
            coro_inst
        );
        if need_paren {
            out.push(')');
        }
        return;
    }
    if k == N_CAST {
        if (n.flags & F_SYNTHETIC) != 0 && (n.flags & F_UNSIGNED) == 0 && n.left >= 0 {
            render_expr(
                p,
                n.left,
                out,
                indent,
                parent_prec,
                coro_inst
            );
            return;
        }
        let need_paren = parent_prec > 11;
        if need_paren {
            out.push('(');
        }
        render_expr(
            p,
            n.left,
            out,
            indent,
            11,
            coro_inst
        );
        out.append(if (n.flags & F_UNSIGNED) != 0 { " as! " } else { " as " });
        if n.type_id >= 0 && n.type_id < p.types.len && p.types[n.type_id].kind != TY_UNKNOWN {
            inspect_render_type(p, n.type_id, out);
        } else {
            inspect_render_syntax_type(p, n.right, out);
        }
        if need_paren {
            out.push(')');
        }
        return;
    }
    if k == N_MEMBER {
        render_expr(
            p,
            n.left,
            out,
            indent,
            11,
            coro_inst
        );
        out.push('.');
        inspect_clean_ident(token_text_ro(p, n.token), out);
        return;
    }
    if k == N_INDEX {
        render_expr(
            p,
            n.left,
            out,
            indent,
            11,
            coro_inst
        );
        out.push('[');
        render_expr(
            p,
            n.right,
            out,
            indent,
            0,
            coro_inst
        );
        out.push(']');
        return;
    }
    if k == N_SLICE {
        render_expr(
            p,
            n.left,
            out,
            indent,
            11,
            coro_inst
        );
        out.push('[');
        if n.right >= 0 {
            if (n.flags & F_FROM_END) != 0 {
                out.push('^');
            }
            render_expr(
                p,
                n.right,
                out,
                indent,
                0,
                coro_inst
            );
        }
        out.append("..");
        if n.third >= 0 {
            if (n.flags & F_TO_END) != 0 {
                out.push('^');
            }
            render_expr(
                p,
                n.third,
                out,
                indent,
                0,
                coro_inst
            );
        }
        out.push(']');
        return;
    }
    if k == N_RANGE {
        render_expr(
            p,
            n.left,
            out,
            indent,
            1,
            coro_inst
        );
        out.append("..");
        render_expr(
            p,
            n.right,
            out,
            indent,
            1,
            coro_inst
        );
        return;
    }
    if k == N_CALL {
        if n.left >= 0 {
            render_expr(
                p,
                n.left,
                out,
                indent,
                11,
                coro_inst
            );
        } else if n.symbol >= 0 && n.symbol < p.symbols.len {
            inspect_clean_ident(token_text_ro(p, p.symbols[n.symbol].name_token), out);
        } else {
            inspect_clean_ident(token_text_ro(p, n.token), out);
        }
        out.push('(');
        var arg = n.first as i64;
        var idx = 0;
        while arg >= 0 {
            if idx > 0 {
                out.append(", ");
            }
            render_expr(
                p,
                arg,
                out,
                indent,
                0,
                coro_inst
            );
            arg = p.nodes[arg].next;
            idx++;
        }
        out.push(')');
        if (n.flags & F_DISPATCH) == 0 && n.third >= 0 {
            out.push(' ');
            render_expr(
                p,
                n.third,
                out,
                indent,
                0,
                coro_inst
            );
        }
        return;
    }
    if k == N_FUNCTION_VALUE {
        out.append("{\n");
        if (n.flags & F_EXPLICIT_PARAMS) != 0 && n.first >= 0 {
            render_indent(out, indent + 1);
            var pm = n.first as i64;
            var pi = 0;
            while pm >= 0 {
                if pi > 0 {
                    out.append(", ");
                }
                if (p.nodes[pm].flags & F_VAR) != 0 {
                    out.append("var ");
                }
                inspect_clean_ident(token_text_ro(p, p.nodes[pm].token), out);
                pm = p.nodes[pm].next;
                pi++;
            }
            out.append(" =>\n");
        }
        render_block_body(
            p,
            n.right,
            out,
            indent + 1,
            coro_inst
        );
        render_indent(out, indent);
        out.push('}');
        return;
    }
    if k == N_ARRAY {
        out.push('[');
        if n.third >= 0 {
            out.append("..");
            render_expr(
                p,
                n.third,
                out,
                indent,
                0,
                coro_inst
            );
        } else {
            var item = n.first as i64;
            var idx = 0;
            while item >= 0 {
                if idx > 0 {
                    out.append(", ");
                }
                render_expr(
                    p,
                    item,
                    out,
                    indent,
                    0,
                    coro_inst
                );
                item = p.nodes[item].next;
                idx++;
            }
        }
        out.push(']');
        return;
    }
    if k == N_FILL {
        out.push('[');
        render_expr(
            p,
            n.first,
            out,
            indent,
            0,
            coro_inst
        );
        out.append("; ");
        render_expr(
            p,
            n.right,
            out,
            indent,
            0,
            coro_inst
        );
        out.push(']');
        return;
    }
    if k == N_RECORD {
        var variant_no_payload = false;
        if n.type_id >= 0 && n.type_id < p.types.len && p.types[n.type_id].kind != TY_UNKNOWN {
            inspect_render_type(
                p,
                n.type_id,
                out,
                0,
                false
            );
            if p.types[n.type_id].kind == TY_ENUM &&
                n.symbol >= 0 &&
                n.symbol < p.nodes.len &&
                p.nodes[n.symbol].kind == N_VARIANT {
                out.push('.');
                out.append(token_text_ro(p, p.nodes[n.symbol].token));
                if n.first < 0 && (p.nodes[n.symbol].flags & F_EXPLICIT_PARAMS) == 0 {
                    variant_no_payload = true;
                }
            }
        } else if n.left >= 0 {
            inspect_render_syntax_type(p, n.left, out);
        }
        if variant_no_payload { return; }
        out.append(" {");
        var fld = n.first as i64;
        var idx = 0;
        while fld >= 0 {
            if idx > 0 {
                out.append(", ");
            } else {
                out.push(' ');
            }
            let b: const Node& = p.nodes[fld];
            if b.token >= 0 && b.token < p.tokens.len && p.tokens[b.token].kind == T_IDENT {
                inspect_clean_ident(token_text_ro(p, b.token), out);
                out.append(": ");
            }
            render_expr(
                p,
                b.right,
                out,
                indent,
                0,
                coro_inst
            );
            fld = b.next;
            idx++;
        }
        if (n.flags & F_DEFAULT) != 0 {
            if idx > 0 {
                out.append(", ..");
            } else {
                out.append(" ..");
            }
            idx++;
        }
        if idx > 0 {
            out.push(' ');
        }
        out.push('}');
        return;
    }
    if k == N_TUPLE {
        var part = n.first as i64;
        var idx = 0;
        while part >= 0 {
            if idx > 0 {
                out.append(", ");
            }
            render_expr(
                p,
                part,
                out,
                indent,
                0,
                coro_inst
            );
            part = p.nodes[part].next;
            idx++;
        }
        return;
    }
    if k == N_IF {
        out.append("if ");
        render_expr(
            p,
            n.left,
            out,
            indent,
            0,
            coro_inst
        );
        out.push(' ');
        render_block(
            p,
            n.right,
            out,
            indent,
            coro_inst
        );
        if n.third >= 0 {
            out.append(" else ");
            if p.nodes[n.third].kind == N_IF {
                render_expr(
                    p,
                    n.third,
                    out,
                    indent,
                    0,
                    coro_inst
                );
            } else {
                render_block(
                    p,
                    n.third,
                    out,
                    indent,
                    coro_inst
                );
            }
        }
        return;
    }
    if k == N_MATCH {
        out.append("match ");
        render_expr(
            p,
            n.left,
            out,
            indent,
            0,
            coro_inst
        );
        out.append(" {\n");
        var arm = n.first as i64;
        while arm >= 0 {
            let a: const Node& = p.nodes[arm];
            render_indent(out, indent + 1);
            render_pattern(
                p,
                a.left,
                out,
                indent + 1,
                coro_inst
            );
            out.append(" => ");
            render_expr(
                p,
                a.right,
                out,
                indent + 1,
                0,
                coro_inst
            );
            out.append(",\n");
            arm = a.next;
        }
        render_indent(out, indent);
        out.push('}');
        return;
    }
    if k == N_BLOCK {
        if (n.flags & F_EARLY) != 0 {
            out.append("block ");
        }
        render_block(
            p,
            node,
            out,
            indent,
            coro_inst
        );
        return;
    }
    if k == N_WHILE {
        out.append("while ");
        render_expr(
            p,
            n.left,
            out,
            indent,
            0,
            coro_inst
        );
        out.push(' ');
        render_block(
            p,
            n.right,
            out,
            indent,
            coro_inst
        );
        return;
    }
    if k == N_LOOP {
        out.append("loop ");
        render_block(
            p,
            n.right,
            out,
            indent,
            coro_inst
        );
        return;
    }
    if k == N_FOR {
        out.append("for ");
        var b = n.first as i64;
        var bi = 0;
        while b >= 0 {
            if bi > 0 {
                out.append(", ");
            }
            if (p.nodes[b].flags & F_REFERENCE) != 0 {
                out.push('&');
            }
            inspect_clean_ident(token_text_ro(p, p.nodes[b].token), out);
            b = p.nodes[b].next;
            bi++;
        }
        out.append(" in ");
        render_expr(
            p,
            n.left,
            out,
            indent,
            0,
            coro_inst
        );
        out.push(' ');
        render_block(
            p,
            n.right,
            out,
            indent,
            coro_inst
        );
        return;
    }
    if k == N_RETURN {
        out.append("return");
        var rv = n.first as i64;
        var ri = 0;
        while rv >= 0 {
            out.append(if ri == 0 { " " } else { ", " });
            render_expr(
                p,
                rv,
                out,
                indent,
                0,
                coro_inst
            );
            rv = p.nodes[rv].next;
            ri++;
        }
        if n.left >= 0 {
            out.append(" from ");
            render_name_node(p, n.left, out);
        }
        return;
    }
    if k == N_BREAK {
        out.append("break");
        if n.left >= 0 {
            out.push(' ');
            render_expr(
                p,
                n.left,
                out,
                indent,
                0,
                coro_inst
            );
        }
        return;
    }
    if k == N_CONTINUE {
        out.append("continue");
        return;
    }
    if k == N_YIELD {
        if coro_inst >= 0 {
            render_coro_yield_expr(
                p,
                node,
                out,
                indent,
                coro_inst
            );
            return;
        }
        out.append("yield");
        if n.left >= 0 {
            out.push(' ');
            render_expr(
                p,
                n.left,
                out,
                indent,
                0,
                coro_inst
            );
        }
        return;
    }
    if k == N_TYPE_NAME || k == N_TYPE_ARRAY || k == N_TYPE_REF || k == N_TYPE_FN {
        inspect_render_syntax_type(p, node, out);
    }
}

recursive fn render_block_body(
    p: const Program&,
    blk: i64,
    out: u8[>..]&,
    indent: i64,
    coro_inst: i64
) {
    if blk < 0 || blk >= p.nodes.len { return; }
    var st = p.nodes[blk].first as i64;
    while st >= 0 {
        let is_tail = (p.nodes[st].flags & F_TAIL) != 0;
        render_stmt(
            p,
            st,
            out,
            indent,
            coro_inst,
            is_tail
        );
        st = p.nodes[st].next;
    }
}

recursive fn render_block(
    p: const Program&,
    blk: i64,
    out: u8[>..]&,
    indent: i64,
    coro_inst: i64
) {
    if blk < 0 || blk >= p.nodes.len {
        out.append("{}");
        return;
    }
    if p.nodes[blk].first < 0 {
        out.append("{}");
        return;
    }
    out.append("{\n");
    render_block_body(
        p,
        blk,
        out,
        indent + 1,
        coro_inst
    );
    render_indent(out, indent);
    out.push('}');
}

recursive fn render_stmt(
    p: const Program&,
    node: i64,
    out: u8[>..]&,
    indent: i64,
    coro_inst: i64,
    is_tail: bool
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    let k = n.kind;
    if k == N_EMPTY { return; }

    if k == N_RETURN &&
        coro_inst >= 0 &&
        ((n.flags & F_CORO) != 0 || (n.flags & F_IMPLICIT_RETURN) != 0) {
        if (n.flags & F_CORO) != 0 {
            var st = n.first as i64;
            while st >= 0 {
                render_stmt(
                    p,
                    st,
                    out,
                    indent,
                    coro_inst,
                    false
                );
                st = p.nodes[st].next;
            }
        }
        render_indent(out, indent);
        out.append("frame.coro_state.tag = 1;\n");
        render_indent(out, indent);
        let yt = p.coro.insts[coro_inst].yield_type as i64;
        if yt >= 0 {
            out.append("return default<");
            inspect_render_type(p, yt, out);
            out.append(">(), false;\n");
        } else {
            out.append("return false;\n");
        }
        return;
    }

    if k == N_RETURN && (n.flags & F_IMPLICIT_RETURN) != 0 && n.first < 0 {
        return;
    }

    if k == N_YIELD && coro_inst >= 0 && !is_tail {
        render_coro_yield_stmt(
            p,
            node,
            out,
            indent,
            coro_inst
        );
        return;
    }

    if k == N_FUNCTION {
        render_indent(out, indent);
        render_function_decl(
            p,
            node,
            out,
            indent,
            coro_inst
        );
        return;
    }

    if k == N_VARIABLE {
        render_indent(out, indent);
        if (n.flags & F_REUSABLE) != 0 {
            out.append(if (n.flags & F_REUSABLE_SLICES) != 0 { "reusable[] " } else { "reusable " });
        }
        if (n.flags & F_VAR) != 0 {
            out.append("var ");
        } else if (n.flags & F_CONST) != 0 {
            out.append("const ");
        } else {
            out.append("let ");
        }
        if n.first >= 0 {
            var b = n.first as i64;
            var bi = 0;
            while b >= 0 {
                if bi > 0 {
                    out.append(", ");
                }
                inspect_clean_ident(token_text_ro(p, p.nodes[b].token), out);
                b = p.nodes[b].next;
                bi++;
            }
        } else {
            inspect_clean_ident(token_text_ro(p, n.token), out);
            if n.left >= 0 {
                out.append(": ");
                inspect_render_syntax_type(p, n.left, out);
            } else if n.type_id >= 0 &&
                n.type_id < p.types.len &&
                p.types[n.type_id].kind != TY_UNKNOWN &&
                p.types[n.type_id].kind != TY_VOID &&
                p.types[n.type_id].kind != TY_TUPLE &&
                p.types[n.type_id].kind != TY_FN &&
                (n.flags & F_CORO) != 0 {
                out.append(": ");
                inspect_render_type(
                    p,
                    n.type_id,
                    out,
                    0,
                    false
                );
            }
        }
        if n.right >= 0 {
            out.append(if (n.flags & F_REFERENCE) != 0 { " .= " } else { " = " });
            var init = n.right as i64;
            var ii = 0;
            while init >= 0 {
                if ii > 0 {
                    out.append(", ");
                }
                render_expr(
                    p,
                    init,
                    out,
                    indent,
                    0,
                    coro_inst
                );
                init = p.nodes[init].next;
                ii++;
            }
        }
        out.append(";\n");
        return;
    }

    if k == N_ASSIGN {
        render_indent(out, indent);
        render_expr(
            p,
            n.left,
            out,
            indent,
            0,
            coro_inst
        );
        if n.integer == T_INC {
            out.append("++;\n");
        } else if n.integer == T_DEC {
            out.append("--;\n");
        } else {
            out.push(' ');
            out.append(assign_op_text(n.integer));
            out.push(' ');
            render_expr(
                p,
                n.right,
                out,
                indent,
                0,
                coro_inst
            );
            out.append(";\n");
        }
        return;
    }

    if k == N_MULTI_ASSIGN {
        render_indent(out, indent);
        var target = n.first as i64;
        var ti = 0;
        while target >= 0 {
            if ti > 0 {
                out.append(", ");
            }
            render_expr(
                p,
                target,
                out,
                indent,
                0,
                coro_inst
            );
            target = p.nodes[target].next;
            ti++;
        }
        out.append(" = ");
        render_expr(
            p,
            n.right,
            out,
            indent,
            0,
            coro_inst
        );
        out.append(";\n");
        return;
    }

    if k == N_EXPR_STMT {
        render_indent(out, indent);
        render_expr(
            p,
            n.left,
            out,
            indent,
            0,
            coro_inst
        );
        out.append(";\n");
        return;
    }

    if k == N_DEFER {
        render_indent(out, indent);
        out.append("defer ");
        render_block(
            p,
            n.right,
            out,
            indent,
            coro_inst
        );
        out.push('\n');
        return;
    }

    render_indent(out, indent);
    render_expr(
        p,
        node,
        out,
        indent,
        0,
        coro_inst
    );
    if !is_tail && stmt_needs_semi(k) {
        out.push(';');
    }
    out.push('\n');
}

recursive fn render_function_decl(
    p: const Program&,
    fn_node: i64,
    out: u8[>..]&,
    indent: i64,
    coro_inst: i64
) {
    let n: const Node& = p.nodes[fn_node];
    if (n.flags & F_TRUSTED) != 0 {
        out.append("trusted ");
    }
    if (n.flags & F_CHECKFREE) != 0 {
        out.append("checkfree ");
    }
    if (n.flags & F_EXPORT) != 0 {
        out.append("export ");
    }
    if (n.flags & F_SIMD) != 0 {
        out.append("simd ");
    }
    if (n.flags & F_INLINE) != 0 {
        out.append("inline ");
    }
    if (n.flags & F_RECURSIVE) != 0 {
        out.append("recursive ");
    }
    if (n.flags & F_THREAD) != 0 {
        out.append("thread_fn ");
    } else {
        out.append("fn ");
    }
    if indent == 0 {
        inspect_decl_name(p, fn_node, out);
    } else {
        inspect_clean_ident(token_text_ro(p, n.token), out);
    }
    out.push('(');
    var pm = n.first as i64;
    var pi = 0;
    while pm >= 0 {
        if pi > 0 {
            out.append(", ");
        }
        let pn: const Node& = p.nodes[pm];
        if (pn.flags & F_VAR) != 0 {
            out.append("var ");
        }
        inspect_clean_ident(token_text_ro(p, pn.token), out);
        out.append(": ");
        if pn.type_id >= 0 && pn.type_id < p.types.len && p.types[pn.type_id].kind != TY_UNKNOWN {
            inspect_render_type(p, pn.type_id, out);
        } else {
            inspect_render_syntax_type(p, pn.left, out);
        }
        if pn.right >= 0 {
            out.append(" = ");
            render_expr(
                p,
                pn.right,
                out,
                indent,
                0,
                coro_inst
            );
        }
        pm = pn.next;
        pi++;
    }
    out.push(')');
    if n.type_id >= 0 && n.type_id < p.types.len && p.types[n.type_id].kind == TY_FN {
        let ret = p.types[n.type_id].element as i64;
        if ret >= 0 && ret != TYPE_VOID {
            out.append(" -> ");
            inspect_render_type(p, ret, out);
        }
    } else if n.left >= 0 {
        out.append(" -> ");
        var rt = n.left as i64;
        var ri = 0;
        while rt >= 0 {
            if ri > 0 {
                out.append(", ");
            }
            inspect_render_syntax_type(p, rt, out);
            rt = p.nodes[rt].next;
            ri++;
        }
    }
    if n.right >= 0 {
        out.push(' ');
        render_block(
            p,
            n.right,
            out,
            indent,
            coro_inst
        );
        out.push('\n');
    } else {
        out.append(";\n");
    }
}

fn render_struct_decl(
    p: const Program&,
    decl: i64,
    out: u8[>..]&
) {
    let n: const Node& = p.nodes[decl];
    if (n.flags & F_ROOT) != 0 {
        out.append("root ");
    }
    out.append("struct ");
    inspect_decl_name(p, decl, out);
    out.append(" {\n");
    var fld = n.first as i64;
    while fld >= 0 {
        let fn_n: const Node& = p.nodes[fld];
        if (fn_n.flags & F_HIDDEN) == 0 {
            render_indent(out, 1);
            if (fn_n.flags & F_PAD) != 0 {
                out.append("pad");
                if (fn_n.flags & F_DEFAULT) == 0 {
                    out.push(' ');
                    out.format(fn_n.integer);
                }
                out.append(",\n");
            } else {
                if (fn_n.flags & F_CONST) != 0 {
                    out.append("let ");
                }
                inspect_clean_ident(token_text_ro(p, fn_n.token), out);
                out.append(": ");
                if fn_n.type_id >= 0 &&
                    fn_n.type_id < p.types.len &&
                    p.types[fn_n.type_id].kind != TY_UNKNOWN {
                    inspect_render_type(p, fn_n.type_id, out);
                } else {
                    inspect_render_syntax_type(p, fn_n.left, out);
                }
                if fn_n.right >= 0 {
                    out.append(" = ");
                    render_expr(
                        p,
                        fn_n.right,
                        out,
                        1,
                        0,
                        -1
                    );
                }
                out.append(",\n");
            }
        }
        fld = fn_n.next;
    }
    out.append("}\n");
}

fn render_enum_decl(
    p: const Program&,
    decl: i64,
    out: u8[>..]&
) {
    let n: const Node& = p.nodes[decl];
    out.append("enum ");
    inspect_decl_name(p, decl, out);
    out.append(" {\n");
    var variant = n.first as i64;
    while variant >= 0 {
        let v: const Node& = p.nodes[variant];
        render_indent(out, 1);
        inspect_clean_ident(token_text_ro(p, v.token), out);
        if v.first >= 0 || (v.flags & F_EXPLICIT_PARAMS) != 0 {
            out.append(" {\n");
            var fld = v.first as i64;
            while fld >= 0 {
                let fn_n: const Node& = p.nodes[fld];
                if (fn_n.flags & F_HIDDEN) == 0 {
                    render_indent(out, 2);
                    if (fn_n.flags & F_PAD) != 0 {
                        out.append("pad");
                        if (fn_n.flags & F_DEFAULT) == 0 {
                            out.push(' ');
                            out.format(fn_n.integer);
                        }
                        out.append(",\n");
                    } else {
                        if (fn_n.flags & F_CONST) != 0 {
                            out.append("let ");
                        }
                        inspect_clean_ident(token_text_ro(p, fn_n.token), out);
                        out.append(": ");
                        if fn_n.type_id >= 0 &&
                            fn_n.type_id < p.types.len &&
                            p.types[fn_n.type_id].kind != TY_UNKNOWN {
                            inspect_render_type(p, fn_n.type_id, out);
                        } else {
                            inspect_render_syntax_type(p, fn_n.left, out);
                        }
                        if fn_n.right >= 0 {
                            out.append(" = ");
                            render_expr(
                                p,
                                fn_n.right,
                                out,
                                2,
                                0,
                                -1
                            );
                        }
                        out.append(",\n");
                    }
                }
                fld = fn_n.next;
            }
            render_indent(out, 1);
            out.append("}");
        }
        out.append(",\n");
        variant = v.next;
    }
    out.append("}\n");
}

// ---- Collecting expansions ----

fn is_coro_helper_decl(p: const Program&, node: i64) -> bool {
    for d in p.coro.decls {
        if d.frame_struct == node || d.resume_fn == node || d.result_fn == node {
            return true;
        }
    }
    return false;
}

fn format_and_push_item(
    filter: const u8[:],
    options: ExpandOptions,
    out_store: ExpandOut&,
    kind: i64,
    name: const u8[:],
    src: i64,
    start: i64,
    end: i64,
    origin_src: i64,
    origin_start: i64,
    origin_end: i64,
    args_start: i64,
    args_len: i64,
    raw_code: const u8[:],
    is_fragment: bool
) {
    if filter.len > 0 && find(name, filter) < 0 { return; }
    var final_code: u8[>..] = [];
    if options.no_format {
        final_code.append(raw_code);
        if final_code.len > 0 && final_code[final_code.len - 1] != '\n' {
            final_code.push('\n');
        }
    } else {
        inspect_format_snippet(raw_code, final_code, is_fragment);
    }
    let name_sp = span_push(out_store.buf, name);
    let code_sp = span_push(out_store.buf, final_code);
    out_store.items.push(ExpandItem {
        kind: kind,
        name: name_sp,
        source: src,
        start: start,
        end: end,
        origin_source: origin_src,
        origin_start: origin_start,
        origin_end: origin_end,
        args_start: args_start,
        args_len: args_len,
        code: code_sp,
    });
}

fn collect_spec_type_args(
    p: const Program&,
    scopes: const Scopes&,
    spec: SavedSpec,
    out_store: ExpandOut&
) -> i64, i64 {
    let args_start = out_store.arg_spans.len;
    let orig = spec.original;
    let node = p.symbols[spec.symbol].node as i64;
    var tmp: u8[>..] = [];
    if p.nodes[orig].kind == N_STRUCT || p.nodes[orig].kind == N_ENUM {
        let ty = p.nodes[node].type_id as i64;
        if ty >= 0 && ty < p.types.len && p.types[ty].arguments >= 0 {
            var arg = p.types[ty].arguments as i64;
            while arg >= 0 {
                tmp.clear();
                inspect_render_type(p, p.nodes[arg].type_id, tmp);
                out_store.arg_spans.push(span_push(out_store.buf, tmp));
                arg = p.nodes[arg].next;
            }
            return args_start, out_store.arg_spans.len - args_start;
        }
    }
    if p.nodes[orig].third >= 0 {
        var gp = p.nodes[orig].third as i64;
        while gp >= 0 {
            for bi in spec.binding_start..spec.binding_start + spec.binding_count {
                if scopes.bindings[bi].parameter == gp {
                    tmp.clear();
                    inspect_render_type(p, scopes.bindings[bi].value, tmp);
                    out_store.arg_spans.push(span_push(out_store.buf, tmp));
                    break;
                }
            }
            gp = p.nodes[gp].next;
        }
    } else {
        for bi in spec.binding_start..spec.binding_start + spec.binding_count {
            let val = scopes.bindings[bi].value;
            if val >= 0 {
                tmp.clear();
                inspect_render_type(p, val, tmp);
                out_store.arg_spans.push(span_push(out_store.buf, tmp));
            }
        }
    }
    return args_start, out_store.arg_spans.len - args_start;
}

fn format_name_with_args(
    p: const Program&,
    decl: i64,
    out_store: const ExpandOut&,
    args_start: i64,
    args_len: i64,
    out: u8[>..]&
) {
    inspect_decl_name(p, decl, out);
    if args_len > 0 {
        out.push('<');
        for i in 0..args_len {
            if i > 0 {
                out.append(", ");
            }
            out.append(span_text(out_store.buf, out_store.arg_spans[args_start + i]));
        }
        out.push('>');
    }
}

fn expand_collect_generics(
    p: const Program&,
    scopes: const Scopes&,
    filter: const u8[:],
    options: ExpandOptions,
    out_store: ExpandOut&
) {
    var seen_nodes: bool[>..] = [];
    seen_nodes.resize(p.nodes.len, false);
    for spec in scopes.specs {
        if spec.layout_only { continue; }
        let orig = spec.original;
        if orig < 0 || orig >= p.nodes.len { continue; }
        if spec.symbol < 0 || spec.symbol >= p.symbols.len { continue; }
        let node = p.symbols[spec.symbol].node as i64;
        if node < 0 || node >= p.nodes.len || seen_nodes[node] { continue; }
        let on: const Node& = p.nodes[orig];
        let nn: const Node& = p.nodes[node];
        if on.kind != N_FUNCTION && on.kind != N_STRUCT && on.kind != N_ENUM { continue; }
        if (on.flags & (F_CORO | F_CORO_RESUME_FN | F_SYNTHETIC)) != 0 ||
            (nn.flags & (F_CORO | F_CORO_RESUME_FN | F_SYNTHETIC)) != 0 ||
            is_coro_helper_decl(p, orig) { continue; }
        // Only genuine generic/polymorphic instantiations.
        if on.third < 0 && (on.flags & F_GENERIC) == 0 { continue; }
        let orig_tok = on.token as i64;
        if orig_tok < 0 || orig_tok >= p.tokens.len { continue; }
        let is_lib = (p.tokens[orig_tok].flags & TOK_LIB) != 0;
        if is_lib && !options.include_stdlib { continue; }
        seen_nodes[node] = true;

        let args_start, args_len = collect_spec_type_args(
            p,
            scopes,
            spec,
            out_store
        );
        var name: u8[>..] = [];
        format_name_with_args(
            p,
            orig,
            out_store,
            args_start,
            args_len,
            name
        );

        let src, start, end = inspect_decl_span(p, orig_tok);
        var code: u8[>..] = [];
        code.append("// monomorphized: ");
        code.append(name);
        code.push('\n');
        if on.kind == N_STRUCT {
            render_struct_decl(p, node, code);
        } else if on.kind == N_ENUM {
            render_enum_decl(p, node, code);
        } else {
            render_function_decl(
                p,
                node,
                code,
                0,
                -1
            );
        }
        format_and_push_item(
            filter,
            options,
            out_store,
            EXPAND_GENERIC,
            name,
            src,
            start,
            end,
            src,
            start,
            end,
            args_start,
            args_len,
            code,
            false
        );
    }
}

// Search a checked subtree for expanded const-if / const-for nodes matching `site`.
fn token_in_site_branches(
    scopes: const Scopes&,
    site: ConstSite,
    tok: i64
) -> bool {
    for i in site.branch_start..site.branch_start + site.branch_len {
        if scopes.branch_tokens[i] == tok { return true; }
    }
    return false;
}

recursive fn find_expanded_const_nodes(
    p: const Program&,
    scopes: const Scopes&,
    site: ConstSite,
    node: i64,
    found: i64[>..]&
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    if site.context == 0 {
        if n.kind == N_BLOCK {
            let tok = n.token as i64;
            if tok == site.token ||
                (site.kind == N_CONST_IF && token_in_site_branches(scopes, site, tok)) {
                found.push(node);
                return;
            }
        }
    } else if site.context == 1 {
        if n.kind == N_RECORD && n.token == site.parent_token {
            found.push(node);
            return;
        }
    } else if site.context == 2 {
        if n.kind == N_MATCH && n.token == site.parent_token {
            found.push(node);
            return;
        }
    }
    var ch = n.first as i64;
    while ch >= 0 {
        find_expanded_const_nodes(
            p,
            scopes,
            site,
            ch,
            found
        );
        ch = p.nodes[ch].next;
    }
    if n.kind != N_FUNCTION && n.kind != N_STRUCT && n.kind != N_ENUM && n.kind != N_ALIAS {
        find_expanded_const_nodes(
            p,
            scopes,
            site,
            n.left,
            found
        );
    }
    if n.kind == N_VARIABLE {
        var init = n.right as i64;
        while init >= 0 {
            find_expanded_const_nodes(
                p,
                scopes,
                site,
                init,
                found
            );
            init = p.nodes[init].next;
        }
    } else {
        find_expanded_const_nodes(
            p,
            scopes,
            site,
            n.right,
            found
        );
    }
    if n.kind != N_FUNCTION &&
        n.kind != N_STRUCT &&
        n.kind != N_ENUM &&
        n.kind != N_ALIAS &&
        (n.kind != N_CALL || (n.flags & F_DISPATCH) == 0) {
        find_expanded_const_nodes(
            p,
            scopes,
            site,
            n.third,
            found
        );
    }
}

fn emit_const_expansion(
    p: const Program&,
    site: ConstSite,
    expanded: i64,
    owner_name: const u8[:],
    args_start: i64,
    args_len: i64,
    filter: const u8[:],
    options: ExpandOptions,
    out_store: ExpandOut&
) {
    let src, start, _ = inspect_token_span(p, site.token);
    let _, _, end = inspect_token_span(p, site.end_token);
    let safe_end = max(start, end);
    var code: u8[>..] = [];
    let label = if site.kind == N_CONST_IF { "const if" } else { "const for" };
    format(code, "// ", label, " in ", owner_name, "\n");
    if site.context == 0 {
        if expanded < 0 || p.nodes[expanded].first < 0 {
            code.append("// (empty expansion)\n{}\n");
        } else {
            render_block(
                p,
                expanded,
                code,
                0,
                -1
            );
            code.push('\n');
        }
    } else {
        render_expr(
            p,
            expanded,
            code,
            0,
            0,
            -1
        );
        code.append(";\n");
    }
    format_and_push_item(
        filter,
        options,
        out_store,
        EXPAND_CONST,
        owner_name,
        src,
        start,
        safe_end,
        src,
        start,
        safe_end,
        args_start,
        args_len,
        code,
        true
    );
}

fn expand_collect_consts(
    p: const Program&,
    scopes: const Scopes&,
    filter: const u8[:],
    options: ExpandOptions,
    out_store: ExpandOut&
) {
    for site in scopes.const_sites {
        if site.is_stdlib && !options.include_stdlib { continue; }
        // Global variable initializer or non-generic checked function.
        if site.owner_fn < 0 {
            var name: u8[>..] = [];
            if site.owner_var >= 0 {
                inspect_decl_name(p, site.owner_var, name);
            } else {
                name.append("<global>");
            }
            let target = if site.context == 0 { site.node } else { site.parent };
            emit_const_expansion(
                p,
                site,
                target,
                name,
                0,
                0,
                filter,
                options,
                out_store
            );
            continue;
        }
        let ofn: const Node& = p.nodes[site.owner_fn];
        let is_coro = (ofn.flags & F_CORO) != 0;
        let checked_in_place = !is_coro &&
            (ofn.flags & F_CHECKED) != 0 &&
            (ofn.flags & F_GENERIC) == 0 &&
            ofn.third < 0;
        if checked_in_place {
            var name: u8[>..] = [];
            inspect_decl_name(p, site.owner_fn, name);
            let target = if site.context == 0 { site.node } else { site.parent };
            emit_const_expansion(
                p,
                site,
                target,
                name,
                0,
                0,
                filter,
                options,
                out_store
            );
            continue;
        }
        // Specialized function (generic or coroutine resume function).
        var search_orig = site.owner_fn;
        if is_coro {
            let decl_id = ofn.aux as i64;
            if decl_id >= 0 && decl_id < p.coro.decls.len {
                search_orig = p.coro.decls[decl_id].resume_fn;
            }
        }
        var emitted = false;
        var seen_fn: bool[>..] = [];
        seen_fn.resize(p.nodes.len, false);
        for spec in scopes.specs {
            if spec.layout_only || spec.original != search_orig { continue; }
            if spec.symbol < 0 || spec.symbol >= p.symbols.len { continue; }
            let spec_fn = p.symbols[spec.symbol].node as i64;
            if spec_fn < 0 || spec_fn >= p.nodes.len || seen_fn[spec_fn] { continue; }
            seen_fn[spec_fn] = true;
            var found: i64[>..] = [];
            find_expanded_const_nodes(
                p,
                scopes,
                site,
                p.nodes[spec_fn].right,
                found
            );
            if found.len == 0 { continue; }
            let args_start, args_len = collect_spec_type_args(
                p,
                scopes,
                spec,
                out_store
            );
            var name: u8[>..] = [];
            format_name_with_args(
                p,
                site.owner_fn,
                out_store,
                args_start,
                args_len,
                name
            );
            for exp_node in found {
                emit_const_expansion(
                    p,
                    site,
                    exp_node,
                    name,
                    args_start,
                    args_len,
                    filter,
                    options,
                    out_store
                );
                emitted = true;
            }
        }
        // Fallback for settled coro fn that was never explicitly resumed.
        if !emitted && is_coro {
            let decl_id = ofn.aux as i64;
            for fn_idx in 0..p.coro.fn_inst_nodes.len {
                let rfn = p.coro.fn_inst_nodes[fn_idx] as i64;
                let iid = p.coro.fn_inst_ids[fn_idx] as i64;
                if iid < 0 || iid >= p.coro.insts.len || p.coro.insts[iid].decl != decl_id {
                    continue;
                }
                var found: i64[>..] = [];
                find_expanded_const_nodes(
                    p,
                    scopes,
                    site,
                    p.nodes[rfn].right,
                    found
                );
                var name: u8[>..] = [];
                inspect_decl_name(p, site.owner_fn, name);
                for exp_node in found {
                    emit_const_expansion(
                        p,
                        site,
                        exp_node,
                        name,
                        0,
                        0,
                        filter,
                        options,
                        out_store
                    );
                }
            }
        }
    }
}

fn find_coro_resume_fn(p: const Program&, inst_id: i64) -> i64 {
    var fallback = -1;
    for i in 0..p.coro.fn_inst_nodes.len {
        if p.coro.fn_inst_ids[i] != inst_id { continue; }
        let fn_node = p.coro.fn_inst_nodes[i] as i64;
        if fn_node < 0 || fn_node >= p.nodes.len { continue; }
        if (p.nodes[fn_node].flags & F_CORO_SETTLED) == 0 {
            return fn_node;
        }
        fallback = fn_node;
    }
    return fallback;
}

fn render_coro_expansion(
    p: const Program&,
    inst_id: i64,
    display_name: const u8[:],
    out: u8[>..]&
) {
    let inst: const CoroInst& = p.coro.insts[inst_id];
    let decl: const CoroDecl& = p.coro.decls[inst.decl];
    let frame_ty = inst.frame_type as i64;
    let state_ty = inst.state_type as i64;
    let frame_decl = p.types[frame_ty].declaration as i64;
    let state_struct = inst.state_struct as i64;
    let rfn = find_coro_resume_fn(p, inst_id);

    var base_name: u8[>..] = [];
    inspect_decl_name(p, decl.fn_node, base_name);

    // Header summary with frame/state sizes and state tag table.
    format(
        out,
        "// coro fn ",
        display_name,
        " (frame: ",
        p.types[frame_ty].size,
        " bytes, state: ",
        p.types[state_ty].size,
        " bytes, yields: ",
        inst.yield_count as i64,
        ")\n"
    );
    out.append("// state tags: NEW = 0, DONE = 1, RUNNING = 2");
    for yi in 0..inst.yield_count as i64 {
        format(out, ", YIELD_", yi, " = ", CORO_TAG_YIELD + yi);
    }
    out.push('\n');

    // 1. State struct (tag, results, kept locals with byte offsets).
    format(out, "struct ", base_name, "_state {\n");
    var sfld = p.nodes[state_struct].first as i64;
    while sfld >= 0 {
        let fn_n: const Node& = p.nodes[sfld];
        render_indent(out, 1);
        inspect_clean_ident(token_text_ro(p, fn_n.token), out);
        out.append(": ");
        inspect_render_type(p, fn_n.type_id, out);
        format(out, ", // offset ", fn_n.integer, "\n");
        sfld = fn_n.next;
    }
    out.append("}\n\n");

    // 2. Frame struct (parameters + hidden coro state).
    format(out, "struct ", base_name, "_frame {\n");
    var ffld = p.nodes[frame_decl].first as i64;
    while ffld >= 0 {
        let fn_n: const Node& = p.nodes[ffld];
        render_indent(out, 1);
        if (fn_n.flags & F_HIDDEN) != 0 {
            format(out, "coro_state: ", base_name, "_state, // offset ", fn_n.integer, "\n");
        } else {
            if (fn_n.flags & F_CONST) != 0 {
                out.append("let ");
            }
            inspect_clean_ident(token_text_ro(p, fn_n.token), out);
            out.append(": ");
            inspect_render_type(p, fn_n.type_id, out);
            format(out, ", // offset ", fn_n.integer, "\n");
        }
        ffld = fn_n.next;
    }
    out.append("}\n\n");

    // 3. Lowered resume function.
    format(out, "fn ", base_name, "_resume(frame: ", base_name, "_frame&");
    if inst.resume_type >= 0 {
        out.append(", resumed: ");
        inspect_render_type(p, inst.resume_type, out);
    }
    out.append(") -> ");
    if inst.yield_type >= 0 {
        inspect_render_type(p, inst.yield_type, out);
        out.append(", bool");
    } else {
        out.append("bool");
    }
    out.append(" {\n");
    render_indent(out, 1);
    out.append("// dispatch on frame.coro_state.tag (0 = start, 1 = done, 2 = running");
    for yi in 0..inst.yield_count as i64 {
        format(out, ", ", CORO_TAG_YIELD + yi, " = yield #", yi + 1);
    }
    out.append(")\n");
    if rfn >= 0 && p.nodes[rfn].right >= 0 {
        render_block_body(
            p,
            p.nodes[rfn].right,
            out,
            1,
            inst_id
        );
    }
    out.append("}\n");

    // 4. Lowered result accessor function (if coroutine declares results).
    if inst.results_len > 0 {
        format(out, "\nfn ", base_name, "_result(frame: const ", base_name, "_frame&) -> ");
        for ri in 0..inst.results_len as i64 {
            if ri > 0 {
                out.append(", ");
            }
            inspect_render_type(
                p,
                p.coro.results[inst.results_start + ri],
                out
            );
        }
        out.append(" {\n");
        render_indent(out, 1);
        out.append("if frame.coro_state.tag != 1 {\n");
        render_indent(out, 2);
        format(
            out,
            "abort(\"result() of a coroutine that has not finished: coro fn ",
            base_name,
            "\");\n"
        );
        render_indent(out, 1);
        out.append("}\n");
        render_indent(out, 1);
        out.append("return ");
        for ri in 0..inst.results_len as i64 {
            if ri > 0 {
                out.append(", ");
            }
            format(out, "frame.coro_state.result_", ri);
        }
        out.append(";\n}\n");
    }
}

fn expand_collect_coros(
    p: const Program&,
    filter: const u8[:],
    options: ExpandOptions,
    out_store: ExpandOut&
) {
    for inst, inst_id in p.coro.insts {
        let decl_id = inst.decl as i64;
        if decl_id < 0 || decl_id >= p.coro.decls.len { continue; }
        let fn_node = p.coro.decls[decl_id].fn_node as i64;
        if fn_node < 0 || fn_node >= p.nodes.len { continue; }
        let tok = p.nodes[fn_node].token as i64;
        if tok < 0 || tok >= p.tokens.len { continue; }
        let is_lib = (p.tokens[tok].flags & TOK_LIB) != 0;
        if is_lib && !options.include_stdlib { continue; }

        let args_start = out_store.arg_spans.len;
        let fty = inst.frame_type as i64;
        if fty >= 0 && fty < p.types.len {
            let fdecl = p.types[fty].declaration as i64;
            if fdecl >= 0 && fdecl < p.nodes.len && p.nodes[fdecl].third >= 0 { continue; }
            var has_generic_arg = false;
            var check_arg = p.types[fty].arguments as i64;
            while check_arg >= 0 {
                let aty = p.nodes[check_arg].type_id as i64;
                if aty >= 0 && aty < p.types.len && p.types[aty].kind == TY_GENERIC {
                    has_generic_arg = true;
                    break;
                }
                check_arg = p.nodes[check_arg].next;
            }
            if has_generic_arg { continue; }
        }
        if fty >= 0 && fty < p.types.len && p.types[fty].arguments >= 0 {
            var tmp: u8[>..] = [];
            var arg = p.types[fty].arguments as i64;
            while arg >= 0 {
                tmp.clear();
                inspect_render_type(p, p.nodes[arg].type_id, tmp);
                out_store.arg_spans.push(span_push(out_store.buf, tmp));
                arg = p.nodes[arg].next;
            }
        }
        let args_len = out_store.arg_spans.len - args_start;

        var name: u8[>..] = [];
        format_name_with_args(
            p,
            fn_node,
            out_store,
            args_start,
            args_len,
            name
        );
        let src, start, end = inspect_decl_span(p, tok);
        var code: u8[>..] = [];
        render_coro_expansion(
            p,
            inst_id,
            name,
            code
        );
        format_and_push_item(
            filter,
            options,
            out_store,
            EXPAND_CORO,
            name,
            src,
            start,
            end,
            src,
            start,
            end,
            args_start,
            args_len,
            code,
            false
        );
    }
}

fn expand_item_less(
    p: const Program&,
    buf: const u8[:],
    a: ExpandItem,
    b: ExpandItem
) -> bool {
    if a.source != b.source {
        return path_less(source_path(p, a.source), source_path(p, b.source));
    }
    if a.start != b.start { return a.start < b.start; }
    if a.end != b.end { return a.end < b.end; }
    if a.kind != b.kind { return a.kind < b.kind; }
    let an = span_text(buf, a.name);
    let bn = span_text(buf, b.name);
    if an != bn { return path_less(an, bn); }
    return path_less(span_text(buf, a.code), span_text(buf, b.code));
}

fn print_expand_output(
    p: const Program&,
    store: const ExpandOut&,
    options: ExpandOptions
) {
    utf8_columns = true;
    var out: u8[>..] = [];
    if options.json {
        write_stdout("[");
        for item, i in store.items {
            out.clear();
            if i > 0 {
                out.push(',');
            }
            let path = source_path(p, item.source);
            let orig_path = source_path(p, item.origin_source);
            var c = LineCursor { text: source_text(p, item.source) };
            var oc = LineCursor { text: source_text(p, item.origin_source) };
            out.append("{\"kind\":");
            put_string(out, expand_kind_name(item.kind));
            out.append(",\"name\":");
            put_string(out, span_text(store.buf, item.name));
            out.append(",\"path\":");
            put_string(out, path);
            out.append(",\"range\":");
            put_range(
                out,
                c,
                item.start,
                item.end
            );
            out.append(",\"originPath\":");
            put_string(out, orig_path);
            out.append(",\"originRange\":");
            put_range(
                out,
                oc,
                item.origin_start,
                item.origin_end
            );
            out.append(",\"typeArgs\":[");
            for ai in 0..item.args_len {
                if ai > 0 {
                    out.push(',');
                }
                put_string(out, span_text(store.buf, store.arg_spans[item.args_start + ai]));
            }
            out.append("],\"code\":");
            put_string(out, span_text(store.buf, item.code));
            out.push('}');
            write_stdout(out);
        }
        write_stdout("]\n");
        return;
    }

    if store.items.len == 0 {
        write_stdout("No expansions found.\n");
        return;
    }
    for item, i in store.items {
        out.clear();
        if i > 0 {
            out.push('\n');
        }
        let path = source_path(p, item.source);
        format(
            out,
            "=== ",
            expand_kind_name(item.kind),
            ": ",
            span_text(store.buf, item.name),
            " (",
            path,
            ":"
        );
        inspect_put_pos_text(source_text(p, item.source), item.start, out);
        out.append(") ===\n");
        out.append(span_text(store.buf, item.code));
        write_stdout(out);
    }
}

fn expand_run(
    p: Program&,
    entry: const u8[:],
    filter: const u8[:],
    options: ExpandOptions
) -> i64 {
    if is_dir(entry) || !file_exists(entry) {
        fmt_error("goose-tools expand: cannot open file: ", entry);
        return 2;
    }
    var scopes = Scopes {};
    if analyze(
        p,
        entry,
        scopes,
        false,
        true
    ) {
        analyze_lifetimes(p, scopes);
    }
    if p.sources.len == 0 {
        fmt_error("goose-tools expand: cannot read ", entry);
        return 2;
    }
    inspect_name_build_source(p, entry);
    if p.diagnostics.len > 0 {
        inspect_print_errors(p, "goose-tools expand", options.json);
        return 2;
    }

    var store = ExpandOut {};
    if options.want_generic {
        expand_collect_generics(
            p,
            scopes,
            filter,
            options,
            store
        );
    }
    if options.want_const {
        expand_collect_consts(
            p,
            scopes,
            filter,
            options,
            store
        );
    }
    if options.want_coro {
        expand_collect_coros(
            p,
            filter,
            options,
            store
        );
    }
    sort(store.items) { a, b =>
        expand_item_less(
            p,
            store.buf,
            a,
            b
        )
    };
    print_expand_output(p, store, options);
    return 0;
}
