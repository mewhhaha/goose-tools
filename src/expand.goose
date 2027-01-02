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

struct TypeSubst {
    param_tok: i64 = -1,
    type_id: i64 = -1,
}

struct RenderCtx {
    coro_inst: i64 = -1,
    coro_loop_mode: bool = false,
    coro_slots_hoisted: bool = false,
    coro_for_node: i64 = -1,
    owner_fn: i64 = -1,
    subst: const TypeSubst[:],
    callbacks: const i64[:],
    coro_slot_syms: const i64[:],
    coro_slot_tokens: const i64[:],
    hoisted_syms: const i64[:],
    hoisted_names: const TextSpan[:],
    hoisted_buf: const u8[:],
    hoisted_fns: const i64[:],
    cap_syms: const i64[:],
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

// ---- Concrete vs unresolved generic type checks ----

recursive fn type_has_unresolved_generic(
    p: const Program&,
    type_id: i64,
    depth: i64 = 0
) -> bool {
    if type_id < 0 || type_id >= p.types.len || depth > 64 { return false; }
    let t: const Type& = p.types[type_id];
    if t.kind == TY_GENERIC || t.kind == TY_UNKNOWN { return true; }
    if t.kind == TY_ARRAY && t.declaration >= 0 { return true; }
    if t.kind == TY_ARRAY || t.kind == TY_SLICE || t.kind == TY_REF || t.kind == TY_NAME {
        return type_has_unresolved_generic(p, t.element, depth + 1);
    }
    if t.kind == TY_STRUCT || t.kind == TY_ENUM {
        if t.pool >= 0 && t.declaration >= 0 && p.nodes[t.declaration].kind == N_VARIANT {
            return type_has_unresolved_generic(p, t.pool, depth + 1);
        }
        if t.declaration >= 0 &&
            t.declaration < p.nodes.len &&
            p.nodes[t.declaration].third >= 0 {
            return true;
        }
        var arg = t.arguments as i64;
        while arg >= 0 {
            if type_has_unresolved_generic(p, p.nodes[arg].type_id, depth + 1) {
                return true;
            }
            arg = p.nodes[arg].next;
        }
        return false;
    }
    if t.kind == TY_TUPLE {
        var part = t.first as i64;
        while part >= 0 {
            if type_has_unresolved_generic(p, p.nodes[part].type_id, depth + 1) {
                return true;
            }
            part = p.nodes[part].next;
        }
        return false;
    }
    if t.kind == TY_FN {
        let is_fv = t.declaration >= 0 &&
            t.declaration < p.nodes.len &&
            p.nodes[t.declaration].kind == N_FUNCTION_VALUE;
        if !(is_fv && (t.element < 0 || p.types[t.element].kind == TY_UNKNOWN)) &&
            type_has_unresolved_generic(p, t.element, depth + 1) {
            return true;
        }
        var pm = t.first as i64;
        while pm >= 0 {
            let pt = p.nodes[pm].type_id as i64;
            let deduced_cb_param = is_fv &&
                (pt < 0 ||
                    pt >= p.types.len ||
                    p.types[pt].kind == TY_UNKNOWN ||
                    (p.types[pt].kind == TY_GENERIC && p.types[pt].declaration == pm));
            if !deduced_cb_param && type_has_unresolved_generic(p, pt, depth + 1) {
                return true;
            }
            pm = p.nodes[pm].next;
        }
        return false;
    }
    return false;
}

fn spec_is_concrete(
    p: const Program&,
    scopes: const Scopes&,
    spec: SavedSpec
) -> bool {
    if spec.symbol < 0 || spec.symbol >= p.symbols.len { return false; }
    let node = p.symbols[spec.symbol].node as i64;
    if node < 0 || node >= p.nodes.len { return false; }
    for bi in spec.binding_start..spec.binding_start + spec.binding_count {
        let val = scopes.bindings[bi].value;
        if val < 0 || type_has_unresolved_generic(p, val) { return false; }
    }
    let nn: const Node& = p.nodes[node];
    if nn.type_id >= 0 && type_has_unresolved_generic(p, nn.type_id) { return false; }
    if nn.kind == N_STRUCT {
        var fld = nn.first as i64;
        while fld >= 0 {
            let fn_n: const Node& = p.nodes[fld];
            if (fn_n.flags & (F_PAD | F_HIDDEN)) == 0 &&
                fn_n.type_id >= 0 &&
                type_has_unresolved_generic(p, fn_n.type_id) {
                return false;
            }
            fld = fn_n.next;
        }
    } else if nn.kind == N_ENUM {
        var variant = nn.first as i64;
        while variant >= 0 {
            var fld = p.nodes[variant].first as i64;
            while fld >= 0 {
                let fn_n: const Node& = p.nodes[fld];
                if (fn_n.flags & (F_PAD | F_HIDDEN)) == 0 &&
                    fn_n.type_id >= 0 &&
                    type_has_unresolved_generic(p, fn_n.type_id) {
                    return false;
                }
                fld = fn_n.next;
            }
            variant = p.nodes[variant].next;
        }
    } else if nn.kind == N_FUNCTION {
        var pm = nn.first as i64;
        while pm >= 0 {
            if p.nodes[pm].type_id >= 0 && type_has_unresolved_generic(p, p.nodes[pm].type_id) {
                return false;
            }
            pm = p.nodes[pm].next;
        }
    }
    return true;
}

// ---- UTF-8 aware string literal quoting ----

// Length (1..4) of a valid UTF-8 sequence starting at `bytes[at]`, or 0 if invalid.
fn valid_utf8_len(bytes: const u8[:], at: i64) -> i64 {
    if at >= bytes.len { return 0; }
    let b0 = bytes[at];
    if b0 < 0x80 { return 1; }
    if b0 >= 0xC2 && b0 <= 0xDF {
        if at + 1 < bytes.len && (bytes[at + 1] & 0xC0) == 0x80 { return 2; }
        return 0;
    }
    if b0 == 0xE0 {
        if at + 2 < bytes.len &&
            bytes[at + 1] >= 0xA0 &&
            bytes[at + 1] <= 0xBF &&
            (bytes[at + 2] & 0xC0) == 0x80 { return 3; }
        return 0;
    }
    if (b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF) {
        if at + 2 < bytes.len &&
            (bytes[at + 1] & 0xC0) == 0x80 &&
            (bytes[at + 2] & 0xC0) == 0x80 { return 3; }
        return 0;
    }
    if b0 == 0xED {
        if at + 2 < bytes.len &&
            bytes[at + 1] >= 0x80 &&
            bytes[at + 1] <= 0x9F &&
            (bytes[at + 2] & 0xC0) == 0x80 { return 3; }
        return 0;
    }
    if b0 == 0xF0 {
        if at + 3 < bytes.len &&
            bytes[at + 1] >= 0x90 &&
            bytes[at + 1] <= 0xBF &&
            (bytes[at + 2] & 0xC0) == 0x80 &&
            (bytes[at + 3] & 0xC0) == 0x80 { return 4; }
        return 0;
    }
    if b0 >= 0xF1 && b0 <= 0xF3 {
        if at + 3 < bytes.len &&
            (bytes[at + 1] & 0xC0) == 0x80 &&
            (bytes[at + 2] & 0xC0) == 0x80 &&
            (bytes[at + 3] & 0xC0) == 0x80 { return 4; }
        return 0;
    }
    if b0 == 0xF4 {
        if at + 3 < bytes.len &&
            bytes[at + 1] >= 0x80 &&
            bytes[at + 1] <= 0x8F &&
            (bytes[at + 2] & 0xC0) == 0x80 &&
            (bytes[at + 3] & 0xC0) == 0x80 { return 4; }
        return 0;
    }
    return 0;
}

fn render_quoted_string(bytes: const u8[:], out: u8[>..]&) {
    out.push('"');
    var at = 0;
    while at < bytes.len {
        let c = bytes[at];
        if c == '\n' {
            out.append("\\n");
            at++;
        } else if c == '\r' {
            out.append("\\r");
            at++;
        } else if c == '\t' {
            out.append("\\t");
            at++;
        } else if c == '\\' {
            out.append("\\\\");
            at++;
        } else if c == '"' {
            out.append("\\\"");
            at++;
        } else if c == 0 {
            out.append("\\0");
            at++;
        } else if c < 32 || c == 127 {
            out.append("\\x");
            out.push("0123456789abcdef"[c >> 4]);
            out.push("0123456789abcdef"[c & 15]);
            at++;
        } else if c < 0x80 {
            out.push(c);
            at++;
        } else {
            let seq = valid_utf8_len(bytes, at);
            if seq > 0 {
                out.append(bytes[at..at + seq]);
                at += seq;
            } else {
                out.append("\\x");
                out.push("0123456789abcdef"[c >> 4]);
                out.push("0123456789abcdef"[c & 15]);
                at++;
            }
        }
    }
    out.push('"');
}

// ---- AST -> Goose source pretty-printer ----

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
    return 12;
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

fn find_subst_type(
    p: const Program&,
    ctx: const RenderCtx&,
    tok: i64
) -> i64 {
    if tok < 0 || ctx.subst.len == 0 { return -1; }
    for s in ctx.subst {
        if s.param_tok >= 0 && same_name(p, tok, s.param_tok) {
            return s.type_id;
        }
    }
    return -1;
}

fn find_callback_index(ctx: const RenderCtx&, fv_node: i64) -> i64 {
    for cb, i in ctx.callbacks {
        if cb == fv_node { return i; }
    }
    return -1;
}

fn find_cap_index(ctx: const RenderCtx&, sym: i64) -> i64 {
    if sym < 0 { return -1; }
    for s, i in ctx.cap_syms {
        if s == sym { return i; }
    }
    return -1;
}

fn sym_in_coro_slots(ctx: const RenderCtx&, sym: i64) -> bool {
    if sym < 0 { return false; }
    for s in ctx.coro_slot_syms {
        if s == sym { return true; }
    }
    return false;
}

fn coro_slot_token_for_sym(ctx: const RenderCtx&, sym: i64) -> i64 {
    if sym < 0 { return -1; }
    for s, i in ctx.coro_slot_syms {
        if s == sym && i < ctx.coro_slot_tokens.len {
            return ctx.coro_slot_tokens[i];
        }
    }
    return -1;
}

fn sym_in_hoisted(ctx: const RenderCtx&, sym: i64) -> bool {
    if sym < 0 { return false; }
    for s in ctx.hoisted_syms {
        if s == sym { return true; }
    }
    return false;
}

fn coro_hoisted_name_for_sym(ctx: const RenderCtx&, sym: i64) -> const u8[:] {
    if sym < 0 { return ""; }
    for s, i in ctx.hoisted_syms {
        if s == sym && i < ctx.hoisted_names.len {
            return span_text(ctx.hoisted_buf, ctx.hoisted_names[i]);
        }
    }
    return "";
}

fn coro_emit_sym_name(
    p: const Program&,
    ctx: const RenderCtx&,
    sym: i64,
    out: u8[>..]&
) -> bool {
    if sym < 0 { return false; }
    let slot_tok = coro_slot_token_for_sym(ctx, sym);
    if slot_tok >= 0 && slot_tok < p.tokens.len {
        inspect_clean_ident(token_text_ro(p, slot_tok), out);
        return true;
    }
    let hname = coro_hoisted_name_for_sym(ctx, sym);
    if hname.len > 0 {
        out.append(hname);
        return true;
    }
    return false;
}

fn sym_is_hoisted_coro_local(ctx: const RenderCtx&, sym: i64) -> bool {
    return sym_in_coro_slots(ctx, sym) || sym_in_hoisted(ctx, sym);
}

fn i64_in_slice(xs: const i64[:], target: i64) -> bool {
    for x in xs {
        if x == target { return true; }
    }
    return false;
}

fn collect_all_callback_captures(
    p: const Program&,
    callbacks: const i64[:],
    owner_fn: i64,
    out: i64[>..]&
) {
    out.clear();
    var one: i64[>..] = [];
    for cb in callbacks {
        collect_callback_captures(
            p,
            cb,
            owner_fn,
            one
        );
        for cs in one {
            if !i64_in_slice(out, cs) {
                out.push(cs);
            }
        }
    }
}

fn fn_owner_is_inside(
    p: const Program&,
    sym_owner: i64,
    ancestor_fn: i64
) -> bool {
    if sym_owner < 0 || ancestor_fn < 0 { return false; }
    var cur = sym_owner;
    var steps = 0;
    while cur >= 0 && cur < p.nodes.len && steps < 64 {
        if cur == ancestor_fn { return true; }
        let sym = p.nodes[cur].symbol as i64;
        if sym < 0 || sym >= p.symbols.len { break; }
        let next_owner = p.symbols[sym].owner as i64;
        if next_owner == cur { break; }
        cur = next_owner;
        steps++;
    }
    return false;
}

recursive fn collect_callback_captures_walk(
    p: const Program&,
    node: i64,
    fv_node: i64,
    owner_fn: i64,
    out: i64[>..]&
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    if n.kind == N_NAME && n.symbol >= 0 && n.symbol < p.symbols.len {
        let s: const Symbol& = p.symbols[n.symbol];
        if (s.flags & (S_FUNCTION | S_TYPE | S_GLOBAL | S_BUILTIN)) == 0 &&
            s.owner >= 0 &&
            !fn_owner_is_inside(p, s.owner, fv_node) &&
            (owner_fn < 0 || !fn_owner_is_inside(p, s.owner, owner_fn)) {
            var seen = false;
            for existing in out {
                if existing == n.symbol {
                    seen = true;
                    break;
                }
            }
            if !seen {
                out.push(n.symbol);
            }
        }
    }
    if n.kind == N_STRUCT || n.kind == N_ENUM || n.kind == N_ALIAS || n.kind == N_IMPORT {
        return;
    }
    var ch = n.first as i64;
    while ch >= 0 {
        collect_callback_captures_walk(
            p,
            ch,
            fv_node,
            owner_fn,
            out
        );
        ch = p.nodes[ch].next;
    }
    if n.kind != N_FUNCTION && n.kind != N_FUNCTION_VALUE {
        collect_callback_captures_walk(
            p,
            n.left,
            fv_node,
            owner_fn,
            out
        );
    }
    if n.kind == N_VARIABLE {
        var init = n.right as i64;
        while init >= 0 {
            collect_callback_captures_walk(
                p,
                init,
                fv_node,
                owner_fn,
                out
            );
            init = p.nodes[init].next;
        }
    } else {
        collect_callback_captures_walk(
            p,
            n.right,
            fv_node,
            owner_fn,
            out
        );
    }
    if n.kind != N_FUNCTION &&
        n.kind != N_FUNCTION_VALUE &&
        (n.kind != N_CALL || (n.flags & F_DISPATCH) == 0) {
        collect_callback_captures_walk(
            p,
            n.third,
            fv_node,
            owner_fn,
            out
        );
    }
}

fn collect_callback_captures(
    p: const Program&,
    fv_node: i64,
    owner_fn: i64,
    out: i64[>..]&
) {
    out.clear();
    if fv_node < 0 || fv_node >= p.nodes.len { return; }
    collect_callback_captures_walk(
        p,
        p.nodes[fv_node].right,
        fv_node,
        owner_fn,
        out
    );
}

fn render_capture_name(
    p: const Program&,
    caps: const i64[:],
    cap_idx: i64,
    out: u8[>..]&
) {
    let sym = caps[cap_idx];
    let base = token_text_ro(p, p.symbols[sym].name_token);
    var dup = 0;
    for j in 0..cap_idx {
        if token_text_ro(p, p.symbols[caps[j]].name_token) == base {
            dup++;
        }
    }
    out.append("__cap_");
    inspect_clean_ident(base, out);
    if dup > 0 {
        format(out, "_", dup + 1);
    }
}

// Render a type syntax node, substituting concrete generic type bindings from
// `ctx.subst` when rendering unchecked default expressions on specialized decls.
recursive fn render_type_with_subst(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    depth: i64 = 0
) {
    if node < 0 || node >= p.nodes.len || depth > 64 {
        out.append("<unknown>");
        return;
    }
    let n: const Node& = p.nodes[node];
    if n.type_id >= 0 &&
        n.type_id < p.types.len &&
        p.types[n.type_id].kind != TY_UNKNOWN &&
        !type_has_unresolved_generic(p, n.type_id) {
        inspect_render_type(
            p,
            n.type_id,
            out,
            depth + 1
        );
        return;
    }
    if n.type_id >= 0 &&
        n.type_id < p.types.len &&
        p.types[n.type_id].kind == TY_GENERIC &&
        p.types[n.type_id].declaration >= 0 {
        let rep = find_subst_type(p, ctx, p.nodes[p.types[n.type_id].declaration].token);
        if rep >= 0 {
            inspect_render_type(
                p,
                rep,
                out,
                depth + 1
            );
            return;
        }
    }
    if (n.flags & F_LINEAR) != 0 {
        out.append("linear ");
    }
    if (n.flags & TF_CONST) != 0 {
        out.append("const ");
    }
    if n.kind == N_TYPE_NAME {
        if n.left < 0 && n.aux <= 1 && n.first < 0 {
            let rep = find_subst_type(p, ctx, n.token);
            if rep >= 0 {
                inspect_render_type(
                    p,
                    rep,
                    out,
                    depth + 1
                );
                if (n.flags & F_VARIABLE_MODE) != 0 {
                    out.append("..");
                }
                return;
            }
        }
        if n.left >= 0 {
            render_type_with_subst(
                p,
                n.left,
                ctx,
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
                render_type_with_subst(
                    p,
                    arg,
                    ctx,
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
        return;
    }
    if n.kind == N_TYPE_ARRAY {
        render_type_with_subst(
            p,
            n.left,
            ctx,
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
                let rep = find_subst_type(p, ctx, p.nodes[n.right].token);
                if rep >= 0 && rep < p.types.len && p.types[rep].kind == TY_EXTENT {
                    out.format(p.types[rep].count);
                } else {
                    out.append(token_text_ro(p, p.nodes[n.right].token));
                }
            }
            out.push(']');
        } else {
            out.push('[');
            if n.right >= 0 {
                let rep = find_subst_type(p, ctx, p.nodes[n.right].token);
                if rep >= 0 && rep < p.types.len && p.types[rep].kind == TY_EXTENT {
                    out.format(p.types[rep].count);
                } else {
                    out.append(token_text_ro(p, p.nodes[n.right].token));
                }
            }
            out.push(']');
        }
        return;
    }
    if n.kind == N_TYPE_REF {
        render_type_with_subst(
            p,
            n.left,
            ctx,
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
        return;
    }
    if n.kind == N_TYPE_FN {
        out.append("fn(");
        var arg = n.first as i64;
        var idx = 0;
        while arg >= 0 {
            if idx > 0 {
                out.append(", ");
            }
            render_type_with_subst(
                p,
                arg,
                ctx,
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
                render_type_with_subst(
                    p,
                    ret,
                    ctx,
                    out,
                    depth + 1
                );
                ret = p.nodes[ret].next;
                ridx++;
            }
        }
        return;
    }
    inspect_render_syntax_type(
        p,
        node,
        out,
        depth + 1
    );
}

// Collect anonymous N_FUNCTION_VALUE nodes invoked inside `root` so we can
// emit clean local helper `fn __callback_N(...)` declarations.
recursive fn collect_bound_callbacks(
    p: const Program&,
    root: i64,
    out: i64[>..]&
) {
    if root < 0 || root >= p.nodes.len { return; }
    var seen: bool[>..] = [];
    seen.resize(p.nodes.len, false);
    var work: i64[>..] = [root];
    while work.len > 0 {
        let id = work.pop();
        if id < 0 || id >= p.nodes.len || seen[id] { continue; }
        seen[id] = true;
        let n: const Node& = p.nodes[id];
        if (n.kind == N_CALL || n.kind == N_NAME) && n.symbol >= 0 && n.symbol < p.symbols.len {
            let snode = p.symbols[n.symbol].node as i64;
            if snode >= 0 && snode < p.nodes.len && p.nodes[snode].kind == N_FUNCTION_VALUE {
                var exists = false;
                for existing in out {
                    if existing == snode {
                        exists = true;
                        break;
                    }
                }
                if !exists {
                    out.push(snode);
                    work.push(p.nodes[snode].right);
                }
            }
        }
        if n.kind == N_STRUCT || n.kind == N_ENUM || n.kind == N_ALIAS || n.kind == N_IMPORT {
            continue;
        }
        var ch = n.first as i64;
        while ch >= 0 {
            work.push(ch);
            ch = p.nodes[ch].next;
        }
        if n.kind != N_FUNCTION &&
            n.kind != N_VARIABLE &&
            n.kind != N_PARAM &&
            n.kind != N_FIELD {
            work.push(n.left);
        }
        if n.kind == N_VARIABLE {
            var rhs = n.right as i64;
            while rhs >= 0 {
                work.push(rhs);
                rhs = p.nodes[rhs].next;
            }
        } else {
            work.push(n.right);
        }
        if n.kind != N_FUNCTION && (n.kind != N_CALL || (n.flags & F_DISPATCH) == 0) {
            work.push(n.third);
        }
    }
}

// Render a coroutine yield suspension inside a Mode B (control-flow/loop) body.
recursive fn render_coro_yield_suspend(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    let n: const Node& = p.nodes[node];
    let yi = n.aux as i64;
    if yi < 0 || yi >= p.coro.yields.len {
        render_indent(out, indent);
        out.append("// yield\n");
        return;
    }
    let y: const CoroYield& = p.coro.yields[yi];
    let kstart = y.kept_start as i64;
    let klen = y.kept_len as i64;
    for ki in kstart..kstart + klen {
        let kp: const CoroKept& = p.coro.kept[ki];
        if kp.store_node >= 0 {
            render_stmt(
                p,
                kp.store_node,
                ctx,
                out,
                indent,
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
            ctx,
            out,
            indent,
            0
        );
        out.append(", true;\n");
    } else {
        out.append("return true;\n");
    }
}

recursive fn render_coro_yield_stmt(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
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
    format(out, "// yield point (state tag = ", y.tag as i64, ")");
    if y.for_call_fn >= 0 && y.for_call_fn < p.nodes.len {
        out.append(" via coro fn ");
        inspect_clean_ident(token_text_ro(p, p.nodes[y.for_call_fn].token), out);
    }
    out.push('\n');
    if ctx.coro_loop_mode {
        render_indent(out, indent);
        out.append("if resume_tag == 0 {\n");
        render_coro_yield_suspend(
            p,
            node,
            ctx,
            out,
            indent + 1
        );
        render_indent(out, indent);
        format(out, "} else if resume_tag == ", y.tag as i64, " {\n");
        render_indent(out, indent + 1);
        out.append("resume_tag = 0;\n");
        render_indent(out, indent);
        out.append("}\n");
    } else {
        render_coro_yield_suspend(
            p,
            node,
            ctx,
            out,
            indent
        );
    }
}

recursive fn render_coro_yield_expr(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    let n: const Node& = p.nodes[node];
    let yi = n.aux as i64;
    out.append("({\n");
    render_coro_yield_stmt(
        p,
        node,
        ctx,
        out,
        indent + 1
    );
    if yi >= 0 && yi < p.coro.yields.len && p.coro.yields[yi].resumed_sym >= 0 {
        render_indent(out, indent + 1);
        out.append("resumed\n");
    }
    render_indent(out, indent);
    out.append("})");
}

fn coro_slot_name_for_sym(
    p: const Program&,
    ctx: const RenderCtx&,
    sym: i64,
    out: u8[>..]&
) {
    let slot_tok = coro_slot_token_for_sym(ctx, sym);
    if slot_tok >= 0 && slot_tok < p.tokens.len {
        inspect_clean_ident(token_text_ro(p, slot_tok), out);
        return;
    }
    if sym >= 0 && sym < p.symbols.len {
        inspect_clean_ident(token_text_ro(p, p.symbols[sym].name_token), out);
    } else {
        out.append("for_i");
    }
}

fn coro_for_ctr_name(
    p: const Program&,
    for_node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&
) {
    let fi = coro_for_find(p, for_node);
    if fi >= 0 {
        coro_slot_name_for_sym(
            p,
            ctx,
            p.coro.for_loops[fi].ctr_sym,
            out
        );
    } else {
        out.append("for_i");
    }
}

fn render_callback_call_caps(
    p: const Program&,
    cb_snode: i64,
    ctx: const RenderCtx&,
    had_args: bool,
    out: u8[>..]&
) {
    var caps: i64[>..] = [];
    collect_callback_captures(
        p,
        cb_snode,
        ctx.owner_fn,
        caps
    );
    for cs, ci in caps {
        if had_args || ci > 0 {
            out.append(", ");
        }
        let outer_ci = find_cap_index(ctx, cs);
        if outer_ci >= 0 {
            render_capture_name(
                p,
                ctx.cap_syms,
                outer_ci,
                out
            );
        } else {
            render_capture_name(
                p,
                caps,
                ci,
                out
            );
        }
    }
}

fn render_coro_continue_stmt(
    p: const Program&,
    for_node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    var ctr: u8[>..] = [];
    coro_for_ctr_name(
        p,
        for_node,
        ctx,
        ctr
    );
    render_indent(out, indent);
    format(out, ctr, " += 1;\n");
    render_indent(out, indent);
    out.append("continue;\n");
}

fn coro_subtree_tag_count(p: const Program&, node: i64) -> i64 {
    var tags: i64[>..] = [];
    coro_collect_subtree_tags(p, node, tags);
    return tags.len;
}

fn render_subtree_tag_checks(
    p: const Program&,
    node: i64,
    out: u8[>..]&,
    prefix_or: bool
) -> i64 {
    var tags: i64[>..] = [];
    coro_collect_subtree_tags(p, node, tags);
    render_tag_checks(tags, out, prefix_or);
    return tags.len;
}

fn coro_for_has_end(p: const Program&, for_node: i64) -> bool {
    let fi = coro_for_find(p, for_node);
    if fi >= 0 {
        return p.coro.for_loops[fi].end_sym >= 0;
    }
    return true;
}

fn render_coro_for_end_name(
    p: const Program&,
    for_node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&
) {
    let fi = coro_for_find(p, for_node);
    if fi >= 0 && p.coro.for_loops[fi].end_sym >= 0 {
        coro_slot_name_for_sym(
            p,
            ctx,
            p.coro.for_loops[fi].end_sym,
            out
        );
    } else {
        out.append("for_end");
    }
}

fn render_coro_for_inc_stmt(
    p: const Program&,
    for_node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    render_indent(out, indent);
    out.append("if resume_tag == 0 {\n");
    render_indent(out, indent + 1);
    coro_for_ctr_name(p, for_node, ctx, out);
    out.append(" += 1;\n");
    render_indent(out, indent);
    out.append("}\n");
}

fn render_coro_for_loop_bindings_node(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    has_end: bool,
    out: u8[>..]&,
    indent: i64
) {
    let n: const Node& = p.nodes[node];
    let iter = n.left as i64;
    let b0 = n.first as i64;
    if b0 >= 0 && b0 < p.nodes.len {
        let b0_name = token_text_ro(p, p.nodes[b0].token);
        if b0_name != "_" {
            render_indent(out, indent);
            let slot_tok = coro_slot_token_for_sym(ctx, p.nodes[b0].symbol);
            if ctx.coro_slots_hoisted && slot_tok >= 0 {
                inspect_clean_ident(token_text_ro(p, slot_tok), out);
            } else {
                out.append("let ");
                inspect_clean_ident(b0_name, out);
            }
            if has_end {
                out.append(" = ");
                coro_for_ctr_name(p, node, ctx, out);
                out.append(";\n");
            } else {
                out.append(if (p.nodes[b0].flags & F_REFERENCE) != 0 { " .= " } else { " = " });
                render_expr(
                    p,
                    iter,
                    ctx,
                    out,
                    indent,
                    12
                );
                out.push('[');
                coro_for_ctr_name(p, node, ctx, out);
                out.append("];\n");
            }
        }
        let b1 = p.nodes[b0].next as i64;
        if b1 >= 0 && b1 < p.nodes.len {
            let b1_name = token_text_ro(p, p.nodes[b1].token);
            if b1_name != "_" {
                render_indent(out, indent);
                let slot_tok = coro_slot_token_for_sym(ctx, p.nodes[b1].symbol);
                if ctx.coro_slots_hoisted && slot_tok >= 0 {
                    inspect_clean_ident(token_text_ro(p, slot_tok), out);
                } else {
                    out.append("let ");
                    inspect_clean_ident(b1_name, out);
                }
                out.append(" = ");
                coro_for_ctr_name(p, node, ctx, out);
                out.append(";\n");
            }
        }
    }
}

recursive fn render_name_node(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&
) {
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
    if n.symbol >= 0 && n.symbol < p.symbols.len {
        let cap_idx = find_cap_index(ctx, n.symbol);
        if cap_idx >= 0 {
            render_capture_name(
                p,
                ctx.cap_syms,
                cap_idx,
                out
            );
            return;
        }
        if (ctx.coro_slot_syms.len > 0 || ctx.hoisted_syms.len > 0) &&
            coro_emit_sym_name(p, ctx, n.symbol, out) {
            return;
        }
        let snode = p.symbols[n.symbol].node as i64;
        if snode >= 0 && snode < p.nodes.len && p.nodes[snode].kind == N_FUNCTION_VALUE {
            let cb_idx = find_callback_index(ctx, snode);
            if cb_idx >= 0 {
                format(out, "__callback_", cb_idx);
            } else {
                format(out, "__callback_", snode);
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
            if sraw.len > 0 && sraw != "{" {
                inspect_clean_ident(sraw, out);
                return;
            }
        }
    }
    if n.symbol < 0 && n.type_id < 0 && n.aux <= 1 {
        let rep = find_subst_type(p, ctx, n.token);
        if rep >= 0 && rep < p.types.len && p.types[rep].kind == TY_EXTENT {
            out.format(p.types[rep].count);
            return;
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
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64,
    pat_bind_override: i64 = -1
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
                ctx,
                out,
                indent,
                0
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
        if pat_bind_override >= 0 {
            format(out, "__pat_", pat_bind_override);
        } else {
            inspect_clean_ident(token_text_ro(p, b.token), out);
        }
    }
}

fn unwrap_transparent_expr(p: const Program&, node: i64) -> i64 {
    var cur = node;
    var steps = 0;
    while cur >= 0 && cur < p.nodes.len && steps < 32 {
        let n: const Node& = p.nodes[cur];
        if n.kind == N_RESULT || (n.kind == N_UNARY && n.integer == T_MUL) {
            cur = n.left;
            steps++;
        } else if n.kind == N_CAST && (n.flags & F_SYNTHETIC) != 0 && (n.flags & F_UNSIGNED) == 0 {
            cur = n.left;
            steps++;
        } else {
            break;
        }
    }
    return cur;
}

recursive fn render_expr(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64,
    parent_prec: i64
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    let k = n.kind;
    if k == N_RESULT {
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            parent_prec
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
        render_name_node(p, node, ctx, out);
        if n.first >= 0 {
            out.push('<');
            var ta = n.first as i64;
            var idx = 0;
            while ta >= 0 {
                if idx > 0 {
                    out.append(", ");
                }
                render_type_with_subst(p, ta, ctx, out);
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
                ctx,
                out,
                indent,
                parent_prec
            );
            return;
        }
        // Unary operators bind looser than postfix operators (`as`, `.`, `[]`, `()`).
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
        let eff = unwrap_transparent_expr(p, n.left);
        var wrap_child = false;
        if n.integer == T_MINUS && eff >= 0 && eff < p.nodes.len {
            let en: const Node& = p.nodes[eff];
            if (en.kind == N_UNARY && en.integer == T_MINUS) ||
                (en.kind == N_INTEGER && (en.flags & F_UNSIGNED) == 0 && en.integer < 0) {
                wrap_child = true;
            }
        }
        if wrap_child {
            out.push('(');
            render_expr(
                p,
                n.left,
                ctx,
                out,
                indent,
                0
            );
            out.push(')');
        } else {
            render_expr(
                p,
                n.left,
                ctx,
                out,
                indent,
                11
            );
        }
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
            ctx,
            out,
            indent,
            prec
        );
        out.push(' ');
        out.append(binary_op_text(n.integer));
        out.push(' ');
        render_expr(
            p,
            n.right,
            ctx,
            out,
            indent,
            prec + 1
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
                ctx,
                out,
                indent,
                parent_prec
            );
            return;
        }
        let need_paren = parent_prec > 12;
        if need_paren {
            out.push('(');
        }
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            12
        );
        out.append(if (n.flags & F_UNSIGNED) != 0 { " as! " } else { " as " });
        if n.type_id >= 0 &&
            n.type_id < p.types.len &&
            p.types[n.type_id].kind != TY_UNKNOWN &&
            !type_has_unresolved_generic(p, n.type_id) {
            inspect_render_type(p, n.type_id, out);
        } else {
            render_type_with_subst(p, n.right, ctx, out);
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
            ctx,
            out,
            indent,
            12
        );
        out.push('.');
        inspect_clean_ident(token_text_ro(p, n.token), out);
        return;
    }
    if k == N_INDEX {
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            12
        );
        out.push('[');
        render_expr(
            p,
            n.right,
            ctx,
            out,
            indent,
            0
        );
        out.push(']');
        return;
    }
    if k == N_SLICE {
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            12
        );
        out.push('[');
        if n.right >= 0 {
            if (n.flags & F_FROM_END) != 0 {
                out.push('^');
            }
            render_expr(
                p,
                n.right,
                ctx,
                out,
                indent,
                0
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
                ctx,
                out,
                indent,
                0
            );
        }
        out.push(']');
        return;
    }
    if k == N_RANGE {
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            1
        );
        out.append("..");
        render_expr(
            p,
            n.right,
            ctx,
            out,
            indent,
            1
        );
        return;
    }
    if k == N_CALL {
        var cb_snode: i64 = -1;
        if n.symbol >= 0 &&
            n.symbol < p.symbols.len &&
            p.symbols[n.symbol].node >= 0 &&
            p.symbols[n.symbol].node < p.nodes.len &&
            p.nodes[p.symbols[n.symbol].node].kind == N_FUNCTION_VALUE {
            cb_snode = p.symbols[n.symbol].node;
            let cb_idx = find_callback_index(ctx, cb_snode);
            if cb_idx >= 0 {
                format(out, "__callback_", cb_idx);
            } else {
                format(out, "__callback_", cb_snode);
            }
        } else if n.left >= 0 {
            render_expr(
                p,
                n.left,
                ctx,
                out,
                indent,
                12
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
                ctx,
                out,
                indent,
                0
            );
            arg = p.nodes[arg].next;
            idx++;
        }
        if cb_snode >= 0 {
            render_callback_call_caps(
                p,
                cb_snode,
                ctx,
                idx > 0,
                out
            );
        }
        out.push(')');
        if (n.flags & F_DISPATCH) == 0 && n.third >= 0 {
            out.push(' ');
            render_expr(
                p,
                n.third,
                ctx,
                out,
                indent,
                0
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
            ctx,
            out,
            indent + 1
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
                ctx,
                out,
                indent,
                0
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
                    ctx,
                    out,
                    indent,
                    0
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
            ctx,
            out,
            indent,
            0
        );
        out.append("; ");
        render_expr(
            p,
            n.right,
            ctx,
            out,
            indent,
            0
        );
        out.push(']');
        return;
    }
    if k == N_RECORD {
        var variant_no_payload = false;
        if n.type_id >= 0 &&
            n.type_id < p.types.len &&
            p.types[n.type_id].kind != TY_UNKNOWN &&
            !type_has_unresolved_generic(p, n.type_id) {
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
            render_type_with_subst(p, n.left, ctx, out);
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
                ctx,
                out,
                indent,
                0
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
                ctx,
                out,
                indent,
                0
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
            ctx,
            out,
            indent,
            0
        );
        out.push(' ');
        render_block(
            p,
            n.right,
            ctx,
            out,
            indent
        );
        if n.third >= 0 {
            out.append(" else ");
            if p.nodes[n.third].kind == N_IF {
                render_expr(
                    p,
                    n.third,
                    ctx,
                    out,
                    indent,
                    0
                );
            } else {
                render_block(
                    p,
                    n.third,
                    ctx,
                    out,
                    indent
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
            ctx,
            out,
            indent,
            0
        );
        out.append(" {\n");
        var arm = n.first as i64;
        while arm >= 0 {
            let a: const Node& = p.nodes[arm];
            render_indent(out, indent + 1);
            render_pattern(
                p,
                a.left,
                ctx,
                out,
                indent + 1
            );
            out.append(" => ");
            render_expr(
                p,
                a.right,
                ctx,
                out,
                indent + 1,
                0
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
            ctx,
            out,
            indent
        );
        return;
    }
    if k == N_WHILE {
        let inner_ctx = RenderCtx {
            coro_inst: ctx.coro_inst,
            coro_loop_mode: ctx.coro_loop_mode,
            coro_slots_hoisted: ctx.coro_slots_hoisted,
            coro_for_node: -1,
            owner_fn: ctx.owner_fn,
            subst: ctx.subst,
            callbacks: ctx.callbacks,
            coro_slot_syms: ctx.coro_slot_syms,
            coro_slot_tokens: ctx.coro_slot_tokens,
            hoisted_syms: ctx.hoisted_syms,
            hoisted_names: ctx.hoisted_names,
            hoisted_buf: ctx.hoisted_buf,
            hoisted_fns: ctx.hoisted_fns,
            cap_syms: ctx.cap_syms,
        };
        out.append("while ");
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            0
        );
        out.push(' ');
        render_block(
            p,
            n.right,
            inner_ctx,
            out,
            indent
        );
        return;
    }
    if k == N_LOOP {
        let inner_ctx = RenderCtx {
            coro_inst: ctx.coro_inst,
            coro_loop_mode: ctx.coro_loop_mode,
            coro_slots_hoisted: ctx.coro_slots_hoisted,
            coro_for_node: -1,
            owner_fn: ctx.owner_fn,
            subst: ctx.subst,
            callbacks: ctx.callbacks,
            coro_slot_syms: ctx.coro_slot_syms,
            coro_slot_tokens: ctx.coro_slot_tokens,
            hoisted_syms: ctx.hoisted_syms,
            hoisted_names: ctx.hoisted_names,
            hoisted_buf: ctx.hoisted_buf,
            hoisted_fns: ctx.hoisted_fns,
            cap_syms: ctx.cap_syms,
        };
        out.append("loop ");
        render_block(
            p,
            n.right,
            inner_ctx,
            out,
            indent
        );
        return;
    }
    if k == N_FOR {
        let inner_ctx = RenderCtx {
            coro_inst: ctx.coro_inst,
            coro_loop_mode: ctx.coro_loop_mode,
            coro_slots_hoisted: ctx.coro_slots_hoisted,
            coro_for_node: -1,
            owner_fn: ctx.owner_fn,
            subst: ctx.subst,
            callbacks: ctx.callbacks,
            coro_slot_syms: ctx.coro_slot_syms,
            coro_slot_tokens: ctx.coro_slot_tokens,
            hoisted_syms: ctx.hoisted_syms,
            hoisted_names: ctx.hoisted_names,
            hoisted_buf: ctx.hoisted_buf,
            hoisted_fns: ctx.hoisted_fns,
            cap_syms: ctx.cap_syms,
        };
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
            ctx,
            out,
            indent,
            0
        );
        out.push(' ');
        render_block(
            p,
            n.right,
            inner_ctx,
            out,
            indent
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
                ctx,
                out,
                indent,
                0
            );
            rv = p.nodes[rv].next;
            ri++;
        }
        if n.left >= 0 {
            out.append(" from ");
            render_name_node(p, n.left, ctx, out);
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
                ctx,
                out,
                indent,
                0
            );
        }
        return;
    }
    if k == N_CONTINUE {
        out.append("continue");
        return;
    }
    if k == N_YIELD {
        if ctx.coro_inst >= 0 {
            render_coro_yield_expr(
                p,
                node,
                ctx,
                out,
                indent
            );
            return;
        }
        out.append("yield");
        if n.left >= 0 {
            out.push(' ');
            render_expr(
                p,
                n.left,
                ctx,
                out,
                indent,
                0
            );
        }
        return;
    }
    if k == N_TYPE_NAME || k == N_TYPE_ARRAY || k == N_TYPE_REF || k == N_TYPE_FN {
        render_type_with_subst(p, node, ctx, out);
    }
}

recursive fn render_block_body(
    p: const Program&,
    blk: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    if blk < 0 || blk >= p.nodes.len { return; }
    var st = p.nodes[blk].first as i64;
    while st >= 0 {
        let is_tail = (p.nodes[st].flags & F_TAIL) != 0;
        render_stmt(
            p,
            st,
            ctx,
            out,
            indent,
            is_tail
        );
        st = p.nodes[st].next;
    }
}

recursive fn render_block(
    p: const Program&,
    blk: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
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
        ctx,
        out,
        indent + 1
    );
    render_indent(out, indent);
    out.push('}');
}

recursive fn render_coro_for_stmt(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    let n: const Node& = p.nodes[node];
    let has_end = coro_for_has_end(p, node);
    let body_tag_count = coro_subtree_tag_count(p, n.right);
    let total_yields = if ctx.coro_inst >= 0 && ctx.coro_inst < p.coro.insts.len {
        p.coro.insts[ctx.coro_inst].yield_count as i64
    } else { 0 };
    let need_outer_guard = body_tag_count < total_yields;
    var cur_indent = indent;
    if need_outer_guard {
        render_indent(out, cur_indent);
        out.append("if resume_tag == 0");
        let _ = render_subtree_tag_checks(p, n.right, out, true);
        out.append(" {\n");
        cur_indent++;
    }

    let iter = n.left as i64;
    let is_range = iter >= 0 && iter < p.nodes.len && p.nodes[iter].kind == N_RANGE;
    render_indent(out, cur_indent);
    out.append("if resume_tag == 0 {\n");
    render_indent(out, cur_indent + 1);
    if is_range {
        coro_for_ctr_name(p, node, ctx, out);
        out.append(" = ");
        render_expr(
            p,
            p.nodes[iter].left,
            ctx,
            out,
            cur_indent + 1,
            0
        );
        out.append(";\n");
        if has_end {
            render_indent(out, cur_indent + 1);
            render_coro_for_end_name(p, node, ctx, out);
            out.append(" = ");
            render_expr(
                p,
                p.nodes[iter].right,
                ctx,
                out,
                cur_indent + 1,
                0
            );
            out.append(";\n");
        }
    } else if has_end {
        coro_for_ctr_name(p, node, ctx, out);
        out.append(" = 0;\n");
        render_indent(out, cur_indent + 1);
        render_coro_for_end_name(p, node, ctx, out);
        out.append(" = ");
        render_expr(
            p,
            iter,
            ctx,
            out,
            cur_indent + 1,
            0
        );
        out.append(";\n");
    } else {
        coro_for_ctr_name(p, node, ctx, out);
        out.append(" = 0;\n");
    }
    render_indent(out, cur_indent);
    out.append("}\n");

    render_indent(out, cur_indent);
    out.append("while ");
    if body_tag_count > 0 {
        out.append("(resume_tag == 0 && ");
    }
    coro_for_ctr_name(p, node, ctx, out);
    out.append(" < ");
    if has_end {
        render_coro_for_end_name(p, node, ctx, out);
    } else {
        render_expr(
            p,
            iter,
            ctx,
            out,
            cur_indent,
            12
        );
        out.append(".len");
    }
    if body_tag_count > 0 {
        out.push(')');
        let _ = render_subtree_tag_checks(p, n.right, out, true);
    }
    out.append(" {\n");

    let loop_ctx = RenderCtx {
        coro_inst: ctx.coro_inst,
        coro_loop_mode: ctx.coro_loop_mode,
        coro_slots_hoisted: ctx.coro_slots_hoisted,
        coro_for_node: node,
        owner_fn: ctx.owner_fn,
        subst: ctx.subst,
        callbacks: ctx.callbacks,
        coro_slot_syms: ctx.coro_slot_syms,
        coro_slot_tokens: ctx.coro_slot_tokens,
        hoisted_syms: ctx.hoisted_syms,
        hoisted_names: ctx.hoisted_names,
        hoisted_buf: ctx.hoisted_buf,
        hoisted_fns: ctx.hoisted_fns,
        cap_syms: ctx.cap_syms,
    };
    let first_bst = if n.right >= 0 && n.right < p.nodes.len {
        p.nodes[n.right].first as i64
    } else { -1 };
    render_coro_gated_list(
        p,
        first_bst,
        loop_ctx,
        out,
        cur_indent + 1,
        false,
        node,
        has_end
    );
    render_coro_for_inc_stmt(
        p,
        node,
        ctx,
        out,
        cur_indent + 1
    );
    render_indent(out, cur_indent);
    out.append("}\n");
    if need_outer_guard {
        render_indent(out, indent);
        out.append("}\n");
    }
}

recursive fn render_stmt(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64,
    is_tail: bool
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    let k = n.kind;
    if k == N_EMPTY { return; }

    if k == N_RETURN &&
        ctx.coro_inst >= 0 &&
        ((n.flags & F_CORO) != 0 || (n.flags & F_IMPLICIT_RETURN) != 0) {
        if (n.flags & F_CORO) != 0 {
            var st = n.first as i64;
            while st >= 0 {
                render_stmt(
                    p,
                    st,
                    ctx,
                    out,
                    indent,
                    false
                );
                st = p.nodes[st].next;
            }
        }
        render_indent(out, indent);
        out.append("frame.coro_state.tag = 1;\n");
        render_indent(out, indent);
        let yt = p.coro.insts[ctx.coro_inst].yield_type as i64;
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

    if k == N_CONTINUE && ctx.coro_for_node >= 0 {
        render_coro_continue_stmt(
            p,
            ctx.coro_for_node,
            ctx,
            out,
            indent
        );
        return;
    }

    if k == N_YIELD && ctx.coro_inst >= 0 && !is_tail {
        render_coro_yield_stmt(
            p,
            node,
            ctx,
            out,
            indent
        );
        return;
    }

    if k == N_FOR && ctx.coro_inst >= 0 && ctx.coro_loop_mode && (n.flags & F_CORO) != 0 {
        render_coro_for_stmt(
            p,
            node,
            ctx,
            out,
            indent
        );
        return;
    }

    if k == N_FUNCTION {
        let fn_ctx = RenderCtx {
            coro_inst: -1,
            coro_loop_mode: false,
            coro_slots_hoisted: false,
            coro_for_node: -1,
            owner_fn: ctx.owner_fn,
            subst: ctx.subst,
            callbacks: ctx.callbacks,
            coro_slot_syms: ctx.coro_slot_syms,
            coro_slot_tokens: ctx.coro_slot_tokens,
            hoisted_syms: ctx.hoisted_syms,
            hoisted_names: ctx.hoisted_names,
            hoisted_buf: ctx.hoisted_buf,
            hoisted_fns: ctx.hoisted_fns,
            cap_syms: ctx.cap_syms,
        };
        render_indent(out, indent);
        render_function_decl(
            p,
            node,
            fn_ctx,
            out,
            indent,
            false
        );
        return;
    }

    if k == N_VARIABLE {
        // In Mode B coroutines, kept state slots and hoisted non-slot locals
        // are already declared at function scope: assign to them without
        // re-declaring (both single-binding and multi-binding declarations).
        if ctx.coro_inst >= 0 && ctx.coro_slots_hoisted {
            if n.first < 0 && sym_is_hoisted_coro_local(ctx, n.symbol) {
                if n.right >= 0 {
                    render_indent(out, indent);
                    if !coro_emit_sym_name(p, ctx, n.symbol, out) {
                        inspect_clean_ident(token_text_ro(p, n.token), out);
                    }
                    out.append(if (n.flags & F_REFERENCE) != 0 { " .= " } else { " = " });
                    render_expr(
                        p,
                        n.right,
                        ctx,
                        out,
                        indent,
                        0
                    );
                    out.append(";\n");
                }
                return;
            }
            if n.first >= 0 && n.right >= 0 {
                var any_hoisted = false;
                var bchk = n.first as i64;
                while bchk >= 0 {
                    if sym_is_hoisted_coro_local(ctx, p.nodes[bchk].symbol) {
                        any_hoisted = true;
                        break;
                    }
                    bchk = p.nodes[bchk].next;
                }
                if any_hoisted {
                    let is_var_decl = (n.flags & F_VAR) != 0;
                    if p.nodes[n.right].next >= 0 {
                        // Multiple sibling initializers (`let x, y = 10, 20;`):
                        // evaluate each into a temp so swaps / aliases stay exact.
                        var init = n.right as i64;
                        var ii = 0;
                        while init >= 0 {
                            render_indent(out, indent);
                            format(out, "let __init_", ii, " = ");
                            render_expr(
                                p,
                                init,
                                ctx,
                                out,
                                indent,
                                0
                            );
                            out.append(";\n");
                            init = p.nodes[init].next;
                            ii++;
                        }
                        var b = n.first as i64;
                        var bi = 0;
                        while b >= 0 {
                            let bn: const Node& = p.nodes[b];
                            let btxt = token_text_ro(p, bn.token);
                            if btxt != "_" {
                                render_indent(out, indent);
                                if sym_is_hoisted_coro_local(ctx, bn.symbol) {
                                    if !coro_emit_sym_name(p, ctx, bn.symbol, out) {
                                        inspect_clean_ident(btxt, out);
                                    }
                                    format(out, " = __init_", bi, ";\n");
                                } else {
                                    out.append(if is_var_decl { "var " } else { "let " });
                                    inspect_clean_ident(btxt, out);
                                    format(out, " = __init_", bi, ";\n");
                                }
                            }
                            b = bn.next;
                            bi++;
                        }
                    } else {
                        // Single multi-return initializer (`let x, y = pair();`):
                        // unpack into temps and assign hoisted slots.
                        render_indent(out, indent);
                        out.append("let ");
                        var b = n.first as i64;
                        var bi = 0;
                        while b >= 0 {
                            if bi > 0 {
                                out.append(", ");
                            }
                            let bn: const Node& = p.nodes[b];
                            let btxt = token_text_ro(p, bn.token);
                            if btxt == "_" {
                                out.push('_');
                            } else if sym_is_hoisted_coro_local(ctx, bn.symbol) || is_var_decl {
                                format(out, "__t_", bi);
                            } else {
                                inspect_clean_ident(btxt, out);
                            }
                            b = bn.next;
                            bi++;
                        }
                        out.append(" = ");
                        render_expr(
                            p,
                            n.right,
                            ctx,
                            out,
                            indent,
                            0
                        );
                        out.append(";\n");
                        var b2 = n.first as i64;
                        var bi2 = 0;
                        while b2 >= 0 {
                            let bn: const Node& = p.nodes[b2];
                            let btxt = token_text_ro(p, bn.token);
                            if btxt != "_" {
                                if sym_is_hoisted_coro_local(ctx, bn.symbol) {
                                    render_indent(out, indent);
                                    if !coro_emit_sym_name(p, ctx, bn.symbol, out) {
                                        inspect_clean_ident(btxt, out);
                                    }
                                    format(out, " = __t_", bi2, ";\n");
                                } else if is_var_decl {
                                    render_indent(out, indent);
                                    out.append("var ");
                                    inspect_clean_ident(btxt, out);
                                    format(out, " = __t_", bi2, ";\n");
                                }
                            }
                            b2 = bn.next;
                            bi2++;
                        }
                    }
                    return;
                }
            }
        }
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
                if ctx.coro_inst < 0 || !coro_emit_sym_name(p, ctx, p.nodes[b].symbol, out) {
                    inspect_clean_ident(token_text_ro(p, p.nodes[b].token), out);
                }
                b = p.nodes[b].next;
                bi++;
            }
        } else {
            if ctx.coro_inst < 0 || !coro_emit_sym_name(p, ctx, n.symbol, out) {
                inspect_clean_ident(token_text_ro(p, n.token), out);
            }
            if n.left >= 0 {
                out.append(": ");
                render_type_with_subst(p, n.left, ctx, out);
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
                    ctx,
                    out,
                    indent,
                    0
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
            ctx,
            out,
            indent,
            0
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
                ctx,
                out,
                indent,
                0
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
                ctx,
                out,
                indent,
                0
            );
            target = p.nodes[target].next;
            ti++;
        }
        out.append(" = ");
        render_expr(
            p,
            n.right,
            ctx,
            out,
            indent,
            0
        );
        out.append(";\n");
        return;
    }

    if k == N_EXPR_STMT {
        render_indent(out, indent);
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            0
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
            ctx,
            out,
            indent
        );
        out.push('\n');
        return;
    }

    render_indent(out, indent);
    render_expr(
        p,
        node,
        ctx,
        out,
        indent,
        0
    );
    if (!is_tail || k == N_RETURN || k == N_BREAK || k == N_CONTINUE) && stmt_needs_semi(k) {
        out.push(';');
    }
    out.push('\n');
}

// Non-recursive top-level helper so callback capture arrays live outside the
// recursive `render_expr` / `render_stmt` / `render_block` cycle.
fn render_callback_helper(
    p: const Program&,
    fv_node: i64,
    cb_idx: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    let n: const Node& = p.nodes[fv_node];
    var caps: i64[>..] = [];
    collect_callback_captures(
        p,
        fv_node,
        ctx.owner_fn,
        caps
    );
    if caps.len > 0 {
        render_indent(out, indent);
        out.append("// captured from caller: ");
        for cs, ci in caps {
            if ci > 0 {
                out.append(", ");
            }
            let outer_ci = find_cap_index(ctx, cs);
            if outer_ci >= 0 {
                render_capture_name(
                    p,
                    ctx.cap_syms,
                    outer_ci,
                    out
                );
            } else {
                render_capture_name(p, caps, ci, out);
            }
            out.append(" (caller `");
            inspect_clean_ident(token_text_ro(p, p.symbols[cs].name_token), out);
            out.append("`)");
        }
        out.push('\n');
    }
    render_indent(out, indent);
    format(out, "fn __callback_", cb_idx, "(");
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
        if pn.type_id >= 0 &&
            pn.type_id < p.types.len &&
            p.types[pn.type_id].kind != TY_UNKNOWN &&
            !type_has_unresolved_generic(p, pn.type_id) {
            inspect_render_type(p, pn.type_id, out);
        } else {
            render_type_with_subst(p, pn.left, ctx, out);
        }
        pm = pn.next;
        pi++;
    }
    for cs, ci in caps {
        if pi > 0 {
            out.append(", ");
        }
        let outer_ci = find_cap_index(ctx, cs);
        if outer_ci >= 0 {
            render_capture_name(
                p,
                ctx.cap_syms,
                outer_ci,
                out
            );
        } else {
            render_capture_name(p, caps, ci, out);
        }
        out.append(": ");
        let cty = p.symbols[cs].type_id as i64;
        if cty >= 0 && cty < p.types.len {
            inspect_render_type(p, cty, out);
            if (p.symbols[cs].flags & S_MUTABLE) != 0 && p.types[cty].kind != TY_REF {
                out.push('&');
            }
        } else {
            out.append("<unknown>");
        }
        pi++;
    }
    out.push(')');
    if n.type_id >= 0 && n.type_id < p.types.len && p.types[n.type_id].kind == TY_FN {
        let ret = p.types[n.type_id].element as i64;
        if ret >= 0 && ret != TYPE_VOID {
            out.append(" -> ");
            inspect_render_type(p, ret, out);
        }
    }
    out.push(' ');
    let cb_ctx = RenderCtx {
        coro_inst: -1,
        coro_loop_mode: false,
        coro_slots_hoisted: false,
        coro_for_node: -1,
        owner_fn: ctx.owner_fn,
        subst: ctx.subst,
        callbacks: ctx.callbacks,
        coro_slot_syms: ctx.coro_slot_syms,
        coro_slot_tokens: ctx.coro_slot_tokens,
        hoisted_syms: ctx.hoisted_syms,
        hoisted_names: ctx.hoisted_names,
        hoisted_buf: ctx.hoisted_buf,
        hoisted_fns: ctx.hoisted_fns,
        cap_syms: if ctx.cap_syms.len > 0 { ctx.cap_syms } else { caps[..] },
    };
    render_block(
        p,
        n.right,
        cb_ctx,
        out,
        indent
    );
    out.push('\n');
}

recursive fn render_function_decl(
    p: const Program&,
    fn_node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64,
    emit_callbacks: bool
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
        if pn.type_id >= 0 &&
            pn.type_id < p.types.len &&
            p.types[pn.type_id].kind != TY_UNKNOWN &&
            !type_has_unresolved_generic(p, pn.type_id) {
            inspect_render_type(p, pn.type_id, out);
        } else {
            render_type_with_subst(p, pn.left, ctx, out);
        }
        if pn.right >= 0 {
            out.append(" = ");
            render_expr(
                p,
                pn.right,
                ctx,
                out,
                indent,
                0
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
            render_type_with_subst(p, rt, ctx, out);
            rt = p.nodes[rt].next;
            ri++;
        }
    }
    if n.right >= 0 {
        out.push(' ');
        render_block(
            p,
            n.right,
            ctx,
            out,
            indent
        );
        out.push('\n');
    } else {
        out.append(";\n");
    }
}

// Non-recursive top-level function renderer that emits local `__callback_N`
// helpers and exposes collected caller captures as explicit parameters on the
// enclosing specialization so the expanded function type-checks standalone.
fn render_top_function_decl(
    p: const Program&,
    fn_node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&
) {
    let n: const Node& = p.nodes[fn_node];
    if n.right < 0 || ctx.callbacks.len == 0 {
        render_function_decl(
            p,
            fn_node,
            ctx,
            out,
            0,
            false
        );
        return;
    }
    var fn_caps: i64[>..] = [];
    collect_all_callback_captures(
        p,
        ctx.callbacks,
        fn_node,
        fn_caps
    );
    let top_ctx = RenderCtx {
        coro_inst: ctx.coro_inst,
        coro_loop_mode: ctx.coro_loop_mode,
        coro_slots_hoisted: ctx.coro_slots_hoisted,
        coro_for_node: ctx.coro_for_node,
        owner_fn: fn_node,
        subst: ctx.subst,
        callbacks: ctx.callbacks,
        coro_slot_syms: ctx.coro_slot_syms,
        coro_slot_tokens: ctx.coro_slot_tokens,
        hoisted_syms: ctx.hoisted_syms,
        hoisted_names: ctx.hoisted_names,
        hoisted_buf: ctx.hoisted_buf,
        hoisted_fns: ctx.hoisted_fns,
        cap_syms: fn_caps,
    };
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
    inspect_decl_name(p, fn_node, out);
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
        if pn.type_id >= 0 &&
            pn.type_id < p.types.len &&
            p.types[pn.type_id].kind != TY_UNKNOWN &&
            !type_has_unresolved_generic(p, pn.type_id) {
            inspect_render_type(p, pn.type_id, out);
        } else {
            render_type_with_subst(p, pn.left, top_ctx, out);
        }
        if pn.right >= 0 {
            out.append(" = ");
            render_expr(
                p,
                pn.right,
                top_ctx,
                out,
                0,
                0
            );
        }
        pm = pn.next;
        pi++;
    }
    for cs, ci in fn_caps {
        if pi > 0 {
            out.append(", ");
        }
        render_capture_name(p, fn_caps, ci, out);
        out.append(": ");
        let cty = p.symbols[cs].type_id as i64;
        if cty >= 0 && cty < p.types.len {
            inspect_render_type(p, cty, out);
            if (p.symbols[cs].flags & S_MUTABLE) != 0 && p.types[cty].kind != TY_REF {
                out.push('&');
            }
        } else {
            out.append("<unknown>");
        }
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
            render_type_with_subst(p, rt, top_ctx, out);
            rt = p.nodes[rt].next;
            ri++;
        }
    }
    out.append(" {\n");
    for cb, ci in ctx.callbacks {
        render_callback_helper(
            p,
            cb,
            ci,
            top_ctx,
            out,
            1
        );
    }
    render_block_body(
        p,
        n.right,
        top_ctx,
        out,
        1
    );
    out.append("}\n");
}

fn render_struct_decl(
    p: const Program&,
    decl: i64,
    ctx: const RenderCtx&,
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
                    p.types[fn_n.type_id].kind != TY_UNKNOWN &&
                    !type_has_unresolved_generic(p, fn_n.type_id) {
                    inspect_render_type(p, fn_n.type_id, out);
                } else {
                    render_type_with_subst(p, fn_n.left, ctx, out);
                }
                if fn_n.right >= 0 {
                    out.append(" = ");
                    render_expr(
                        p,
                        fn_n.right,
                        ctx,
                        out,
                        1,
                        0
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
    ctx: const RenderCtx&,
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
                            p.types[fn_n.type_id].kind != TY_UNKNOWN &&
                            !type_has_unresolved_generic(p, fn_n.type_id) {
                            inspect_render_type(p, fn_n.type_id, out);
                        } else {
                            render_type_with_subst(p, fn_n.left, ctx, out);
                        }
                        if fn_n.right >= 0 {
                            out.append(" = ");
                            render_expr(
                                p,
                                fn_n.right,
                                ctx,
                                out,
                                2,
                                0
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

fn build_spec_subst(
    p: const Program&,
    scopes: const Scopes&,
    spec: SavedSpec,
    subst: TypeSubst[>..]&
) {
    subst.clear();
    for bi in spec.binding_start..spec.binding_start + spec.binding_count {
        let param = scopes.bindings[bi].parameter;
        let val = scopes.bindings[bi].value;
        if param >= 0 &&
            param < p.nodes.len &&
            p.nodes[param].kind == N_TYPE_PARAM &&
            val >= 0 {
            subst.push(TypeSubst {
                param_tok: p.nodes[param].token,
                type_id: val,
            });
        }
    }
}

fn render_spec_binding_type(
    p: const Program&,
    val: i64,
    callbacks: const i64[:],
    out: u8[>..]&
) {
    if val >= 0 && val < p.types.len && p.types[val].kind == TY_FN {
        let decl = p.types[val].declaration as i64;
        if decl >= 0 && decl < p.nodes.len && p.nodes[decl].kind == N_FUNCTION_VALUE {
            for cb in callbacks {
                if cb == decl || node_origin(p, cb) == decl {
                    let cty = p.nodes[cb].type_id as i64;
                    if cty >= 0 && cty < p.types.len && p.types[cty].kind == TY_FN {
                        inspect_render_type(p, cty, out);
                        return;
                    }
                }
            }
            out.append("fn(...)");
            return;
        }
    }
    inspect_render_type(p, val, out);
}

fn collect_spec_type_args(
    p: const Program&,
    scopes: const Scopes&,
    spec: SavedSpec,
    callbacks: const i64[:],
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
                    render_spec_binding_type(
                        p,
                        scopes.bindings[bi].value,
                        callbacks,
                        tmp
                    );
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
                render_spec_binding_type(
                    p,
                    val,
                    callbacks,
                    tmp
                );
                out_store.arg_spans.push(span_push(out_store.buf, tmp));
            }
        }
    }
    return args_start, out_store.arg_spans.len - args_start;
}

fn collect_coro_frame_type_args(
    p: const Program&,
    spec_fn: i64,
    out_store: ExpandOut&
) -> i64, i64, bool {
    let args_start = out_store.arg_spans.len;
    let inst_id = coro_fn_inst_get(p, spec_fn);
    if inst_id < 0 || inst_id >= p.coro.insts.len {
        return args_start, 0, true;
    }
    let fty = p.coro.insts[inst_id].frame_type as i64;
    if fty < 0 || fty >= p.types.len { return args_start, 0, true; }
    if type_has_unresolved_generic(p, fty) { return args_start, 0, false; }
    var tmp: u8[>..] = [];
    var arg = p.types[fty].arguments as i64;
    while arg >= 0 {
        tmp.clear();
        inspect_render_type(p, p.nodes[arg].type_id, tmp);
        out_store.arg_spans.push(span_push(out_store.buf, tmp));
        arg = p.nodes[arg].next;
    }
    return args_start, out_store.arg_spans.len - args_start, true;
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
    var subst: TypeSubst[>..] = [];
    var callbacks: i64[>..] = [];
    var empty_slots: i64[>..] = [];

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
        if on.third < 0 && (on.flags & F_GENERIC) == 0 { continue; }
        // Exclude unresolved generic template specializations (e.g. Box<T>, Box<T[1]>).
        if !spec_is_concrete(p, scopes, spec) { continue; }
        let orig_tok = on.token as i64;
        if orig_tok < 0 || orig_tok >= p.tokens.len { continue; }
        let is_lib = (p.tokens[orig_tok].flags & TOK_LIB) != 0;
        if is_lib && !options.include_stdlib { continue; }
        seen_nodes[node] = true;

        callbacks.clear();
        if on.kind == N_FUNCTION && nn.right >= 0 {
            collect_bound_callbacks(p, nn.right, callbacks);
        }
        let args_start, args_len = collect_spec_type_args(
            p,
            scopes,
            spec,
            callbacks,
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

        build_spec_subst(
            p,
            scopes,
            spec,
            subst
        );
        var empty_hoisted_names: TextSpan[>..] = [];
        var empty_hoisted_buf: u8[>..] = [];
        let ctx = RenderCtx {
            coro_inst: -1,
            coro_loop_mode: false,
            coro_slots_hoisted: false,
            coro_for_node: -1,
            owner_fn: if on.kind == N_FUNCTION { node } else { -1 },
            subst: subst,
            callbacks: callbacks,
            coro_slot_syms: empty_slots,
            coro_slot_tokens: empty_slots,
            hoisted_syms: empty_slots,
            hoisted_names: empty_hoisted_names,
            hoisted_buf: empty_hoisted_buf,
            hoisted_fns: empty_slots,
            cap_syms: empty_slots,
        };

        let src, start, end = inspect_decl_span(p, orig_tok);
        var code: u8[>..] = [];
        code.append("// monomorphized: ");
        code.append(name);
        code.push('\n');
        if on.kind == N_STRUCT {
            render_struct_decl(
                p,
                node,
                ctx,
                code
            );
        } else if on.kind == N_ENUM {
            render_enum_decl(
                p,
                node,
                ctx,
                code
            );
        } else {
            render_top_function_decl(
                p,
                node,
                ctx,
                code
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

// ---- Collecting evaluated `const if` and `const for` expansions ----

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

recursive fn find_cloned_nested_fns(
    p: const Program&,
    node: i64,
    want_tok: i64,
    out: i64[>..]&
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    if n.kind == N_FUNCTION && n.token == want_tok {
        out.push(node);
    }
    if n.kind == N_STRUCT || n.kind == N_ENUM || n.kind == N_ALIAS || n.kind == N_IMPORT {
        return;
    }
    var ch = n.first as i64;
    while ch >= 0 {
        find_cloned_nested_fns(p, ch, want_tok, out);
        ch = p.nodes[ch].next;
    }
    if n.kind != N_FUNCTION {
        find_cloned_nested_fns(p, n.left, want_tok, out);
    }
    if n.kind == N_VARIABLE {
        var init = n.right as i64;
        while init >= 0 {
            find_cloned_nested_fns(p, init, want_tok, out);
            init = p.nodes[init].next;
        }
    } else {
        find_cloned_nested_fns(p, n.right, want_tok, out);
    }
    if n.kind != N_FUNCTION && (n.kind != N_CALL || (n.flags & F_DISPATCH) == 0) {
        find_cloned_nested_fns(p, n.third, want_tok, out);
    }
}

fn emit_const_expansion(
    p: const Program&,
    site: ConstSite,
    expanded: i64,
    owner_fn: i64,
    owner_name: const u8[:],
    args_start: i64,
    args_len: i64,
    subst: const TypeSubst[:],
    filter: const u8[:],
    options: ExpandOptions,
    out_store: ExpandOut&
) {
    let src, start, _ = inspect_token_span(p, site.token);
    let _, _, end = inspect_token_span(p, site.end_token);
    let safe_end = max(start, end);
    var callbacks: i64[>..] = [];
    var empty_slots: i64[>..] = [];
    var empty_hoisted_names: TextSpan[>..] = [];
    var empty_hoisted_buf: u8[>..] = [];
    if expanded >= 0 {
        collect_bound_callbacks(p, expanded, callbacks);
    }
    let ctx = RenderCtx {
        coro_inst: -1,
        coro_loop_mode: false,
        coro_slots_hoisted: false,
        coro_for_node: -1,
        owner_fn: owner_fn,
        subst: subst,
        callbacks: callbacks,
        coro_slot_syms: empty_slots,
        coro_slot_tokens: empty_slots,
        hoisted_syms: empty_slots,
        hoisted_names: empty_hoisted_names,
        hoisted_buf: empty_hoisted_buf,
        hoisted_fns: empty_slots,
        cap_syms: empty_slots,
    };

    var code: u8[>..] = [];
    let label = if site.kind == N_CONST_IF { "const if" } else { "const for" };
    format(code, "// ", label, " in ", owner_name, "\n");
    if site.context == 0 {
        if expanded < 0 || p.nodes[expanded].first < 0 {
            code.append("// (empty expansion)\n{}\n");
        } else if callbacks.len > 0 {
            code.append("{\n");
            for cb, ci in callbacks {
                render_callback_helper(
                    p,
                    cb,
                    ci,
                    ctx,
                    code,
                    1
                );
            }
            render_block_body(
                p,
                expanded,
                ctx,
                code,
                1
            );
            code.append("}\n");
        } else {
            render_block(
                p,
                expanded,
                ctx,
                code,
                0
            );
            code.push('\n');
        }
    } else {
        for cb, ci in callbacks {
            render_callback_helper(
                p,
                cb,
                ci,
                ctx,
                code,
                0
            );
        }
        render_expr(
            p,
            expanded,
            ctx,
            code,
            0,
            0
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

fn const_node_seen(seen: const i64[:], node: i64) -> bool {
    for x in seen {
        if x == node { return true; }
    }
    return false;
}

fn expand_collect_consts(
    p: const Program&,
    scopes: const Scopes&,
    filter: const u8[:],
    options: ExpandOptions,
    out_store: ExpandOut&
) {
    var empty_subst: TypeSubst[>..] = [];
    var subst: TypeSubst[>..] = [];
    var emitted_nodes: i64[>..] = [];

    for site in scopes.const_sites {
        if site.is_stdlib && !options.include_stdlib { continue; }
        emitted_nodes.clear();

        // 1. Global variable initializer.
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
                -1,
                name,
                0,
                0,
                empty_subst,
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
                site.owner_fn,
                name,
                0,
                0,
                empty_subst,
                filter,
                options,
                out_store
            );
            continue;
        }

        // 2. Direct specializations of `site.owner_fn` (generic fn or coro fn).
        var search_orig = site.owner_fn;
        if is_coro {
            let decl_id = ofn.aux as i64;
            if decl_id >= 0 && decl_id < p.coro.decls.len {
                search_orig = p.coro.decls[decl_id].resume_fn;
            }
        }
        var seen_fn: bool[>..] = [];
        seen_fn.resize(p.nodes.len, false);
        for spec in scopes.specs {
            if spec.layout_only || spec.original != search_orig { continue; }
            if spec.symbol < 0 || spec.symbol >= p.symbols.len { continue; }
            let spec_fn = p.symbols[spec.symbol].node as i64;
            if spec_fn < 0 || spec_fn >= p.nodes.len || seen_fn[spec_fn] { continue; }
            if !is_coro && !spec_is_concrete(p, scopes, spec) { continue; }
            seen_fn[spec_fn] = true;

            var args_start: i64 = 0;
            var args_len: i64 = 0;
            if is_coro {
                let astart, alen, concrete = collect_coro_frame_type_args(p, spec_fn, out_store);
                if !concrete { continue; }
                args_start = astart;
                args_len = alen;
                subst.clear();
            } else {
                var spec_cbs: i64[>..] = [];
                if p.nodes[spec_fn].right >= 0 {
                    collect_bound_callbacks(p, p.nodes[spec_fn].right, spec_cbs);
                }
                let astart, alen = collect_spec_type_args(
                    p,
                    scopes,
                    spec,
                    spec_cbs,
                    out_store
                );
                args_start = astart;
                args_len = alen;
                build_spec_subst(
                    p,
                    scopes,
                    spec,
                    subst
                );
            }

            var found: i64[>..] = [];
            find_expanded_const_nodes(
                p,
                scopes,
                site,
                p.nodes[spec_fn].right,
                found
            );
            if found.len == 0 { continue; }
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
                if const_node_seen(emitted_nodes, exp_node) { continue; }
                emitted_nodes.push(exp_node);
                emit_const_expansion(
                    p,
                    site,
                    exp_node,
                    spec_fn,
                    name,
                    args_start,
                    args_len,
                    subst,
                    filter,
                    options,
                    out_store
                );
            }
        }

        // 3. Nested function cloned inside a specialized outer generic/coro fn.
        if site.top_fn >= 0 && site.top_fn != site.owner_fn {
            let tfn: const Node& = p.nodes[site.top_fn];
            let top_is_coro = (tfn.flags & F_CORO) != 0;
            var top_orig = site.top_fn;
            if top_is_coro {
                let decl_id = tfn.aux as i64;
                if decl_id >= 0 && decl_id < p.coro.decls.len {
                    top_orig = p.coro.decls[decl_id].resume_fn;
                }
            }
            var seen_top: bool[>..] = [];
            seen_top.resize(p.nodes.len, false);
            for spec in scopes.specs {
                if spec.layout_only || spec.original != top_orig { continue; }
                if spec.symbol < 0 || spec.symbol >= p.symbols.len { continue; }
                let outer_fn = p.symbols[spec.symbol].node as i64;
                if outer_fn < 0 || outer_fn >= p.nodes.len || seen_top[outer_fn] { continue; }
                if !top_is_coro && !spec_is_concrete(p, scopes, spec) { continue; }
                seen_top[outer_fn] = true;

                var outer_args_start: i64 = 0;
                var outer_args_len: i64 = 0;
                if top_is_coro {
                    let astart, alen, concrete = collect_coro_frame_type_args(
                        p,
                        outer_fn,
                        out_store
                    );
                    if !concrete { continue; }
                    outer_args_start = astart;
                    outer_args_len = alen;
                    subst.clear();
                } else {
                    var outer_cbs: i64[>..] = [];
                    if p.nodes[outer_fn].right >= 0 {
                        collect_bound_callbacks(p, p.nodes[outer_fn].right, outer_cbs);
                    }
                    let astart, alen = collect_spec_type_args(
                        p,
                        scopes,
                        spec,
                        outer_cbs,
                        out_store
                    );
                    outer_args_start = astart;
                    outer_args_len = alen;
                    build_spec_subst(
                        p,
                        scopes,
                        spec,
                        subst
                    );
                }

                var cloned_nested: i64[>..] = [];
                find_cloned_nested_fns(
                    p,
                    p.nodes[outer_fn].right,
                    ofn.token,
                    cloned_nested
                );
                for cn in cloned_nested {
                    let cnn: const Node& = p.nodes[cn];
                    if (cnn.flags & F_CHECKED) != 0 && (cnn.flags & F_GENERIC) == 0 {
                        var found: i64[>..] = [];
                        find_expanded_const_nodes(
                            p,
                            scopes,
                            site,
                            cnn.right,
                            found
                        );
                        if found.len > 0 {
                            var name: u8[>..] = [];
                            format_name_with_args(
                                p,
                                site.top_fn,
                                out_store,
                                outer_args_start,
                                outer_args_len,
                                name
                            );
                            name.append("::");
                            inspect_clean_ident(token_text_ro(p, ofn.token), name);
                            for exp_node in found {
                                if const_node_seen(emitted_nodes, exp_node) { continue; }
                                emitted_nodes.push(exp_node);
                                emit_const_expansion(
                                    p,
                                    site,
                                    exp_node,
                                    cn,
                                    name,
                                    outer_args_start,
                                    outer_args_len,
                                    subst,
                                    filter,
                                    options,
                                    out_store
                                );
                            }
                        }
                    }
                    // Also handle generic nested functions specialized inside outer_fn.
                    for nspec in scopes.specs {
                        if nspec.layout_only || nspec.original != cn { continue; }
                        if !spec_is_concrete(p, scopes, nspec) { continue; }
                        let nfn = p.symbols[nspec.symbol].node as i64;
                        if nfn < 0 || nfn >= p.nodes.len { continue; }
                        var found: i64[>..] = [];
                        find_expanded_const_nodes(
                            p,
                            scopes,
                            site,
                            p.nodes[nfn].right,
                            found
                        );
                        if found.len == 0 { continue; }
                        var n_cbs: i64[>..] = [];
                        if p.nodes[nfn].right >= 0 {
                            collect_bound_callbacks(p, p.nodes[nfn].right, n_cbs);
                        }
                        let nargs_start, nargs_len = collect_spec_type_args(
                            p,
                            scopes,
                            nspec,
                            n_cbs,
                            out_store
                        );
                        var name: u8[>..] = [];
                        format_name_with_args(
                            p,
                            site.top_fn,
                            out_store,
                            outer_args_start,
                            outer_args_len,
                            name
                        );
                        name.append("::");
                        format_name_with_args(
                            p,
                            site.owner_fn,
                            out_store,
                            nargs_start,
                            nargs_len,
                            name
                        );
                        for exp_node in found {
                            if const_node_seen(emitted_nodes, exp_node) { continue; }
                            emitted_nodes.push(exp_node);
                            emit_const_expansion(
                                p,
                                site,
                                exp_node,
                                nfn,
                                name,
                                nargs_start,
                                nargs_len,
                                subst,
                                filter,
                                options,
                                out_store
                            );
                        }
                    }
                }
            }
        }

        // 4. Fallback for settled coro fn that was never explicitly resumed.
        if emitted_nodes.len == 0 && is_coro {
            let decl_id = ofn.aux as i64;
            for fn_idx in 0..p.coro.fn_inst_nodes.len {
                let rfn = p.coro.fn_inst_nodes[fn_idx] as i64;
                let iid = p.coro.fn_inst_ids[fn_idx] as i64;
                if iid < 0 || iid >= p.coro.insts.len || p.coro.insts[iid].decl != decl_id {
                    continue;
                }
                let astart, alen, concrete = collect_coro_frame_type_args(p, rfn, out_store);
                if !concrete { continue; }
                var found: i64[>..] = [];
                find_expanded_const_nodes(
                    p,
                    scopes,
                    site,
                    p.nodes[rfn].right,
                    found
                );
                if found.len == 0 { continue; }
                var name: u8[>..] = [];
                format_name_with_args(
                    p,
                    site.owner_fn,
                    out_store,
                    astart,
                    alen,
                    name
                );
                for exp_node in found {
                    if const_node_seen(emitted_nodes, exp_node) { continue; }
                    emitted_nodes.push(exp_node);
                    emit_const_expansion(
                        p,
                        site,
                        exp_node,
                        rfn,
                        name,
                        astart,
                        alen,
                        empty_subst,
                        filter,
                        options,
                        out_store
                    );
                }
            }
        }
    }
}

// ---- Collecting and rendering lowered `coro fn` state machines ----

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

recursive fn coro_collect_yield_nodes(
    p: const Program&,
    node: i64,
    out: i64[>..]&
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    if n.kind == N_YIELD {
        out.push(node);
    }
    if n.kind == N_FUNCTION ||
        n.kind == N_FUNCTION_VALUE ||
        n.kind == N_STRUCT ||
        n.kind == N_ENUM ||
        n.kind == N_ALIAS {
        return;
    }
    var ch = n.first as i64;
    while ch >= 0 {
        coro_collect_yield_nodes(p, ch, out);
        ch = p.nodes[ch].next;
    }
    coro_collect_yield_nodes(p, n.left, out);
    if n.kind == N_VARIABLE {
        var init = n.right as i64;
        while init >= 0 {
            coro_collect_yield_nodes(p, init, out);
            init = p.nodes[init].next;
        }
    } else {
        coro_collect_yield_nodes(p, n.right, out);
    }
    if n.kind != N_CALL || (n.flags & F_DISPATCH) == 0 {
        coro_collect_yield_nodes(p, n.third, out);
    }
}

recursive fn coro_contains_yield(p: const Program&, node: i64) -> bool {
    if node < 0 || node >= p.nodes.len { return false; }
    let n: const Node& = p.nodes[node];
    if n.kind == N_YIELD { return true; }
    if n.kind == N_FUNCTION ||
        n.kind == N_FUNCTION_VALUE ||
        n.kind == N_STRUCT ||
        n.kind == N_ENUM ||
        n.kind == N_ALIAS {
        return false;
    }
    var ch = n.first as i64;
    while ch >= 0 {
        if coro_contains_yield(p, ch) { return true; }
        ch = p.nodes[ch].next;
    }
    if coro_contains_yield(p, n.left) { return true; }
    if n.kind == N_VARIABLE {
        var init = n.right as i64;
        while init >= 0 {
            if coro_contains_yield(p, init) { return true; }
            init = p.nodes[init].next;
        }
    } else if coro_contains_yield(p, n.right) {
        return true;
    }
    if (n.kind != N_CALL || (n.flags & F_DISPATCH) == 0) && coro_contains_yield(p, n.third) {
        return true;
    }
    return false;
}

// If `stmt` is directly a top-level yield statement, `let/var x = yield ...`,
// `x = yield ...`, or `N_EXPR_STMT` wrapping `N_YIELD`, return that `N_YIELD` node.
fn coro_stmt_top_yield(p: const Program&, stmt: i64) -> i64 {
    if stmt < 0 || stmt >= p.nodes.len { return -1; }
    let n: const Node& = p.nodes[stmt];
    if n.kind == N_YIELD { return stmt; }
    if n.kind == N_EXPR_STMT && n.left >= 0 && p.nodes[n.left].kind == N_YIELD {
        return n.left;
    }
    if n.kind == N_VARIABLE &&
        n.first < 0 &&
        n.right >= 0 &&
        p.nodes[n.right].next < 0 &&
        p.nodes[n.right].kind == N_YIELD {
        return n.right;
    }
    if n.kind == N_ASSIGN &&
        n.integer == T_ASSIGN &&
        n.right >= 0 &&
        p.nodes[n.right].kind == N_YIELD {
        return n.right;
    }
    return -1;
}

fn coro_collect_subtree_tags(
    p: const Program&,
    node: i64,
    tags: i64[>..]&
) {
    tags.clear();
    var ynodes: i64[>..] = [];
    coro_collect_yield_nodes(p, node, ynodes);
    for yn in ynodes {
        let yi = p.nodes[yn].aux as i64;
        if yi < 0 || yi >= p.coro.yields.len { continue; }
        let tag = p.coro.yields[yi].tag as i64;
        var seen = false;
        for t in tags {
            if t == tag {
                seen = true;
                break;
            }
        }
        if !seen {
            tags.push(tag);
        }
    }
}

fn render_tag_checks(
    tags: const i64[:],
    out: u8[>..]&,
    prefix_or: bool
) {
    for tag, i in tags {
        if prefix_or || i > 0 {
            out.append(" || ");
        }
        format(out, "resume_tag == ", tag);
    }
}

fn coro_type_hoistable(p: const Program&, type_id: i64) -> bool {
    if type_id < 0 || type_id >= p.types.len { return false; }
    let t: const Type& = p.types[type_id];
    if t.kind == TY_UNKNOWN ||
        t.kind == TY_VOID ||
        t.kind == TY_FN ||
        t.kind == TY_TUPLE ||
        (t.flags & TF_LINEAR) != 0 {
        return false;
    }
    if t.kind == TY_REF && (t.flags & TF_OPTIONAL) == 0 {
        return false;
    }
    return true;
}

fn render_coro_type_default(
    p: const Program&,
    type_id: i64,
    out: u8[>..]&
) {
    if type_id >= 0 && type_id < p.types.len && p.types[type_id].kind == TY_REF {
        out.append("null");
        return;
    }
    out.append("default<");
    inspect_render_type(p, type_id, out);
    out.append(">()");
}

fn coro_record_hoisted_var(
    p: const Program&,
    sym: i64,
    tok: i64,
    type_id: i64,
    slot_syms: const i64[:],
    out_syms: i64[>..]&,
    out_toks: i64[>..]&,
    out_types: i64[>..]&
) {
    if sym < 0 || tok < 0 || tok >= p.tokens.len { return; }
    if token_text_ro(p, tok) == "_" { return; }
    if !coro_type_hoistable(p, type_id) { return; }
    if i64_in_slice(slot_syms, sym) || i64_in_slice(out_syms, sym) { return; }
    out_syms.push(sym);
    out_toks.push(tok);
    out_types.push(type_id);
}

// Collect all non-slot locals in a Mode B coroutine that must be hoisted to
// function scope:
//  - `let/var x = yield ...;` resumed bindings,
//  - locals declared in a yield-free run before a yield-containing control-flow
//    statement or nested fn in the same block,
//  - value pattern bindings on yielding match arms.
recursive fn coro_collect_hoisted_vars_list(
    p: const Program&,
    first_stmt: i64,
    slot_syms: const i64[:],
    out_syms: i64[>..]&,
    out_toks: i64[>..]&,
    out_types: i64[>..]&
) {
    var cur = first_stmt;
    while cur >= 0 {
        let n: const Node& = p.nodes[cur];
        if n.kind == N_FUNCTION ||
            n.kind == N_FUNCTION_VALUE ||
            n.kind == N_STRUCT ||
            n.kind == N_ENUM ||
            n.kind == N_ALIAS {
            cur = n.next;
            continue;
        }
        // Check if this statement is a resumed variable binding `let x = yield ...;`.
        let top_y = coro_stmt_top_yield(p, cur);
        if top_y >= 0 && n.kind == N_VARIABLE && n.first < 0 && n.symbol >= 0 {
            let yi = p.nodes[top_y].aux as i64;
            if yi >= 0 && yi < p.coro.yields.len && p.coro.yields[yi].resumed_sym >= 0 {
                coro_record_hoisted_var(
                    p,
                    n.symbol,
                    n.token,
                    n.type_id,
                    slot_syms,
                    out_syms,
                    out_toks,
                    out_types
                );
            }
            cur = n.next;
            continue;
        }
        // Check if `cur` is a yield-free `N_VARIABLE` whose `if resume_tag == 0`
        // block will close before a later statement in the same block.
        if n.kind == N_VARIABLE && !coro_contains_yield(p, cur) {
            var run_end = cur;
            while run_end >= 0 &&
                p.nodes[run_end].kind != N_FUNCTION &&
                !coro_contains_yield(p, run_end) {
                run_end = p.nodes[run_end].next;
            }
            var merged_into_top_yield = false;
            if run_end >= 0 {
                let yn = coro_stmt_top_yield(p, run_end);
                if yn >= 0 && !coro_contains_yield(p, p.nodes[yn].left) {
                    merged_into_top_yield = true;
                }
            }
            if run_end >= 0 && !merged_into_top_yield {
                if n.first < 0 {
                    coro_record_hoisted_var(
                        p,
                        n.symbol,
                        n.token,
                        n.type_id,
                        slot_syms,
                        out_syms,
                        out_toks,
                        out_types
                    );
                } else {
                    var b = n.first as i64;
                    while b >= 0 {
                        coro_record_hoisted_var(
                            p,
                            p.nodes[b].symbol,
                            p.nodes[b].token,
                            p.nodes[b].type_id,
                            slot_syms,
                            out_syms,
                            out_toks,
                            out_types
                        );
                        b = p.nodes[b].next;
                    }
                }
            }
            cur = n.next;
            continue;
        }
        // Recurse into compound control-flow statements that contain yields.
        if coro_contains_yield(p, cur) {
            coro_collect_hoisted_vars_stmt(
                p,
                cur,
                slot_syms,
                out_syms,
                out_toks,
                out_types
            );
        }
        cur = n.next;
    }
}

// Returns true if every control-flow path through `node` terminates in `return`.
recursive fn coro_cf_always_returns(p: const Program&, node: i64) -> bool {
    if node < 0 || node >= p.nodes.len { return false; }
    let n: const Node& = p.nodes[node];
    if n.kind == N_RETURN { return true; }
    if n.kind == N_BLOCK {
        var st = n.first as i64;
        var last: i64 = -1;
        while st >= 0 {
            if p.nodes[st].kind != N_EMPTY && p.nodes[st].kind != N_FUNCTION {
                last = st;
            }
            st = p.nodes[st].next;
        }
        return last >= 0 && coro_cf_always_returns(p, last);
    }
    if n.kind == N_IF {
        return n.third >= 0 &&
            coro_cf_always_returns(p, n.right) &&
            coro_cf_always_returns(p, n.third);
    }
    if n.kind == N_MATCH {
        var arm = n.first as i64;
        if arm < 0 { return false; }
        while arm >= 0 {
            if !coro_cf_always_returns(p, p.nodes[arm].right) { return false; }
            arm = p.nodes[arm].next;
        }
        return true;
    }
    return false;
}

// Unwrap `N_EXPR_STMT` or tail `N_RETURN` (`F_CORO` wrapping `result_0 = <cf>`)
// when `<cf>` is an `N_MATCH` / `N_IF` / `N_BLOCK` whose arms all return.
fn coro_unwrap_tail_cf(p: const Program&, st: i64) -> i64 {
    if st < 0 || st >= p.nodes.len { return st; }
    let n: const Node& = p.nodes[st];
    if n.kind == N_EXPR_STMT && n.left >= 0 && n.left < p.nodes.len {
        let lk = p.nodes[n.left].kind;
        if lk == N_MATCH || lk == N_IF || lk == N_BLOCK { return n.left; }
    }
    if n.kind == N_RETURN &&
        (n.flags & F_CORO) != 0 &&
        n.first >= 0 &&
        p.nodes[n.first].next < 0 {
        let asn = n.first as i64;
        if p.nodes[asn].kind == N_ASSIGN && p.nodes[asn].right >= 0 {
            let rhs = unwrap_transparent_expr(p, p.nodes[asn].right);
            if rhs >= 0 && rhs < p.nodes.len {
                let rk = p.nodes[rhs].kind;
                if (rk == N_MATCH || rk == N_IF || rk == N_BLOCK) && coro_cf_always_returns(p, rhs) {
                    return rhs;
                }
            }
        }
    }
    return st;
}

recursive fn coro_collect_hoisted_vars_stmt(
    p: const Program&,
    node: i64,
    slot_syms: const i64[:],
    out_syms: i64[>..]&,
    out_toks: i64[>..]&,
    out_types: i64[>..]&
) {
    let eff = coro_unwrap_tail_cf(p, node);
    if eff < 0 || eff >= p.nodes.len { return; }
    let n: const Node& = p.nodes[eff];
    if n.kind == N_BLOCK {
        coro_collect_hoisted_vars_list(
            p,
            n.first,
            slot_syms,
            out_syms,
            out_toks,
            out_types
        );
        return;
    }
    if n.kind == N_IF {
        coro_collect_hoisted_vars_stmt(
            p,
            n.right,
            slot_syms,
            out_syms,
            out_toks,
            out_types
        );
        coro_collect_hoisted_vars_stmt(
            p,
            n.third,
            slot_syms,
            out_syms,
            out_toks,
            out_types
        );
        return;
    }
    if n.kind == N_WHILE || n.kind == N_LOOP || n.kind == N_FOR {
        coro_collect_hoisted_vars_stmt(
            p,
            n.right,
            slot_syms,
            out_syms,
            out_toks,
            out_types
        );
        return;
    }
    if n.kind == N_MATCH {
        var arm = n.first as i64;
        while arm >= 0 {
            let a: const Node& = p.nodes[arm];
            if coro_contains_yield(p, a.right) {
                if a.left >= 0 && p.nodes[a.left].left >= 0 {
                    let b = p.nodes[a.left].left as i64;
                    if (p.nodes[b].flags & F_REFERENCE) == 0 {
                        coro_record_hoisted_var(
                            p,
                            p.nodes[b].symbol,
                            p.nodes[b].token,
                            p.nodes[b].type_id,
                            slot_syms,
                            out_syms,
                            out_toks,
                            out_types
                        );
                    }
                }
                coro_collect_hoisted_vars_stmt(
                    p,
                    a.right,
                    slot_syms,
                    out_syms,
                    out_toks,
                    out_types
                );
            }
            arm = a.next;
        }
    }
}

recursive fn coro_collect_cf_helpers(
    p: const Program&,
    node: i64,
    cond_nodes: i64[>..]&,
    subj_nodes: i64[>..]&,
    arm_nodes: i64[>..]&
) {
    let eff = coro_unwrap_tail_cf(p, node);
    if eff < 0 || eff >= p.nodes.len { return; }
    let n: const Node& = p.nodes[eff];
    if n.kind == N_FUNCTION ||
        n.kind == N_FUNCTION_VALUE ||
        n.kind == N_STRUCT ||
        n.kind == N_ENUM ||
        n.kind == N_ALIAS {
        return;
    }
    if !coro_contains_yield(p, eff) { return; }
    if n.kind == N_IF {
        if coro_contains_yield(p, n.left) && !i64_in_slice(cond_nodes, eff) {
            cond_nodes.push(eff);
        }
        coro_collect_cf_helpers(
            p,
            n.right,
            cond_nodes,
            subj_nodes,
            arm_nodes
        );
        coro_collect_cf_helpers(
            p,
            n.third,
            cond_nodes,
            subj_nodes,
            arm_nodes
        );
        return;
    }
    if n.kind == N_WHILE {
        if coro_contains_yield(p, n.left) && !i64_in_slice(cond_nodes, eff) {
            cond_nodes.push(eff);
        }
        coro_collect_cf_helpers(
            p,
            n.right,
            cond_nodes,
            subj_nodes,
            arm_nodes
        );
        return;
    }
    if n.kind == N_LOOP || n.kind == N_FOR {
        coro_collect_cf_helpers(
            p,
            n.right,
            cond_nodes,
            subj_nodes,
            arm_nodes
        );
        return;
    }
    if n.kind == N_MATCH {
        if !i64_in_slice(arm_nodes, eff) {
            arm_nodes.push(eff);
        }
        if coro_contains_yield(p, n.left) && !i64_in_slice(subj_nodes, eff) {
            subj_nodes.push(eff);
        }
        var arm = n.first as i64;
        while arm >= 0 {
            coro_collect_cf_helpers(
                p,
                p.nodes[arm].right,
                cond_nodes,
                subj_nodes,
                arm_nodes
            );
            arm = p.nodes[arm].next;
        }
        return;
    }
    if n.kind == N_BLOCK {
        var st = n.first as i64;
        while st >= 0 {
            coro_collect_cf_helpers(
                p,
                st,
                cond_nodes,
                subj_nodes,
                arm_nodes
            );
            st = p.nodes[st].next;
        }
    }
}

fn coro_name_used(
    buf: const u8[:],
    used: const TextSpan[:],
    cand: const u8[:]
) -> bool {
    if cand == "frame" || cand == "resumed" || cand == "resume_tag" { return true; }
    for sp in used {
        if span_text(buf, sp) == cand { return true; }
    }
    return false;
}

fn render_coro_gated_resumed_assign(
    p: const Program&,
    yield_stmt: i64,
    yield_node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    let yi = p.nodes[yield_node].aux as i64;
    if yi < 0 || yi >= p.coro.yields.len || p.coro.yields[yi].resumed_sym < 0 { return; }
    let ps: const Node& = p.nodes[yield_stmt];
    if ps.kind == N_VARIABLE {
        render_indent(out, indent);
        if !coro_emit_sym_name(p, ctx, ps.symbol, out) {
            inspect_clean_ident(token_text_ro(p, ps.token), out);
        }
        out.append(" = resumed;\n");
    } else if ps.kind == N_ASSIGN {
        render_indent(out, indent);
        render_expr(
            p,
            ps.left,
            ctx,
            out,
            indent,
            0
        );
        out.append(" = resumed;\n");
    }
}

// Evaluate or resume a controlling expression (condition or match subject) that
// itself contains a `yield`, storing the value into `<prefix><target_id>`.
recursive fn render_coro_eval_yield_expr(
    p: const Program&,
    expr: i64,
    ctx: const RenderCtx&,
    prefix: const u8[:],
    target_id: i64,
    out: u8[>..]&,
    indent: i64
) {
    let eff = unwrap_transparent_expr(p, expr);
    if eff >= 0 &&
        eff < p.nodes.len &&
        p.nodes[eff].kind == N_YIELD &&
        !coro_contains_yield(p, p.nodes[eff].left) {
        let yi = p.nodes[eff].aux as i64;
        let run_ctx = RenderCtx {
            coro_inst: ctx.coro_inst,
            coro_loop_mode: false,
            coro_slots_hoisted: ctx.coro_slots_hoisted,
            coro_for_node: ctx.coro_for_node,
            owner_fn: ctx.owner_fn,
            subst: ctx.subst,
            callbacks: ctx.callbacks,
            coro_slot_syms: ctx.coro_slot_syms,
            coro_slot_tokens: ctx.coro_slot_tokens,
            hoisted_syms: ctx.hoisted_syms,
            hoisted_names: ctx.hoisted_names,
            hoisted_buf: ctx.hoisted_buf,
            hoisted_fns: ctx.hoisted_fns,
            cap_syms: ctx.cap_syms,
        };
        render_indent(out, indent);
        out.append("if resume_tag == 0 {\n");
        render_coro_yield_stmt(
            p,
            eff,
            run_ctx,
            out,
            indent + 1
        );
        render_indent(out, indent);
        if yi >= 0 && yi < p.coro.yields.len {
            format(out, "} else if resume_tag == ", p.coro.yields[yi].tag as i64, " {\n");
            render_indent(out, indent + 1);
            out.append("resume_tag = 0;\n");
            if p.coro.yields[yi].resumed_sym >= 0 {
                render_indent(out, indent + 1);
                format(out, prefix, target_id, " = resumed;\n");
            }
            render_indent(out, indent);
            out.append("}\n");
        } else {
            out.append("}\n");
        }
        return;
    }
    render_indent(out, indent);
    out.append("if resume_tag == 0");
    let _ = render_subtree_tag_checks(p, expr, out, true);
    out.append(" {\n");
    render_indent(out, indent + 1);
    format(out, prefix, target_id, " = ");
    render_expr(
        p,
        expr,
        ctx,
        out,
        indent + 1,
        0
    );
    out.append(";\n");
    render_indent(out, indent);
    out.append("}\n");
}

recursive fn render_coro_gated_if(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64,
    is_else_if: bool
) {
    let n: const Node& = p.nodes[node];
    let cond_yields = coro_contains_yield(p, n.left);
    if cond_yields {
        render_coro_eval_yield_expr(
            p,
            n.left,
            ctx,
            "__cond_",
            node,
            out,
            indent
        );
        render_indent(out, indent);
        format(out, "if (resume_tag == 0 && __cond_", node, ")");
    } else {
        if !is_else_if {
            render_indent(out, indent);
        }
        out.append("if (resume_tag == 0 && (");
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            0
        );
        out.append("))");
    }
    let _ = render_subtree_tag_checks(p, n.right, out, true);
    out.append(" {\n");
    let first_then = if n.right >= 0 && n.right < p.nodes.len {
        p.nodes[n.right].first as i64
    } else { -1 };
    render_coro_gated_list(
        p,
        first_then,
        ctx,
        out,
        indent + 1,
        false,
        -1,
        false
    );
    render_indent(out, indent);
    out.push('}');
    if n.third >= 0 && n.third < p.nodes.len {
        if p.nodes[n.third].kind == N_IF {
            if coro_contains_yield(p, p.nodes[n.third].left) {
                out.append(" else if resume_tag == 0");
                let _ = render_subtree_tag_checks(p, n.third, out, true);
                out.append(" {\n");
                render_coro_gated_if(
                    p,
                    n.third,
                    ctx,
                    out,
                    indent + 1,
                    false
                );
                render_indent(out, indent);
                out.append("}\n");
                return;
            }
            out.append(" else ");
            render_coro_gated_if(
                p,
                n.third,
                ctx,
                out,
                indent,
                true
            );
            return;
        }
        out.append(" else if resume_tag == 0");
        let _ = render_subtree_tag_checks(p, n.third, out, true);
        out.append(" {\n");
        render_coro_gated_list(
            p,
            p.nodes[n.third].first,
            ctx,
            out,
            indent + 1,
            false,
            -1,
            false
        );
        render_indent(out, indent);
        out.push('}');
    }
    out.push('\n');
}

// Linear O(d) match lowering: select arm index in `match` when `resume_tag == 0`,
// then emit each yielding arm body ONCE outside `match`.
recursive fn render_coro_gated_match(
    p: const Program&,
    node: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    let n: const Node& = p.nodes[node];
    let subj_yields = coro_contains_yield(p, n.left);
    if subj_yields {
        render_coro_eval_yield_expr(
            p,
            n.left,
            ctx,
            "__subj_",
            node,
            out,
            indent
        );
    }
    let run_ctx = RenderCtx {
        coro_inst: ctx.coro_inst,
        coro_loop_mode: false,
        coro_slots_hoisted: ctx.coro_slots_hoisted,
        coro_for_node: ctx.coro_for_node,
        owner_fn: ctx.owner_fn,
        subst: ctx.subst,
        callbacks: ctx.callbacks,
        coro_slot_syms: ctx.coro_slot_syms,
        coro_slot_tokens: ctx.coro_slot_tokens,
        hoisted_syms: ctx.hoisted_syms,
        hoisted_names: ctx.hoisted_names,
        hoisted_buf: ctx.hoisted_buf,
        hoisted_fns: ctx.hoisted_fns,
        cap_syms: ctx.cap_syms,
    };
    render_indent(out, indent);
    out.append("if resume_tag == 0 {\n");
    render_indent(out, indent + 1);
    format(out, "__arm_", node, " = -1;\n");
    render_indent(out, indent + 1);
    out.append("match ");
    if subj_yields {
        format(out, "__subj_", node);
    } else {
        render_expr(
            p,
            n.left,
            run_ctx,
            out,
            indent + 1,
            0
        );
    }
    out.append(" {\n");
    var arm = n.first as i64;
    var arm_idx = 0;
    while arm >= 0 {
        let a: const Node& = p.nodes[arm];
        let has_yield = coro_contains_yield(p, a.right);
        let pat_bind = if a.left >= 0 && a.left < p.nodes.len {
            p.nodes[a.left].left as i64
        } else { -1 };
        let hoisted_pat = pat_bind >= 0 &&
            sym_is_hoisted_coro_local(ctx, p.nodes[pat_bind].symbol);
        let select_arm = has_yield && (pat_bind < 0 || hoisted_pat);

        render_indent(out, indent + 2);
        render_pattern(
            p,
            a.left,
            run_ctx,
            out,
            indent + 2,
            if select_arm && hoisted_pat { pat_bind } else { -1 }
        );
        out.append(" => ");
        if select_arm {
            out.append("{\n");
            if hoisted_pat {
                render_indent(out, indent + 3);
                if !coro_emit_sym_name(p, ctx, p.nodes[pat_bind].symbol, out) {
                    inspect_clean_ident(token_text_ro(p, p.nodes[pat_bind].token), out);
                }
                format(out, " = __pat_", pat_bind, ";\n");
            }
            render_indent(out, indent + 3);
            format(out, "__arm_", node, " = ", arm_idx, ";\n");
            render_indent(out, indent + 2);
            out.append("},\n");
        } else if has_yield && a.right >= 0 && p.nodes[a.right].kind == N_BLOCK {
            out.append("{\n");
            render_coro_gated_list(
                p,
                p.nodes[a.right].first,
                ctx,
                out,
                indent + 3,
                false,
                -1,
                false
            );
            render_indent(out, indent + 2);
            out.append("},\n");
        } else {
            render_expr(
                p,
                a.right,
                run_ctx,
                out,
                indent + 2,
                0
            );
            out.append(",\n");
        }
        arm = a.next;
        arm_idx++;
    }
    render_indent(out, indent + 1);
    out.append("}\n");
    render_indent(out, indent);
    out.append("}\n");

    // Emit each yielding arm body ONCE, gated by its arm index or resume tags.
    var rarm = n.first as i64;
    var ridx = 0;
    while rarm >= 0 {
        let a: const Node& = p.nodes[rarm];
        if coro_contains_yield(p, a.right) {
            let pat_bind = if a.left >= 0 && a.left < p.nodes.len {
                p.nodes[a.left].left as i64
            } else { -1 };
            let hoisted_pat = pat_bind >= 0 &&
                sym_is_hoisted_coro_local(ctx, p.nodes[pat_bind].symbol);
            let selected = pat_bind < 0 || hoisted_pat;
            if selected || coro_subtree_tag_count(p, a.right) > 0 {
                render_indent(out, indent);
                out.append("if ");
                if selected {
                    format(out, "(resume_tag == 0 && __arm_", node, " == ", ridx, ")");
                    let _ = render_subtree_tag_checks(p, a.right, out, true);
                } else {
                    let _ = render_subtree_tag_checks(p, a.right, out, false);
                }
                out.append(" {\n");
                if a.right >= 0 && p.nodes[a.right].kind == N_BLOCK {
                    render_coro_gated_list(
                        p,
                        p.nodes[a.right].first,
                        ctx,
                        out,
                        indent + 1,
                        false,
                        -1,
                        false
                    );
                } else if a.right >= 0 {
                    render_coro_gated_stmt(
                        p,
                        a.right,
                        ctx,
                        out,
                        indent + 1
                    );
                }
                render_indent(out, indent);
                out.append("}\n");
            }
        }
        rarm = a.next;
        ridx++;
    }
}

recursive fn render_coro_gated_stmt(
    p: const Program&,
    st: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64
) {
    let eff = coro_unwrap_tail_cf(p, st);
    let n: const Node& = p.nodes[eff];
    let k = n.kind;
    if k == N_FOR && (n.flags & F_CORO) != 0 {
        render_coro_for_stmt(
            p,
            eff,
            ctx,
            out,
            indent
        );
        return;
    }
    if k == N_WHILE {
        let inner_ctx = RenderCtx {
            coro_inst: ctx.coro_inst,
            coro_loop_mode: ctx.coro_loop_mode,
            coro_slots_hoisted: ctx.coro_slots_hoisted,
            coro_for_node: -1,
            owner_fn: ctx.owner_fn,
            subst: ctx.subst,
            callbacks: ctx.callbacks,
            coro_slot_syms: ctx.coro_slot_syms,
            coro_slot_tokens: ctx.coro_slot_tokens,
            hoisted_syms: ctx.hoisted_syms,
            hoisted_names: ctx.hoisted_names,
            hoisted_buf: ctx.hoisted_buf,
            hoisted_fns: ctx.hoisted_fns,
            cap_syms: ctx.cap_syms,
        };
        let first_bst = if n.right >= 0 && n.right < p.nodes.len {
            p.nodes[n.right].first as i64
        } else { -1 };
        if coro_contains_yield(p, n.left) {
            let all_tags = coro_subtree_tag_count(p, eff);
            let total_yields = if ctx.coro_inst >= 0 && ctx.coro_inst < p.coro.insts.len {
                p.coro.insts[ctx.coro_inst].yield_count as i64
            } else { 0 };
            let need_outer = all_tags < total_yields;
            var cur_indent = indent;
            if need_outer {
                render_indent(out, cur_indent);
                out.append("if resume_tag == 0");
                let _ = render_subtree_tag_checks(p, eff, out, true);
                out.append(" {\n");
                cur_indent++;
            }
            render_indent(out, cur_indent);
            out.append("loop {\n");
            render_coro_eval_yield_expr(
                p,
                n.left,
                ctx,
                "__cond_",
                eff,
                out,
                cur_indent + 1
            );
            render_indent(out, cur_indent + 1);
            format(out, "if resume_tag == 0 && !__cond_", eff, " {\n");
            render_indent(out, cur_indent + 2);
            out.append("break;\n");
            render_indent(out, cur_indent + 1);
            out.append("}\n");
            render_coro_gated_list(
                p,
                first_bst,
                inner_ctx,
                out,
                cur_indent + 1,
                false,
                -1,
                false
            );
            render_indent(out, cur_indent);
            out.append("}\n");
            if need_outer {
                render_indent(out, indent);
                out.append("}\n");
            }
            return;
        }
        render_indent(out, indent);
        out.append("while (resume_tag == 0 && (");
        render_expr(
            p,
            n.left,
            ctx,
            out,
            indent,
            0
        );
        out.append("))");
        let _ = render_subtree_tag_checks(p, n.right, out, true);
        out.append(" {\n");
        render_coro_gated_list(
            p,
            first_bst,
            inner_ctx,
            out,
            indent + 1,
            false,
            -1,
            false
        );
        render_indent(out, indent);
        out.append("}\n");
        return;
    }
    if k == N_LOOP {
        let body_tag_count = coro_subtree_tag_count(p, n.right);
        let total_yields = if ctx.coro_inst >= 0 && ctx.coro_inst < p.coro.insts.len {
            p.coro.insts[ctx.coro_inst].yield_count as i64
        } else { 0 };
        let need_outer = body_tag_count < total_yields;
        var cur_indent = indent;
        if need_outer {
            render_indent(out, cur_indent);
            out.append("if resume_tag == 0");
            let _ = render_subtree_tag_checks(p, n.right, out, true);
            out.append(" {\n");
            cur_indent++;
        }
        let inner_ctx = RenderCtx {
            coro_inst: ctx.coro_inst,
            coro_loop_mode: ctx.coro_loop_mode,
            coro_slots_hoisted: ctx.coro_slots_hoisted,
            coro_for_node: -1,
            owner_fn: ctx.owner_fn,
            subst: ctx.subst,
            callbacks: ctx.callbacks,
            coro_slot_syms: ctx.coro_slot_syms,
            coro_slot_tokens: ctx.coro_slot_tokens,
            hoisted_syms: ctx.hoisted_syms,
            hoisted_names: ctx.hoisted_names,
            hoisted_buf: ctx.hoisted_buf,
            hoisted_fns: ctx.hoisted_fns,
            cap_syms: ctx.cap_syms,
        };
        render_indent(out, cur_indent);
        out.append("loop {\n");
        let first_bst = if n.right >= 0 && n.right < p.nodes.len {
            p.nodes[n.right].first as i64
        } else { -1 };
        render_coro_gated_list(
            p,
            first_bst,
            inner_ctx,
            out,
            cur_indent + 1,
            false,
            -1,
            false
        );
        render_indent(out, cur_indent);
        out.append("}\n");
        if need_outer {
            render_indent(out, indent);
            out.append("}\n");
        }
        return;
    }
    if k == N_IF {
        render_coro_gated_if(
            p,
            eff,
            ctx,
            out,
            indent,
            false
        );
        return;
    }
    if k == N_MATCH {
        render_coro_gated_match(
            p,
            eff,
            ctx,
            out,
            indent
        );
        return;
    }
    if k == N_BLOCK {
        render_indent(out, indent);
        if (n.flags & F_EARLY) != 0 {
            out.append("block ");
        }
        out.append("{\n");
        render_coro_gated_list(
            p,
            n.first,
            ctx,
            out,
            indent + 1,
            false,
            -1,
            false
        );
        render_indent(out, indent);
        out.append("}\n");
        return;
    }
    // Fallback for a yield nested inside a larger expression.
    render_indent(out, indent);
    out.append("if resume_tag == 0");
    let _ = render_subtree_tag_checks(p, eff, out, true);
    out.append(" {\n");
    let is_tail = (n.flags & F_TAIL) != 0;
    render_stmt(
        p,
        eff,
        ctx,
        out,
        indent + 1,
        is_tail
    );
    render_indent(out, indent);
    out.append("}\n");
}

recursive fn render_coro_gated_list(
    p: const Program&,
    first_stmt: i64,
    ctx: const RenderCtx&,
    out: u8[>..]&,
    indent: i64,
    top_level: bool,
    for_bind_node: i64,
    for_has_end: bool
) {
    let run_ctx = RenderCtx {
        coro_inst: ctx.coro_inst,
        coro_loop_mode: false,
        coro_slots_hoisted: ctx.coro_slots_hoisted,
        coro_for_node: ctx.coro_for_node,
        owner_fn: ctx.owner_fn,
        subst: ctx.subst,
        callbacks: ctx.callbacks,
        coro_slot_syms: ctx.coro_slot_syms,
        coro_slot_tokens: ctx.coro_slot_tokens,
        hoisted_syms: ctx.hoisted_syms,
        hoisted_names: ctx.hoisted_names,
        hoisted_buf: ctx.hoisted_buf,
        hoisted_fns: ctx.hoisted_fns,
        cap_syms: ctx.cap_syms,
    };
    var emitted_for_bind = for_bind_node < 0;
    var cur = first_stmt;
    while cur >= 0 {
        if p.nodes[cur].kind == N_FUNCTION {
            // Skip top-level nested fns already hoisted above `match resume_tag`.
            if !(top_level && i64_in_slice(ctx.hoisted_fns, cur)) {
                render_stmt(
                    p,
                    cur,
                    ctx,
                    out,
                    indent,
                    false
                );
            }
            cur = p.nodes[cur].next;
            continue;
        }

        // Group consecutive yield-free statements into a single `resume_tag == 0` run.
        var run_end = cur;
        while run_end >= 0 &&
            !(p.nodes[run_end].kind == N_FUNCTION &&
                (!top_level || i64_in_slice(ctx.hoisted_fns, run_end))) &&
            !coro_contains_yield(p, run_end) {
            run_end = p.nodes[run_end].next;
        }

        // If immediately followed by a top-level yield statement, merge the run
        // with the yield's `resume_tag == 0` suspend branch so pre-yield locals
        // remain in scope for the yielded expression.
        var follow_yn: i64 = -1;
        if run_end >= 0 {
            let yn = coro_stmt_top_yield(p, run_end);
            if yn >= 0 && !coro_contains_yield(p, p.nodes[yn].left) {
                follow_yn = yn;
            }
        }

        if follow_yn >= 0 {
            let yi = p.nodes[follow_yn].aux as i64;
            render_indent(out, indent);
            out.append("if resume_tag == 0 {\n");
            if !emitted_for_bind {
                render_coro_for_loop_bindings_node(
                    p,
                    for_bind_node,
                    run_ctx,
                    for_has_end,
                    out,
                    indent + 1
                );
                emitted_for_bind = true;
            }
            var r = cur;
            while r != run_end && r >= 0 {
                let is_tail = (p.nodes[r].flags & F_TAIL) != 0;
                render_stmt(
                    p,
                    r,
                    run_ctx,
                    out,
                    indent + 1,
                    is_tail
                );
                r = p.nodes[r].next;
            }
            render_coro_yield_stmt(
                p,
                follow_yn,
                run_ctx,
                out,
                indent + 1
            );
            render_indent(out, indent);
            if yi >= 0 && yi < p.coro.yields.len {
                format(out, "} else if resume_tag == ", p.coro.yields[yi].tag as i64, " {\n");
                render_indent(out, indent + 1);
                out.append("resume_tag = 0;\n");
                render_coro_gated_resumed_assign(
                    p,
                    run_end,
                    follow_yn,
                    run_ctx,
                    out,
                    indent + 1
                );
                render_indent(out, indent);
                out.append("}\n");
            } else {
                out.append("}\n");
            }
            cur = p.nodes[run_end].next;
            continue;
        }

        if !emitted_for_bind || run_end != cur {
            // Trailing yield-free statements at top level after all yields only
            // execute once `resume_tag` has already returned to 0.
            var has_more_non_fn = false;
            var probe = run_end;
            while probe >= 0 {
                if !(top_level && p.nodes[probe].kind == N_FUNCTION && i64_in_slice(
                    ctx.hoisted_fns,
                    probe
                )) {
                    has_more_non_fn = true;
                    break;
                }
                probe = p.nodes[probe].next;
            }
            let unguarded_tail = top_level && !has_more_non_fn && emitted_for_bind;
            if unguarded_tail {
                var r = cur;
                while r != run_end && r >= 0 {
                    let is_tail = (p.nodes[r].flags & F_TAIL) != 0;
                    render_stmt(
                        p,
                        r,
                        run_ctx,
                        out,
                        indent,
                        is_tail
                    );
                    r = p.nodes[r].next;
                }
            } else {
                render_indent(out, indent);
                out.append("if resume_tag == 0 {\n");
                if !emitted_for_bind {
                    render_coro_for_loop_bindings_node(
                        p,
                        for_bind_node,
                        run_ctx,
                        for_has_end,
                        out,
                        indent + 1
                    );
                    emitted_for_bind = true;
                }
                var r = cur;
                while r != run_end && r >= 0 {
                    let is_tail = (p.nodes[r].flags & F_TAIL) != 0;
                    render_stmt(
                        p,
                        r,
                        run_ctx,
                        out,
                        indent + 1,
                        is_tail
                    );
                    r = p.nodes[r].next;
                }
                render_indent(out, indent);
                out.append("}\n");
            }
            cur = run_end;
            continue;
        }

        // Control-flow statement containing yields (`for`, `while`, `loop`, `if`, `match`, block).
        render_coro_gated_stmt(
            p,
            cur,
            ctx,
            out,
            indent
        );
        cur = p.nodes[cur].next;
    }

    if !emitted_for_bind {
        render_indent(out, indent);
        out.append("if resume_tag == 0 {\n");
        render_coro_for_loop_bindings_node(
            p,
            for_bind_node,
            run_ctx,
            for_has_end,
            out,
            indent + 1
        );
        render_indent(out, indent);
        out.append("}\n");
    }
}

fn render_coro_done_return(
    p: const Program&,
    inst_id: i64,
    out: u8[>..]&,
    indent: i64
) {
    render_indent(out, indent);
    let yt = p.coro.insts[inst_id].yield_type as i64;
    if yt >= 0 {
        out.append("return default<");
        inspect_render_type(p, yt, out);
        out.append(">(), false;\n");
    } else {
        out.append("return false;\n");
    }
}

// Mode A: sequential top-level yields split cleanly into per-tag `match` arms.
fn render_coro_sequential_body(
    p: const Program&,
    inst_id: i64,
    stmts: const i64[:],
    ctx: const RenderCtx&,
    out: u8[>..]&
) {
    render_indent(out, 1);
    out.append("match frame.coro_state.tag {\n");

    // Emit arm 0 (NEW) followed by one arm per yield tag.
    var seg_start = 0;
    var cur_tag: i64 = CORO_TAG_NEW;
    var prev_yield_stmt: i64 = -1;
    var prev_yield_node: i64 = -1;
    loop {
        render_indent(out, 2);
        format(out, cur_tag, " => {\n");
        render_indent(out, 3);
        out.append("frame.coro_state.tag = 2;\n");

        // Restore kept locals from the previous yield point when resuming.
        if prev_yield_node >= 0 {
            let pyi = p.nodes[prev_yield_node].aux as i64;
            if pyi >= 0 && pyi < p.coro.yields.len {
                let py: const CoroYield& = p.coro.yields[pyi];
                let kstart = py.kept_start as i64;
                let klen = py.kept_len as i64;
                for ki in kstart..kstart + klen {
                    let kp: const CoroKept& = p.coro.kept[ki];
                    if kp.load_node < 0 || kp.sym < 0 || kp.sym >= p.symbols.len { continue; }
                    render_indent(out, 3);
                    out.append("var ");
                    inspect_clean_ident(token_text_ro(p, p.nodes[kp.load_node].token), out);
                    out.append(": ");
                    inspect_render_type(
                        p,
                        p.symbols[kp.sym].type_id,
                        out,
                        0,
                        false
                    );
                    out.append(" = ");
                    render_expr(
                        p,
                        kp.load_node,
                        ctx,
                        out,
                        3,
                        0
                    );
                    out.append(";\n");
                }
                if py.resumed_sym >= 0 && prev_yield_stmt >= 0 {
                    let ps: const Node& = p.nodes[prev_yield_stmt];
                    if ps.kind == N_VARIABLE {
                        render_indent(out, 3);
                        out.append(if (ps.flags & F_VAR) != 0 { "var " } else { "let " });
                        if !coro_emit_sym_name(p, ctx, ps.symbol, out) {
                            inspect_clean_ident(token_text_ro(p, ps.token), out);
                        }
                        out.append(" = resumed;\n");
                    } else if ps.kind == N_ASSIGN {
                        render_indent(out, 3);
                        render_expr(
                            p,
                            ps.left,
                            ctx,
                            out,
                            3,
                            0
                        );
                        out.append(" = resumed;\n");
                    }
                }
            }
        }

        // Emit statements up to the next top-level yield (or end of body).
        var next_yield_idx = -1;
        var next_yield_node = -1;
        for si in seg_start..stmts.len {
            let yn = coro_stmt_top_yield(p, stmts[si]);
            if yn >= 0 {
                next_yield_idx = si;
                next_yield_node = yn;
                break;
            }
            let is_tail = (p.nodes[stmts[si]].flags & F_TAIL) != 0;
            render_stmt(
                p,
                stmts[si],
                ctx,
                out,
                3,
                is_tail
            );
        }
        if next_yield_node >= 0 {
            render_coro_yield_suspend(
                p,
                next_yield_node,
                ctx,
                out,
                3
            );
        }
        render_indent(out, 2);
        out.append("},\n");

        if next_yield_idx < 0 { break; }
        let nyi = p.nodes[next_yield_node].aux as i64;
        if nyi < 0 || nyi >= p.coro.yields.len { break; }
        cur_tag = p.coro.yields[nyi].tag;
        prev_yield_stmt = stmts[next_yield_idx];
        prev_yield_node = next_yield_node;
        seg_start = next_yield_idx + 1;
    }

    // DONE and RUNNING/invalid arms.
    render_indent(out, 2);
    out.append("1 => {\n");
    render_coro_done_return(
        p,
        inst_id,
        out,
        3
    );
    render_indent(out, 2);
    out.append("},\n");
    render_indent(out, 2);
    out.append("_ => {\n");
    render_indent(out, 3);
    out.append("abort(\"invalid or running coroutine state\");\n");
    render_indent(out, 2);
    out.append("},\n");
    render_indent(out, 1);
    out.append("}\n");
}

// Inspect a nested `fn` inside a coroutine body to see whether it captures
// body-local variables (and whether any captured body-local is a kept slot).
recursive fn coro_fn_capture_walk(
    p: const Program&,
    node: i64,
    nested_fn: i64,
    rfn: i64,
    prologue_syms: const i64[:],
    slot_syms: const i64[:],
    captures_body_local: bool&,
    captures_slot_local: bool&
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    if n.kind == N_NAME && n.symbol >= 0 && n.symbol < p.symbols.len {
        let s: const Symbol& = p.symbols[n.symbol];
        if (s.flags & (S_FUNCTION | S_TYPE | S_GLOBAL | S_BUILTIN | S_PARAMETER)) == 0 &&
            s.owner == rfn &&
            !fn_owner_is_inside(p, s.owner, nested_fn) &&
            !i64_in_slice(prologue_syms, n.symbol) {
            captures_body_local = true;
            if i64_in_slice(slot_syms, n.symbol) {
                captures_slot_local = true;
            }
        }
    }
    if n.kind == N_STRUCT || n.kind == N_ENUM || n.kind == N_ALIAS || n.kind == N_IMPORT {
        return;
    }
    var ch = n.first as i64;
    while ch >= 0 {
        coro_fn_capture_walk(
            p,
            ch,
            nested_fn,
            rfn,
            prologue_syms,
            slot_syms,
            captures_body_local,
            captures_slot_local
        );
        ch = p.nodes[ch].next;
    }
    if n.kind != N_FUNCTION && n.kind != N_FUNCTION_VALUE {
        coro_fn_capture_walk(
            p,
            n.left,
            nested_fn,
            rfn,
            prologue_syms,
            slot_syms,
            captures_body_local,
            captures_slot_local
        );
    }
    if n.kind == N_VARIABLE {
        var init = n.right as i64;
        while init >= 0 {
            coro_fn_capture_walk(
                p,
                init,
                nested_fn,
                rfn,
                prologue_syms,
                slot_syms,
                captures_body_local,
                captures_slot_local
            );
            init = p.nodes[init].next;
        }
    } else {
        coro_fn_capture_walk(
            p,
            n.right,
            nested_fn,
            rfn,
            prologue_syms,
            slot_syms,
            captures_body_local,
            captures_slot_local
        );
    }
    if n.kind != N_FUNCTION &&
        n.kind != N_FUNCTION_VALUE &&
        (n.kind != N_CALL || (n.flags & F_DISPATCH) == 0) {
        coro_fn_capture_walk(
            p,
            n.third,
            nested_fn,
            rfn,
            prologue_syms,
            slot_syms,
            captures_body_local,
            captures_slot_local
        );
    }
}

recursive fn coro_stmt_uses_sym(
    p: const Program&,
    node: i64,
    sym: i64
) -> bool {
    if node < 0 || node >= p.nodes.len || sym < 0 { return false; }
    let n: const Node& = p.nodes[node];
    if (n.kind == N_NAME || n.kind == N_CALL) && n.symbol == sym { return true; }
    if n.kind == N_STRUCT || n.kind == N_ENUM || n.kind == N_ALIAS || n.kind == N_IMPORT {
        return false;
    }
    var ch = n.first as i64;
    while ch >= 0 {
        if coro_stmt_uses_sym(p, ch, sym) { return true; }
        ch = p.nodes[ch].next;
    }
    if coro_stmt_uses_sym(p, n.left, sym) { return true; }
    if n.kind == N_VARIABLE {
        var init = n.right as i64;
        while init >= 0 {
            if coro_stmt_uses_sym(p, init, sym) { return true; }
            init = p.nodes[init].next;
        }
    } else if coro_stmt_uses_sym(p, n.right, sym) {
        return true;
    }
    if (n.kind != N_CALL || (n.flags & F_DISPATCH) == 0) &&
        coro_stmt_uses_sym(p, n.third, sym) {
        return true;
    }
    return false;
}

fn coro_fn_used_after_yield(p: const Program&, fn_stmt: i64) -> bool {
    if fn_stmt < 0 || fn_stmt >= p.nodes.len { return false; }
    let sym = p.nodes[fn_stmt].symbol as i64;
    if sym < 0 { return false; }
    var seen_yield = false;
    var q = p.nodes[fn_stmt].next as i64;
    while q >= 0 {
        if seen_yield && coro_stmt_uses_sym(p, q, sym) { return true; }
        if coro_contains_yield(p, q) {
            seen_yield = true;
        }
        q = p.nodes[q].next;
    }
    return false;
}

// Mode B: control-flow/looping coroutine with state-slot declarations,
// disambiguated hoisted locals, control-flow condition/arm temporaries,
// `match resume_tag` restoration arms, and `resume_tag`-gated control flow.
fn render_coro_control_flow_body(
    p: const Program&,
    inst_id: i64,
    rfn: i64,
    hoisted_fns: const i64[:],
    first_post_stmt: i64,
    stmts: const i64[:],
    yield_nodes: const i64[:],
    slot_syms: const i64[:],
    slot_tokens: const i64[:],
    prologue_syms: const i64[:],
    callbacks: const i64[:],
    out: u8[>..]&
) {
    let inst: const CoroInst& = p.coro.insts[inst_id];
    let state_struct = inst.state_struct as i64;
    let frame_decl = p.types[inst.frame_type].declaration as i64;

    // Track already-used names (frame fields, prologue locals, state slots) so
    // hoisted non-slot locals never shadow an outer parameter or slot.
    var used_buf: u8[>..] = [];
    var used_spans: TextSpan[>..] = [];
    var tmp_name: u8[>..] = [];
    var ffld = p.nodes[frame_decl].first as i64;
    while ffld >= 0 {
        if (p.nodes[ffld].flags & F_HIDDEN) == 0 {
            tmp_name.clear();
            inspect_clean_ident(token_text_ro(p, p.nodes[ffld].token), tmp_name);
            used_spans.push(span_push(used_buf, tmp_name));
        }
        ffld = p.nodes[ffld].next;
    }
    for ps in prologue_syms {
        if ps >= 0 && ps < p.symbols.len {
            tmp_name.clear();
            inspect_clean_ident(token_text_ro(p, p.symbols[ps].name_token), tmp_name);
            used_spans.push(span_push(used_buf, tmp_name));
        }
    }

    // 1. Declare kept locals and loop counters from `state_struct` at function scope.
    var sfld = p.nodes[state_struct].first as i64;
    var sidx = 0;
    while sfld >= 0 {
        if sidx >= inst.first_slot {
            let fn_n: const Node& = p.nodes[sfld];
            tmp_name.clear();
            inspect_clean_ident(token_text_ro(p, fn_n.token), tmp_name);
            used_spans.push(span_push(used_buf, tmp_name));
            render_indent(out, 1);
            out.append("var ");
            out.append(tmp_name);
            out.append(": ");
            inspect_render_type(p, fn_n.type_id, out);
            out.append(" = ");
            render_coro_type_default(p, fn_n.type_id, out);
            out.append(";\n");
        }
        sfld = p.nodes[sfld].next;
        sidx++;
    }

    // 2. Collect and pre-declare hoisted non-slot locals with unique symbol-keyed names.
    var hoisted_syms: i64[>..] = [];
    var hoisted_toks: i64[>..] = [];
    var hoisted_types: i64[>..] = [];
    coro_collect_hoisted_vars_list(
        p,
        first_post_stmt,
        slot_syms,
        hoisted_syms,
        hoisted_toks,
        hoisted_types
    );
    var hoisted_buf: u8[>..] = [];
    var hoisted_names: TextSpan[>..] = [];
    for hsym, hi in hoisted_syms {
        tmp_name.clear();
        inspect_clean_ident(token_text_ro(p, hoisted_toks[hi]), tmp_name);
        if coro_name_used(used_buf, used_spans, tmp_name) {
            var base: u8[>..] = [];
            base.append(tmp_name);
            var nidx = 1;
            loop {
                tmp_name.clear();
                format(tmp_name, "__local_", base, "_", nidx);
                if !coro_name_used(used_buf, used_spans, tmp_name) { break; }
                nidx++;
            }
        }
        used_spans.push(span_push(used_buf, tmp_name));
        hoisted_names.push(span_push(hoisted_buf, tmp_name));
        render_indent(out, 1);
        out.append("var ");
        out.append(tmp_name);
        out.append(": ");
        inspect_render_type(p, hoisted_types[hi], out);
        out.append(" = ");
        render_coro_type_default(p, hoisted_types[hi], out);
        out.append(";\n");
    }

    // 3. Collect and pre-declare control-flow condition, subject, and arm temps.
    var cond_nodes: i64[>..] = [];
    var subj_nodes: i64[>..] = [];
    var arm_nodes: i64[>..] = [];
    for st in stmts {
        coro_collect_cf_helpers(
            p,
            st,
            cond_nodes,
            subj_nodes,
            arm_nodes
        );
    }
    for cn in cond_nodes {
        render_indent(out, 1);
        format(out, "var __cond_", cn, ": bool = false;\n");
    }
    for sn in subj_nodes {
        let sty = p.nodes[p.nodes[sn].left].type_id as i64;
        if coro_type_hoistable(p, sty) {
            render_indent(out, 1);
            format(out, "var __subj_", sn, ": ");
            inspect_render_type(p, sty, out);
            out.append(" = ");
            render_coro_type_default(p, sty, out);
            out.append(";\n");
        }
    }
    for an in arm_nodes {
        render_indent(out, 1);
        format(out, "var __arm_", an, ": i64 = -1;\n");
    }

    var empty_subst: TypeSubst[>..] = [];
    var empty_caps: i64[>..] = [];
    let ctx = RenderCtx {
        coro_inst: inst_id,
        coro_loop_mode: true,
        coro_slots_hoisted: true,
        coro_for_node: -1,
        owner_fn: rfn,
        subst: empty_subst,
        callbacks: callbacks,
        coro_slot_syms: slot_syms,
        coro_slot_tokens: slot_tokens,
        hoisted_syms: hoisted_syms,
        hoisted_names: hoisted_names,
        hoisted_buf: hoisted_buf,
        hoisted_fns: hoisted_fns,
        cap_syms: empty_caps,
    };

    for cb, ci in callbacks {
        render_callback_helper(
            p,
            cb,
            ci,
            ctx,
            out,
            1
        );
    }
    for hf in hoisted_fns {
        render_stmt(
            p,
            hf,
            ctx,
            out,
            1,
            false
        );
    }

    render_indent(out, 1);
    out.append("var resume_tag = frame.coro_state.tag;\n");
    render_indent(out, 1);
    out.append("match resume_tag {\n");
    render_indent(out, 2);
    out.append("0 => {\n");
    render_indent(out, 3);
    out.append("frame.coro_state.tag = 2;\n");
    render_indent(out, 2);
    out.append("},\n");

    for yn in yield_nodes {
        let yi = p.nodes[yn].aux as i64;
        if yi < 0 || yi >= p.coro.yields.len { continue; }
        let y: const CoroYield& = p.coro.yields[yi];
        render_indent(out, 2);
        format(out, y.tag as i64, " => {\n");
        render_indent(out, 3);
        out.append("frame.coro_state.tag = 2;\n");
        for ki in (y.kept_start as i64)..(y.kept_start as i64) + y.kept_len {
            let kp: const CoroKept& = p.coro.kept[ki];
            if kp.load_node < 0 || kp.sym < 0 || kp.sym >= p.symbols.len { continue; }
            render_indent(out, 3);
            inspect_clean_ident(token_text_ro(p, p.nodes[kp.load_node].token), out);
            out.append(" = ");
            render_expr(
                p,
                kp.load_node,
                ctx,
                out,
                3,
                0
            );
            out.append(";\n");
        }
        render_indent(out, 2);
        out.append("},\n");
    }

    render_indent(out, 2);
    out.append("1 => {\n");
    render_coro_done_return(
        p,
        inst_id,
        out,
        3
    );
    render_indent(out, 2);
    out.append("},\n");
    render_indent(out, 2);
    out.append("_ => {\n");
    render_indent(out, 3);
    out.append("abort(\"invalid or running coroutine state\");\n");
    render_indent(out, 2);
    out.append("},\n");
    render_indent(out, 1);
    out.append("}\n");

    render_coro_gated_list(
        p,
        first_post_stmt,
        ctx,
        out,
        1,
        true,
        -1,
        false
    );

    // Ensure the resume function always ends with an unconditional return
    // (avoiding a trailing `if (...) { ... }` being parsed as an expression).
    var last_stmt: i64 = -1;
    var scan = first_post_stmt;
    while scan >= 0 {
        if !(p.nodes[scan].kind == N_FUNCTION && i64_in_slice(hoisted_fns, scan)) &&
            p.nodes[scan].kind != N_EMPTY {
            last_stmt = scan;
        }
        scan = p.nodes[scan].next;
    }
    let ends_with_unguarded_return = last_stmt >= 0 &&
        !coro_contains_yield(p, last_stmt) &&
        p.nodes[last_stmt].kind == N_RETURN;
    if !ends_with_unguarded_return {
        render_indent(out, 1);
        out.append("frame.coro_state.tag = 1;\n");
        render_coro_done_return(
            p,
            inst_id,
            out,
            1
        );
    }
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

    // 3. Lowered resume function with real `match frame.coro_state.tag` dispatch.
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

    if rfn >= 0 && p.nodes[rfn].right >= 0 {
        var yield_nodes: i64[>..] = [];
        coro_collect_yield_nodes(p, p.nodes[rfn].right, yield_nodes);
        var slot_syms: i64[>..] = [];
        var slot_tokens: i64[>..] = [];
        for yn in yield_nodes {
            let yi = p.nodes[yn].aux as i64;
            if yi < 0 || yi >= p.coro.yields.len { continue; }
            let y: const CoroYield& = p.coro.yields[yi];
            for ki in (y.kept_start as i64)..(y.kept_start as i64) + y.kept_len {
                let kp: const CoroKept& = p.coro.kept[ki];
                if kp.load_node < 0 || kp.sym < 0 { continue; }
                var exists = false;
                for s in slot_syms {
                    if s == kp.sym {
                        exists = true;
                        break;
                    }
                }
                if !exists {
                    slot_syms.push(kp.sym);
                    slot_tokens.push(p.nodes[kp.load_node].token);
                }
            }
        }

        var empty_subst: TypeSubst[>..] = [];
        var callbacks: i64[>..] = [];
        var empty_caps: i64[>..] = [];
        var empty_hoisted_names: TextSpan[>..] = [];
        var empty_hoisted_buf: u8[>..] = [];
        collect_bound_callbacks(p, p.nodes[rfn].right, callbacks);
        let base_ctx = RenderCtx {
            coro_inst: inst_id,
            coro_loop_mode: false,
            coro_slots_hoisted: false,
            coro_for_node: -1,
            owner_fn: rfn,
            subst: empty_subst,
            callbacks: callbacks,
            coro_slot_syms: slot_syms,
            coro_slot_tokens: slot_tokens,
            hoisted_syms: empty_caps,
            hoisted_names: empty_hoisted_names,
            hoisted_buf: empty_hoisted_buf,
            hoisted_fns: empty_caps,
            cap_syms: empty_caps,
        };

        var prologue_syms: i64[>..] = [];
        var st = p.nodes[p.nodes[rfn].right].first as i64;
        var pcount = 0;
        while st >= 0 && pcount < inst.prologue_stmts {
            if p.nodes[st].kind == N_VARIABLE && p.nodes[st].symbol >= 0 {
                prologue_syms.push(p.nodes[st].symbol);
            }
            render_stmt(
                p,
                st,
                base_ctx,
                out,
                1,
                false
            );
            st = p.nodes[st].next;
            pcount++;
        }

        // Partition nested `fn` declarations:
        // - Helpers capturing no body locals are hoisted above `match`.
        // - Helpers capturing kept state slots are hoisted in Mode B (after slot decls).
        // - Helpers capturing non-slot arm locals stay inside their arm so captures remain in scope.
        let first_post_stmt = st;
        var hoisted_fns: i64[>..] = [];
        var post_stmts: i64[>..] = [];
        var sequential = true;
        while st >= 0 {
            if p.nodes[st].kind == N_FUNCTION {
                var cap_body = false;
                var cap_slot = false;
                coro_fn_capture_walk(
                    p,
                    p.nodes[st].right,
                    st,
                    rfn,
                    prologue_syms,
                    slot_syms,
                    cap_body,
                    cap_slot
                );
                if !cap_body {
                    hoisted_fns.push(st);
                } else if cap_slot || coro_fn_used_after_yield(p, st) {
                    hoisted_fns.push(st);
                    sequential = false;
                } else {
                    post_stmts.push(st);
                }
            } else {
                post_stmts.push(st);
            }
            st = p.nodes[st].next;
        }

        if sequential {
            for ps in post_stmts {
                let yn = coro_stmt_top_yield(p, ps);
                if yn >= 0 {
                    if coro_contains_yield(p, p.nodes[yn].left) {
                        sequential = false;
                        break;
                    }
                } else if coro_contains_yield(p, ps) {
                    sequential = false;
                    break;
                }
            }
        }
        if sequential {
            for cb, ci in callbacks {
                render_callback_helper(
                    p,
                    cb,
                    ci,
                    base_ctx,
                    out,
                    1
                );
            }
            for hf in hoisted_fns {
                render_stmt(
                    p,
                    hf,
                    base_ctx,
                    out,
                    1,
                    false
                );
            }
            render_coro_sequential_body(
                p,
                inst_id,
                post_stmts,
                base_ctx,
                out
            );
        } else {
            render_coro_control_flow_body(
                p,
                inst_id,
                rfn,
                hoisted_fns,
                first_post_stmt,
                post_stmts,
                yield_nodes,
                slot_syms,
                slot_tokens,
                prologue_syms,
                callbacks,
                out
            );
        }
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
            if type_has_unresolved_generic(p, fty) { continue; }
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
        true,
        options.include_stdlib && options.want_const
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
