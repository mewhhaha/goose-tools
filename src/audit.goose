// `goose-tools audit`: static security, FFI, unsafe-operation, asset, thread
// isolation, and minimal wtime sandbox capability audit without executing code.
import std;
import os;
import fmt;
import paths;
import lsp.analysis;
import lsp.lookup;
import lsp.text;
import inspect;
import frontend.model;
import frontend.sources;
import frontend.thread_plan;

const AUDIT_USAGE: const u8[:] = """
    usage: goose-tools audit [--include-stdlib] [--fail-on KIND]... [--json] [--stdlib dir] ENTRY.goose

    Statically audit a Goose program and its imports without executing user code.

      --include-stdlib  Include standard-library findings in output and --fail-on checks.
      --fail-on KIND    Exit 1 if any finding of KIND exists (repeatable):
                        extern, trusted, unsafe-cast, embed, thread-global.
      --json            Emit a structured JSON report.
      --stdlib dir      Override the bundled standard library.

    Exit 0 if clean (or no gated --fail-on findings), 1 if a --fail-on gate
    triggered, 2 on bad arguments, unreadable input, or check errors.

    """;

const CAP_FILES: i64 = 0;
const CAP_ENV: i64 = 1;
const CAP_STDIO: i64 = 2;
const CAP_TIME: i64 = 3;
const CAP_RANDOM: i64 = 4;
const CAP_PROCESS: i64 = 5;
const CAP_FFI: i64 = 6;
const CAP_COUNT: i64 = 7;

const QOP_PUT: i64 = 1;
const QOP_GET: i64 = 2;
const QOP_POLL: i64 = 4;
const QOP_LIMIT: i64 = 8;

struct AuditOptions {
    include_stdlib: bool = false,
    json: bool = false,
    fail_extern: bool = false,
    fail_trusted: bool = false,
    fail_unsafe_cast: bool = false,
    fail_embed: bool = false,
    fail_thread_global: bool = false,
}

struct AuditExtern {
    name: TextSpan = TextSpan {},
    symbol: TextSpan = TextSpan {},
    library: TextSpan = TextSpan {},
    source: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    stdlib: bool = false,
    main_thread_only: bool = false,
    reachable: bool = false,
}

struct AuditTrusted {
    name: TextSpan = TextSpan {},
    source: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    stdlib: bool = false,
    reachable: bool = false,
}

struct AuditCast {
    source_type: TextSpan = TextSpan {},
    target_type: TextSpan = TextSpan {},
    source: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    ref_cast: bool = false,
    stdlib: bool = false,
    reachable: bool = false,
    checked: bool = false,
}

struct AuditEmbed {
    kind: TextSpan = TextSpan {},
    asset: TextSpan = TextSpan {},
    stage: TextSpan = TextSpan {},
    bytes: i64 = 0,
    source: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    stdlib: bool = false,
}

struct AuditThreadGlobal {
    name: TextSpan = TextSpan {},
    type_name: TextSpan = TextSpan {},
    mutable: bool = false,
    source: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    stdlib: bool = false,
}

struct AuditThreadQueue {
    type_id: i64 = -1,
    type_name: TextSpan = TextSpan {},
    ops: i64 = 0,
}

struct AuditThread {
    name: TextSpan = TextSpan {},
    source: i64 = 0,
    start: i64 = 0,
    end: i64 = 0,
    stdlib: bool = false,
    main_thread_only: bool = false,
    uses_indirect_calls: bool = false,
    globals_start: i64 = 0,
    globals_len: i64 = 0,
    queues_start: i64 = 0,
    queues_len: i64 = 0,
}

struct AuditCapSymbol {
    cap: i64 = 0,
    symbol: TextSpan = TextSpan {},
}

root struct AuditReport {
    buf: u8[>..] = [],
    externs: AuditExtern[>..] = [],
    trusted: AuditTrusted[>..] = [],
    casts: AuditCast[>..] = [],
    embeds: AuditEmbed[>..] = [],
    threads: AuditThread[>..] = [],
    thread_globals: AuditThreadGlobal[>..] = [],
    thread_queues: AuditThreadQueue[>..] = [],
    cap_present: bool[>..] = [],
    cap_symbols: AuditCapSymbol[>..] = [],
    has_unsafe_ref_cast: bool = false,
    unsafe_ref_cast_exact: bool = true,
    user_ref_cast_count: i64 = 0,
}

// ---- Call-graph reachability from program roots ----

fn audit_mark_origin_chain(
    p: const Program&,
    node: i64,
    reachable: bool[>..]&
) {
    var cur = node;
    var steps = 0;
    while cur >= 0 && cur < p.nodes.len && steps < 32 {
        reachable[cur] = true;
        let orig = node_origin(p, cur) as i64;
        if orig < 0 || orig == cur { break; }
        cur = orig;
        steps++;
    }
}

fn audit_record_passed_fn(
    p: const Program&,
    fn_node: i64,
    passed_fn: bool[>..]&,
    indirect_types: const bool[:],
    work: i64[>..]&
) {
    if fn_node < 0 || fn_node >= p.nodes.len { return; }
    let kind = p.nodes[fn_node].kind;
    if (kind != N_FUNCTION && kind != N_FUNCTION_VALUE) ||
        (p.nodes[fn_node].flags & F_GENERIC) != 0 {
        return;
    }
    if passed_fn[fn_node] { return; }
    passed_fn[fn_node] = true;
    let ty = p.nodes[fn_node].type_id as i64;
    if ty >= 0 && ty < indirect_types.len && indirect_types[ty] {
        work.push(fn_node);
    }
}

fn audit_push_expr_child(
    p: const Program&,
    child: i64,
    passed_fn: bool[>..]&,
    indirect_types: const bool[:],
    work: i64[>..]&
) {
    if child < 0 || child >= p.nodes.len { return; }
    let ck = p.nodes[child].kind;
    if ck == N_FUNCTION { return; }
    if ck == N_FUNCTION_VALUE {
        audit_record_passed_fn(
            p,
            child,
            passed_fn,
            indirect_types,
            work
        );
        return;
    }
    work.push(child);
}

fn audit_compute_reachability(p: const Program&, reachable: bool[>..]&) {
    reachable.clear();
    reachable.resize(p.nodes.len, false);
    var visited: bool[>..] = [];
    visited.resize(p.nodes.len, false);
    var passed_fn: bool[>..] = [];
    passed_fn.resize(p.nodes.len, false);
    var indirect_types: bool[>..] = [];
    indirect_types.resize(p.types.len, false);
    var work: i64[>..] = [];

    // Program roots: main, export fn, and global initializers.
    // Declared thread_fn workers are NOT roots unless reached via thread_spawn.
    var has_program_root = false;
    if p.entry >= 0 && p.entry < p.nodes.len {
        has_program_root = true;
        work.push(p.entry);
    }
    for n, id in p.nodes {
        if n.kind == N_FUNCTION &&
            (n.flags & F_EXPORT) != 0 &&
            (n.flags & F_GENERIC) == 0 {
            has_program_root = true;
            work.push(id);
        }
    }
    for s in p.symbols {
        if (s.flags & S_GLOBAL) != 0 && s.node >= 0 && s.node < p.nodes.len {
            let gn: const Node& = p.nodes[s.node];
            if gn.kind == N_VARIABLE && gn.right >= 0 {
                reachable[s.node] = true;
                var init = gn.right as i64;
                while init >= 0 {
                    audit_push_expr_child(
                        p,
                        init,
                        passed_fn,
                        indirect_types,
                        work
                    );
                    init = p.nodes[init].next;
                }
            }
        }
    }
    // Standalone library with no main or export fn: seed from non-stdlib
    // concrete top-level functions (excluding unspawned thread_fn).
    if !has_program_root {
        for s in p.symbols {
            if (s.flags & S_FUNCTION) == 0 || s.owner >= 0 || s.node < 0 || s.node >= p.nodes.len {
                continue;
            }
            let fn_n: const Node& = p.nodes[s.node];
            if fn_n.kind != N_FUNCTION ||
                (fn_n.flags & (F_GENERIC | F_EXTERN | F_CORO | F_THREAD)) != 0 { continue; }
            let tok = fn_n.token as i64;
            if tok >= 0 && tok < p.tokens.len && (p.tokens[tok].flags & TOK_LIB) != 0 { continue; }
            work.push(s.node);
        }
    }

    while work.len > 0 {
        let node = work.pop();
        if node < 0 || node >= p.nodes.len || visited[node] { continue; }
        visited[node] = true;
        audit_mark_origin_chain(p, node, reachable);
        let n: const Node& = p.nodes[node];

        if n.kind == N_FUNCTION || n.kind == N_FUNCTION_VALUE {
            if n.right >= 0 {
                work.push(n.right);
            }
            // Default parameter expressions can call functions too.
            var pm = n.first as i64;
            while pm >= 0 {
                if p.nodes[pm].right >= 0 {
                    audit_push_expr_child(
                        p,
                        p.nodes[pm].right,
                        passed_fn,
                        indirect_types,
                        work
                    );
                }
                pm = p.nodes[pm].next;
            }
            continue;
        }
        if n.kind == N_STRUCT || n.kind == N_ENUM || n.kind == N_ALIAS || n.kind == N_IMPORT {
            continue;
        }
        if n.kind == N_NAME && n.symbol >= 0 && n.symbol < p.symbols.len {
            // Referencing a function as a value does NOT invoke it unless an
            // indirect call of matching TY_FN is also reachable.
            let s: const Symbol& = p.symbols[n.symbol];
            if (s.flags & S_FUNCTION) != 0 && s.node >= 0 && s.node < p.nodes.len {
                audit_record_passed_fn(
                    p,
                    s.node,
                    passed_fn,
                    indirect_types,
                    work
                );
            }
            continue;
        }
        if n.kind == N_CALL {
            if n.symbol >= 0 && n.symbol < p.symbols.len {
                let s: const Symbol& = p.symbols[n.symbol];
                if (s.flags & S_BUILTIN) != 0 && (s.index == 7 || s.index == 8) {
                    // thread_spawn / thread_spawn_contained: first arg is the spawned thread_fn.
                    if n.first >= 0 && n.first < p.nodes.len {
                        let wsym = p.nodes[n.first].symbol as i64;
                        if wsym >= 0 && wsym < p.symbols.len {
                            let wnode = p.symbols[wsym].node as i64;
                            if wnode >= 0 && wnode < p.nodes.len {
                                work.push(wnode);
                            }
                        }
                    }
                } else if (s.flags & S_FUNCTION) != 0 && s.node >= 0 && s.node < p.nodes.len {
                    work.push(s.node);
                }
            }
            if n.left >= 0 && n.left < p.nodes.len {
                let callee: const Node& = p.nodes[n.left];
                let is_direct_fn_name = callee.kind == N_NAME &&
                    callee.symbol >= 0 &&
                    callee.symbol < p.symbols.len &&
                    (p.symbols[callee.symbol].flags & S_FUNCTION) != 0;
                if !is_direct_fn_name {
                    if callee.type_id >= 0 &&
                        callee.type_id < p.types.len &&
                        p.types[callee.type_id].kind == TY_FN {
                        let fty = callee.type_id as i64;
                        if !indirect_types[fty] {
                            indirect_types[fty] = true;
                            for cid in 0..p.nodes.len {
                                if passed_fn[cid] && p.nodes[cid].type_id == fty {
                                    work.push(cid);
                                }
                            }
                        }
                    }
                    audit_push_expr_child(
                        p,
                        n.left,
                        passed_fn,
                        indirect_types,
                        work
                    );
                }
            }
            var ch = n.first as i64;
            while ch >= 0 {
                audit_push_expr_child(
                    p,
                    ch,
                    passed_fn,
                    indirect_types,
                    work
                );
                ch = p.nodes[ch].next;
            }
            if (n.flags & F_DISPATCH) != 0 {
                var arm = n.third as i64;
                while arm >= 0 {
                    let sel: const Node& = p.nodes[arm];
                    if sel.symbol >= 0 && sel.symbol < p.symbols.len {
                        let target = p.symbols[sel.symbol].node as i64;
                        if target >= 0 && target < p.nodes.len {
                            work.push(target);
                        }
                    }
                    arm = sel.next;
                }
            } else if n.third >= 0 {
                audit_push_expr_child(
                    p,
                    n.third,
                    passed_fn,
                    indirect_types,
                    work
                );
            }
            continue;
        }

        var ch = n.first as i64;
        while ch >= 0 {
            audit_push_expr_child(
                p,
                ch,
                passed_fn,
                indirect_types,
                work
            );
            ch = p.nodes[ch].next;
        }
        if n.kind != N_VARIABLE && n.kind != N_PARAM && n.kind != N_FIELD && n.kind != N_RECORD {
            audit_push_expr_child(
                p,
                n.left,
                passed_fn,
                indirect_types,
                work
            );
        }
        if n.kind == N_VARIABLE {
            var init = n.right as i64;
            while init >= 0 {
                audit_push_expr_child(
                    p,
                    init,
                    passed_fn,
                    indirect_types,
                    work
                );
                init = p.nodes[init].next;
            }
        } else {
            audit_push_expr_child(
                p,
                n.right,
                passed_fn,
                indirect_types,
                work
            );
        }
        audit_push_expr_child(
            p,
            n.third,
            passed_fn,
            indirect_types,
            work
        );
    }
}

// ---- Capability classification for reachable extern imports ----

fn cap_name(cap: i64) -> const u8[:] {
    if cap == CAP_FILES { return "files"; }
    if cap == CAP_ENV { return "env"; }
    if cap == CAP_STDIO { return "stdio"; }
    if cap == CAP_TIME { return "time"; }
    if cap == CAP_RANDOM { return "random"; }
    if cap == CAP_PROCESS { return "process"; }
    return "ffi";
}

fn cap_wtime_flag(cap: i64) -> const u8[:] {
    if cap == CAP_FILES { return "--allow-files"; }
    if cap == CAP_ENV { return "--allow-env"; }
    return "";
}

// Explicit allowlist of capability-free standard-library math, bit, float,
// slice-pool, and memory-hint intrinsics. Any other extern (including custom
// --stdlib externs) is conservatively classified as requiring FFI capability.
fn is_pure_stdlib_extern(sym: const u8[:]) -> bool {
    if sym == "fabs" ||
        sym == "fabsf" ||
        sym == "floor" ||
        sym == "floorf" ||
        sym == "ceil" ||
        sym == "ceilf" ||
        sym == "round" ||
        sym == "roundf" ||
        sym == "trunc" ||
        sym == "truncf" ||
        sym == "copysign" ||
        sym == "copysignf" ||
        sym == "frexp" ||
        sym == "ldexp" {
        return true;
    }
    if sym == "gs_sqrt" ||
        sym == "gs_sqrtf" ||
        sym == "gs_sin" ||
        sym == "gs_sinf" ||
        sym == "gs_cos" ||
        sym == "gs_cosf" ||
        sym == "gs_tan" ||
        sym == "gs_tanf" ||
        sym == "gs_asin" ||
        sym == "gs_asinf" ||
        sym == "gs_acos" ||
        sym == "gs_acosf" ||
        sym == "gs_atan" ||
        sym == "gs_atanf" ||
        sym == "gs_atan2" ||
        sym == "gs_atan2f" ||
        sym == "gs_exp" ||
        sym == "gs_expf" ||
        sym == "gs_log" ||
        sym == "gs_logf" ||
        sym == "gs_log2" ||
        sym == "gs_log2f" ||
        sym == "gs_log10" ||
        sym == "gs_log10f" ||
        sym == "gs_pow" ||
        sym == "gs_powf" ||
        sym == "gs_hypot" ||
        sym == "gs_hypotf" ||
        sym == "gs_cbrt" ||
        sym == "gs_cbrtf" ||
        sym == "gs_exp2" ||
        sym == "gs_exp2f" ||
        sym == "gs_expm1" ||
        sym == "gs_expm1f" ||
        sym == "gs_log1p" ||
        sym == "gs_log1pf" ||
        sym == "gs_sinh" ||
        sym == "gs_sinhf" ||
        sym == "gs_cosh" ||
        sym == "gs_coshf" ||
        sym == "gs_tanh" ||
        sym == "gs_tanhf" ||
        sym == "gs_mul_add" ||
        sym == "gs_mul_addf" {
        return true;
    }
    if sym == "gs_popcount" ||
        sym == "gs_clz" ||
        sym == "gs_ctz" ||
        sym == "gs_mul_hi" ||
        sym == "gs_mul_wide" ||
        sym == "gs_add_carry" ||
        sym == "gs_sub_borrow" ||
        sym == "gs_rotl32" ||
        sym == "gs_rotl64" ||
        sym == "gs_rotr32" ||
        sym == "gs_rotr64" ||
        sym == "gs_byte_swap16" ||
        sym == "gs_byte_swap32" ||
        sym == "gs_byte_swap64" ||
        sym == "gs_find_any" ||
        sym == "gs_find_pair" ||
        sym == "gs_f64_digits" ||
        sym == "gs_f32_from_bits" ||
        sym == "gs_f64_from_bits" ||
        sym == "gs_f32_to_bits" ||
        sym == "gs_f64_to_bits" ||
        sym == "gs_trim_memory" ||
        sym == "gs_slice_pool_place" ||
        sym == "gs_slice_pool_free" ||
        sym == "gs_slice_pool_regrow" ||
        sym == "gs_slice_pool_trim" {
        return true;
    }
    return false;
}

fn classify_extern_capability(sym: const u8[:], is_stdlib: bool) -> i64 {
    if sym == "gs_os_read_file" ||
        sym == "gs_os_read_file_range" ||
        sym == "gs_os_write_file" ||
        sym == "gs_os_write_file_atomic" ||
        sym == "gs_os_append_file" ||
        sym == "gs_os_file_exists" ||
        sym == "gs_os_remove_file" ||
        sym == "gs_os_rename_file" ||
        sym == "gs_os_make_dir" ||
        sym == "gs_os_is_dir" ||
        sym == "gs_os_remove_dir" ||
        sym == "gs_os_list_dir" ||
        sym == "gs_os_resource_dir" {
        return CAP_FILES;
    }
    if sym == "gs_os_getenv" {
        return CAP_ENV;
    }
    if sym == "gs_os_read_line" ||
        sym == "gs_os_read_stdin" ||
        sym == "gs_os_read_stdin_max" ||
        sym == "gs_os_write_stdout" ||
        sym == "gs_os_write_stderr" ||
        sym == "gs_os_flush_stdout" {
        return CAP_STDIO;
    }
    if sym == "gs_os_time_ns" ||
        sym == "gs_os_clock_ns" ||
        sym == "gs_os_sleep_ms" {
        return CAP_TIME;
    }
    if sym == "gs_os_random_u64" || sym == "gs_os_random_bytes" {
        return CAP_RANDOM;
    }
    if sym == "gs_os_arg_count" ||
        sym == "gs_os_arg" ||
        starts_with(sym, "gs_os_exec") ||
        starts_with(sym, "gs_os_spawn") ||
        starts_with(sym, "gs_os_process") {
        return CAP_PROCESS;
    }
    if sym == "gs_ffi_cstr" || sym == "gs_ffi_bytes" {
        return CAP_FFI;
    }
    if is_stdlib && is_pure_stdlib_extern(sym) {
        return -1;
    }
    return CAP_FFI;
}

fn record_capability(
    rep: AuditReport&,
    cap: i64,
    sym: const u8[:]
) {
    if cap < 0 || cap >= CAP_COUNT { return; }
    rep.cap_present[cap] = true;
    for existing in rep.cap_symbols {
        if existing.cap == cap && span_text(rep.buf, existing.symbol) == sym {
            return;
        }
    }
    rep.cap_symbols.push(AuditCapSymbol {
        cap: cap,
        symbol: span_push(rep.buf, sym),
    });
}

// ---- Section 1: extern fn declarations ----

fn extern_symbol_text(p: const Program&, fn_node: i64) -> const u8[:] {
    let n: const Node& = p.nodes[fn_node];
    if n.integer >= 0 && n.integer < p.tokens.len && p.tokens[n.integer].kind == T_STRLIT {
        let t: const Token& = p.tokens[n.integer];
        return p.text[t.text_start..t.text_start + t.text_len];
    }
    return token_text_ro(p, n.token);
}

fn audit_extern_less(
    p: const Program&,
    buf: const u8[:],
    a: AuditExtern,
    b: AuditExtern
) -> bool {
    if a.source != b.source {
        return path_less(source_path(p, a.source), source_path(p, b.source));
    }
    if a.start != b.start { return a.start < b.start; }
    return path_less(span_text(buf, a.name), span_text(buf, b.name));
}

fn audit_trusted_less(
    p: const Program&,
    buf: const u8[:],
    a: AuditTrusted,
    b: AuditTrusted
) -> bool {
    if a.source != b.source {
        return path_less(source_path(p, a.source), source_path(p, b.source));
    }
    if a.start != b.start { return a.start < b.start; }
    return path_less(span_text(buf, a.name), span_text(buf, b.name));
}

fn audit_cast_less(
    p: const Program&,
    buf: const u8[:],
    a: AuditCast,
    b: AuditCast
) -> bool {
    if a.source != b.source {
        return path_less(source_path(p, a.source), source_path(p, b.source));
    }
    if a.start != b.start { return a.start < b.start; }
    let as_t = span_text(buf, a.source_type);
    let bs_t = span_text(buf, b.source_type);
    if as_t != bs_t { return path_less(as_t, bs_t); }
    return path_less(span_text(buf, a.target_type), span_text(buf, b.target_type));
}

fn audit_embed_less(
    p: const Program&,
    buf: const u8[:],
    a: AuditEmbed,
    b: AuditEmbed
) -> bool {
    if a.source != b.source {
        return path_less(source_path(p, a.source), source_path(p, b.source));
    }
    if a.start != b.start { return a.start < b.start; }
    return path_less(span_text(buf, a.asset), span_text(buf, b.asset));
}

fn audit_thread_less(
    p: const Program&,
    buf: const u8[:],
    a: AuditThread,
    b: AuditThread
) -> bool {
    if a.source != b.source {
        return path_less(source_path(p, a.source), source_path(p, b.source));
    }
    if a.start != b.start { return a.start < b.start; }
    return path_less(span_text(buf, a.name), span_text(buf, b.name));
}

fn audit_collect_externs(
    p: const Program&,
    reachable: const bool[:],
    options: AuditOptions,
    rep: AuditReport&
) {
    for n, id in p.nodes {
        if n.kind != N_FUNCTION || (n.flags & F_EXTERN) == 0 { continue; }
        if node_origin(p, id) >= 0 { continue; }
        let tok = n.token as i64;
        if tok < 0 || tok >= p.tokens.len { continue; }
        let src, start, end = inspect_token_span(p, tok);
        let is_lib = p.sources[src].library;
        let is_reach = reachable[id];
        let ext_sym = extern_symbol_text(p, id);

        if is_reach {
            let cap = classify_extern_capability(ext_sym, is_lib);
            record_capability(rep, cap, ext_sym);
        }

        if is_lib && !options.include_stdlib { continue; }

        var name: u8[>..] = [];
        inspect_decl_name(p, id, name);
        let lib_span = if n.aux >= 0 && n.aux < p.tokens.len && p.tokens[n.aux].kind == T_STRLIT {
            span_push(
                rep.buf,
                p.text[p.tokens[n.aux].text_start..p.tokens[n.aux].text_start + p.tokens[n.aux].text_len]
            )
        } else { TextSpan {} };
        rep.externs.push(AuditExtern {
            name: span_push(rep.buf, name),
            symbol: span_push(rep.buf, ext_sym),
            library: lib_span,
            source: src,
            start: start,
            end: end,
            stdlib: is_lib,
            main_thread_only: p.sources[src].main_thread_only,
            reachable: is_reach,
        });
    }
    sort(rep.externs) { a, b =>
        audit_extern_less(
            p,
            rep.buf,
            a,
            b
        )
    };
}

// ---- Section 2: trusted fn & unchecked as! / unsafe ref casts ----

fn audit_collect_trusted(
    p: const Program&,
    reachable: const bool[:],
    options: AuditOptions,
    rep: AuditReport&
) {
    for n, id in p.nodes {
        if n.kind != N_FUNCTION || (n.flags & F_TRUSTED) == 0 { continue; }
        if node_origin(p, id) >= 0 { continue; }
        let tok = n.token as i64;
        if tok < 0 || tok >= p.tokens.len { continue; }
        let src, start, end = inspect_token_span(p, tok);
        let is_lib = p.sources[src].library;
        if is_lib && !options.include_stdlib { continue; }
        var name: u8[>..] = [];
        inspect_decl_name(p, id, name);
        rep.trusted.push(AuditTrusted {
            name: span_push(rep.buf, name),
            source: src,
            start: start,
            end: end,
            stdlib: is_lib,
            reachable: reachable[id],
        });
    }
    sort(rep.trusted) { a, b =>
        audit_trusted_less(
            p,
            rep.buf,
            a,
            b
        )
    };
}

fn audit_collect_casts(
    p: const Program&,
    reachable: const bool[:],
    options: AuditOptions,
    rep: AuditReport&
) {
    rep.has_unsafe_ref_cast = p.has_unsafe_ref_cast;
    rep.unsafe_ref_cast_exact = p.unsafe_ref_cast_exact;

    var tmp_src: u8[>..] = [];
    var tmp_dst: u8[>..] = [];
    var raw: AuditCast[>..] = [];
    for n, id in p.nodes {
        if n.kind != N_CAST || (n.flags & F_UNSIGNED) == 0 || (n.flags & F_SYNTHETIC) != 0 {
            continue;
        }
        let tok = n.token as i64;
        if tok < 0 || tok >= p.tokens.len { continue; }
        let src, start, tok_end = inspect_token_span(p, tok);
        let is_lib = p.sources[src].library;
        if is_lib && !options.include_stdlib { continue; }

        var end = tok_end;
        let s: const Source& = p.sources[src];
        if tok + 1 < s.token_end && p.tokens[tok + 1].kind == T_NOT {
            let _, _, bang_end = inspect_token_span(p, tok + 1);
            if bang_end >= start {
                end = bang_end;
            }
        }
        let src_ty = if n.left >= 0 && n.left < p.nodes.len {
            p.nodes[n.left].type_id as i64
        } else { -1 };
        var dst_ty = n.type_id as i64;
        if dst_ty < 0 && n.right >= 0 && n.right < p.nodes.len {
            dst_ty = p.nodes[n.right].type_id;
        }
        let is_checked = (n.flags & F_CHECKED) != 0 && dst_ty >= 0;
        let is_ref = (src_ty >= 0 && src_ty < p.types.len && p.types[src_ty].kind == TY_REF) ||
            (dst_ty >= 0 && dst_ty < p.types.len && p.types[dst_ty].kind == TY_REF);

        tmp_src.clear();
        if src_ty >= 0 && src_ty < p.types.len && p.types[src_ty].kind != TY_UNKNOWN {
            inspect_render_type(p, src_ty, tmp_src);
        } else {
            tmp_src.append("<generic>");
        }
        tmp_dst.clear();
        if dst_ty >= 0 && dst_ty < p.types.len && p.types[dst_ty].kind != TY_UNKNOWN {
            inspect_render_type(p, dst_ty, tmp_dst);
        } else if n.right >= 0 {
            inspect_render_syntax_type(p, n.right, tmp_dst);
        } else {
            tmp_dst.append("<unknown>");
        }

        let is_reach = reachable[id];
        raw.push(AuditCast {
            source_type: span_push(rep.buf, tmp_src),
            target_type: span_push(rep.buf, tmp_dst),
            source: src,
            start: start,
            end: end,
            ref_cast: is_ref,
            stdlib: is_lib,
            reachable: is_reach,
            checked: is_checked,
        });
    }

    // Deduplicate across specializations: drop unchecked template entries when
    // a checked entry exists at the same location, and merge identical (src, start, srcType, dstType).
    for item in raw {
        if !item.checked {
            var has_checked_same_pos = false;
            for other in raw {
                if other.checked && other.source == item.source && other.start == item.start {
                    has_checked_same_pos = true;
                    break;
                }
            }
            if has_checked_same_pos { continue; }
        }
        let st = span_text(rep.buf, item.source_type);
        let dt = span_text(rep.buf, item.target_type);
        var dup = -1;
        for existing, ei in rep.casts {
            if existing.source == item.source &&
                existing.start == item.start &&
                span_text(rep.buf, existing.source_type) == st &&
                span_text(rep.buf, existing.target_type) == dt {
                dup = ei;
                break;
            }
        }
        if dup >= 0 {
            if item.reachable {
                rep.casts[dup].reachable = true;
            }
            continue;
        }
        rep.casts.push(item);
        if item.ref_cast {
            rep.user_ref_cast_count++;
        }
    }

    sort(rep.casts) { a, b =>
        audit_cast_less(
            p,
            rep.buf,
            a,
            b
        )
    };
}

// ---- Section 3: embed_file & embed_shader assets ----

fn find_source_token_at(
    p: const Program&,
    src: i64,
    byte_start: i32
) -> i64 {
    let s: const Source& = p.sources[src];
    var lo = s.token_start;
    var hi = s.token_end;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if p.tokens[mid].start < byte_start {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if lo < s.token_end && p.tokens[lo].start == byte_start { return lo; }
    return -1;
}

fn audit_embed_dedup(
    rep: const AuditReport&,
    src: i64,
    start: i64,
    kind: const u8[:],
    asset: const u8[:]
) -> bool {
    for e in rep.embeds {
        if e.source == src &&
            e.start == start &&
            span_text(rep.buf, e.kind) == kind &&
            span_text(rep.buf, e.asset) == asset {
            return true;
        }
    }
    return false;
}

fn audit_embed_seen_at(
    rep: const AuditReport&,
    src: i64,
    start: i64,
    kind: const u8[:]
) -> bool {
    for e in rep.embeds {
        if e.source == src && e.start == start && span_text(rep.buf, e.kind) == kind {
            return true;
        }
    }
    return false;
}

fn audit_normalize_embed_path(
    p: const Program&,
    src: i64,
    raw_path: const u8[:],
    out: u8[>..]&
) {
    var joined: u8[>..] = [];
    if !source_absolute(raw_path) {
        source_directory(source_path(p, src), joined);
    }
    joined.append(raw_path);
    source_normalize(joined, out);
    if out.len == 0 && raw_path.len > 0 {
        out.append(raw_path);
    }
}

recursive fn audit_walk_parents(
    p: const Program&,
    node: i64,
    parent: i64,
    parents: i64[>..]&,
    visited: bool[>..]&
) {
    if node < 0 || node >= p.nodes.len { return; }
    if parents[node] < 0 && parent >= 0 {
        parents[node] = parent;
    }
    if visited[node] { return; }
    visited[node] = true;
    let n: const Node& = p.nodes[node];
    var ch = n.first as i64;
    while ch >= 0 {
        audit_walk_parents(
            p,
            ch,
            node,
            parents,
            visited
        );
        ch = p.nodes[ch].next;
    }
    if n.left >= 0 {
        audit_walk_parents(
            p,
            n.left,
            node,
            parents,
            visited
        );
    }
    if n.kind == N_VARIABLE {
        var rhs = n.right as i64;
        while rhs >= 0 {
            audit_walk_parents(
                p,
                rhs,
                node,
                parents,
                visited
            );
            rhs = p.nodes[rhs].next;
        }
    } else if n.right >= 0 {
        audit_walk_parents(
            p,
            n.right,
            node,
            parents,
            visited
        );
    }
    if n.third >= 0 && (n.kind != N_CALL || (n.flags & F_DISPATCH) == 0) {
        audit_walk_parents(
            p,
            n.third,
            node,
            parents,
            visited
        );
    }
}

fn audit_build_node_parents(p: const Program&, parents: i64[>..]&) {
    parents.clear();
    parents.resize(p.nodes.len, -1);
    var visited: bool[>..] = [];
    visited.resize(p.nodes.len, false);
    for s in p.sources {
        if s.root >= 0 && s.root < p.nodes.len {
            audit_walk_parents(
                p,
                s.root,
                -1,
                parents,
                visited
            );
        }
    }
    for n, id in p.nodes {
        if n.kind == N_FUNCTION && !visited[id] {
            audit_walk_parents(
                p,
                id,
                -1,
                parents,
                visited
            );
        }
    }
}

fn audit_source_ns_token(p: const Program&, src: i64) -> i64 {
    if src < 0 || src >= p.sources.len { return -1; }
    let root = p.sources[src].root;
    if root < 0 || root >= p.nodes.len { return -1; }
    var item = p.nodes[root].first as i64;
    while item >= 0 {
        if p.nodes[item].kind == N_NAMESPACE &&
            (p.nodes[item].flags & F_REFERENCE) == 0 {
            return p.nodes[item].token;
        }
        item = p.nodes[item].next;
    }
    return -1;
}

fn audit_node_is_ancestor(
    parents: const i64[:],
    anc: i64,
    node: i64
) -> bool {
    var cur = node;
    var steps = 0;
    while cur >= 0 && cur < parents.len && steps < 256 {
        if cur == anc { return true; }
        cur = parents[cur];
        steps++;
    }
    return false;
}

// Compute the namespace prefix for a declaration node (e.g. `lib` for
// `fn lib::embed_file` or `const lib::PATH`, or `a::b` for nested prefixes,
// or the enclosing `N_NAMESPACE` / file-level `namespace ...;`).
fn audit_decl_ns_prefix(
    p: const Program&,
    parents: const i64[:],
    node: i64,
    out: u8[>..]&
) {
    out.clear();
    if node < 0 || node >= p.nodes.len { return; }
    let tok = p.nodes[node].token as i64;
    if tok >= 0 && tok < p.tokens.len {
        let src = p.tokens[tok].source as i64;
        let tstart = if src >= 0 && src < p.sources.len {
            p.sources[src].token_start
        } else { 0 };
        if tok > tstart && p.tokens[tok - 1].kind == T_COLONCOLON {
            // Explicit qualifier directly on the declaration (e.g. `fn lib::f`, `const lib::P`).
            var lo = tok - 1;
            while lo >= tstart + 1 &&
                p.tokens[lo].kind == T_COLONCOLON &&
                p.tokens[lo - 1].kind == T_IDENT {
                lo--;
                if lo > tstart && p.tokens[lo - 1].kind == T_COLONCOLON {
                    lo--;
                } else {
                    break;
                }
            }
            var k = lo;
            if k < tok - 1 && p.tokens[k].kind == T_COLONCOLON {
                k++;
            }
            while k < tok - 1 {
                out.append(token_text_ro(p, k));
                k++;
            }
            return;
        }
    }
    var cur = if node < parents.len { parents[node] } else { -1 };
    var steps = 0;
    while cur >= 0 && cur < p.nodes.len && steps < 128 {
        if p.nodes[cur].kind == N_NAMESPACE && (p.nodes[cur].flags & F_REFERENCE) == 0 {
            out.append(token_text_ro(p, p.nodes[cur].token));
            return;
        }
        cur = parents[cur];
        steps++;
    }
    if tok >= 0 && tok < p.tokens.len {
        let src_ns = audit_source_ns_token(p, p.tokens[tok].source);
        if src_ns >= 0 {
            out.append(token_text_ro(p, src_ns));
        }
    }
}

// Match an `N_VARIABLE` declaration against `ident_name` (supporting both
// single-binding `const A = ...;` and multi-binding `const A, B = ..., ...;`).
// Returns (matched, initializer_node).
fn audit_var_decl_init_for(
    p: const Program&,
    decl_id: i64,
    ident_name: const u8[:]
) -> bool, i64 {
    let d: const Node& = p.nodes[decl_id];
    if d.kind != N_VARIABLE { return false, -1; }
    if d.first < 0 {
        if d.token >= 0 && d.token < p.tokens.len && token_text_ro(p, d.token) == ident_name {
            return true, d.right;
        }
        return false, -1;
    }
    var b = d.first as i64;
    var init = d.right as i64;
    while b >= 0 {
        if p.nodes[b].token >= 0 &&
            p.nodes[b].token < p.tokens.len &&
            token_text_ro(p, p.nodes[b].token) == ident_name {
            return true, init;
        }
        b = p.nodes[b].next;
        if init >= 0 {
            init = p.nodes[init].next;
        }
    }
    return false, -1;
}

// Resolve a constant string identifier within the actual lexical & global scope
// of `ctx_node` (never matching locals in unrelated functions or sibling blocks).
// Returns the initializer node of the matching immutable constant, or -1.
fn audit_lookup_const_init_at(
    p: const Program&,
    parents: const i64[:],
    ctx_node: i64,
    src: i64,
    call_start: i32,
    ns_name: const u8[:],
    ident_name: const u8[:],
    global_only: bool
) -> i64 {
    // 1. Walk enclosing lexical scopes (blocks, functions, namespaces) of `ctx_node`.
    if ns_name.len == 0 && !global_only && ctx_node >= 0 && ctx_node < parents.len {
        var cur = parents[ctx_node];
        var steps = 0;
        while cur >= 0 && cur < p.nodes.len && steps < 128 {
            let cn: const Node& = p.nodes[cur];
            if cn.kind == N_BLOCK {
                var best_decl = -1;
                var best_init = -1;
                var best_pos: i32 = -1;
                var st = cn.first as i64;
                while st >= 0 {
                    if p.nodes[st].kind == N_VARIABLE &&
                        p.nodes[st].token >= 0 &&
                        p.nodes[st].token < p.tokens.len &&
                        !audit_node_is_ancestor(parents, st, ctx_node) {
                        let st_tok = p.tokens[p.nodes[st].token];
                        if st_tok.start < call_start {
                            let matched, init_node = audit_var_decl_init_for(p, st, ident_name);
                            if matched && st_tok.start >= best_pos {
                                best_pos = st_tok.start;
                                best_decl = st;
                                best_init = init_node;
                            }
                        }
                    }
                    st = p.nodes[st].next;
                }
                if best_decl >= 0 {
                    if (p.nodes[best_decl].flags & F_VAR) != 0 { return -1; }
                    return best_init;
                }
            } else if cn.kind == N_FUNCTION {
                var pm = cn.first as i64;
                while pm >= 0 {
                    if p.nodes[pm].token >= 0 &&
                        p.nodes[pm].token < p.tokens.len &&
                        token_text_ro(p, p.nodes[pm].token) == ident_name {
                        return -1;
                    }
                    pm = p.nodes[pm].next;
                }
            } else if cn.kind == N_NAMESPACE {
                var st = cn.first as i64;
                while st >= 0 {
                    if p.nodes[st].kind == N_VARIABLE &&
                        !audit_node_is_ancestor(parents, st, ctx_node) {
                        let matched, init_node = audit_var_decl_init_for(p, st, ident_name);
                        if matched {
                            if (p.nodes[st].flags & F_VAR) != 0 { return -1; }
                            return init_node;
                        }
                    }
                    st = p.nodes[st].next;
                }
            }
            cur = parents[cur];
            steps++;
        }
    }

    // 2. Check immutable global variables (matching optional namespace, or
    //    enclosing file namespace -> global namespace, respecting explicit
    //    declaration qualifiers like `const lib::PATH = ...`).
    let cur_ns_tok = if global_only { -1 } else { audit_source_ns_token(p, src) };
    var same_ns_init: i64 = -1;
    var same_src_global_init: i64 = -1;
    var fallback_init: i64 = -1;
    var gns: u8[>..] = [];
    for sym in p.symbols {
        if (sym.flags & S_GLOBAL) == 0 || (sym.flags & S_MUTABLE) != 0 { continue; }
        if sym.node < 0 || sym.node >= p.nodes.len { continue; }
        if audit_node_is_ancestor(parents, sym.node, ctx_node) { continue; }
        if token_text_ro(p, sym.name_token) != ident_name { continue; }
        let matched, init_node = audit_var_decl_init_for(p, sym.node, ident_name);
        if !matched || init_node < 0 { continue; }
        let gsrc = if sym.name_token >= 0 && sym.name_token < p.tokens.len {
            p.tokens[sym.name_token].source as i64
        } else { src };
        audit_decl_ns_prefix(p, parents, sym.node, gns);
        if ns_name.len > 0 {
            if gns == ns_name { return init_node; }
            continue;
        }
        if gns.len > 0 {
            if cur_ns_tok >= 0 && gns == token_text_ro(p, cur_ns_tok) {
                if gsrc == src { return init_node; }
                if same_ns_init < 0 {
                    same_ns_init = init_node;
                }
            }
            continue;
        }
        if gsrc == src && same_src_global_init < 0 {
            same_src_global_init = init_node;
        }
        if fallback_init < 0 {
            fallback_init = init_node;
        }
    }
    if same_ns_init >= 0 { return same_ns_init; }
    if same_src_global_init >= 0 { return same_src_global_init; }
    return fallback_init;
}

// Mirror frontend `source_embed_literal`: iteratively resolve string literals
// and immutable constant variable references (including chained constants).
fn audit_const_string_node(
    p: const Program&,
    parents: const i64[:],
    start_node: i64,
    src: i64,
    out: u8[>..]&
) -> bool {
    var node = start_node;
    var cur_src = src;
    var ns_name: u8[>..] = [];
    for _ in 0..64 {
        if node < 0 || node >= p.nodes.len { return false; }
        let n: const Node& = p.nodes[node];
        if n.kind == N_STRING {
            if n.token >= 0 && n.token < p.tokens.len {
                let t: const Token& = p.tokens[n.token];
                if t.text_start >= 0 && (t.text_start as i64) + t.text_len <= p.text.len {
                    out.append(p.text[t.text_start..t.text_start + t.text_len]);
                    return true;
                }
            }
            return false;
        }
        if n.kind == N_CAST || (n.kind == N_UNARY && n.integer == T_MUL) || n.kind == N_RESULT {
            node = n.left;
            continue;
        }
        if n.kind != N_NAME { return false; }
        if n.symbol >= 0 && n.symbol < p.symbols.len {
            let sym: const Symbol& = p.symbols[n.symbol];
            if (sym.flags & S_MUTABLE) == 0 && sym.node >= 0 && sym.node < p.nodes.len {
                let ident_name = token_text_ro(p, sym.name_token);
                let matched, init_node = audit_var_decl_init_for(p, sym.node, ident_name);
                if matched && init_node >= 0 {
                    if sym.name_token >= 0 && sym.name_token < p.tokens.len {
                        cur_src = p.tokens[sym.name_token].source;
                    }
                    node = init_node;
                    continue;
                }
            }
            return false;
        }
        // Unchecked template AST node (n.symbol == -1): resolve in lexical/global scope.
        if n.token < 0 || n.token >= p.tokens.len { return false; }
        cur_src = p.tokens[n.token].source;
        let call_start = p.tokens[n.token].start;
        ns_name.clear();
        var global_only = false;
        if n.aux > 1 && n.integer >= 0 && n.integer + n.aux <= p.tokens.len {
            let first_k = p.tokens[n.integer].kind as i64;
            if first_k == T_COLONCOLON && n.aux == 2 {
                global_only = true;
            } else {
                let prefix_end = n.integer + n.aux - 2;
                var k = n.integer;
                if k < prefix_end && p.tokens[k].kind == T_COLONCOLON {
                    k++;
                }
                while k < prefix_end {
                    ns_name.append(token_text_ro(p, k));
                    k++;
                }
            }
        }
        let ident_name = token_text_ro(p, n.token);
        let init_node = audit_lookup_const_init_at(
            p,
            parents,
            node,
            cur_src,
            call_start,
            ns_name,
            ident_name,
            global_only
        );
        if init_node < 0 { return false; }
        node = init_node;
    }
    return false;
}

fn audit_resolve_const_name_at(
    p: const Program&,
    parents: const i64[:],
    ctx_node: i64,
    src: i64,
    call_start: i32,
    ns_name: const u8[:],
    ident_name: const u8[:],
    global_only: bool,
    out: u8[>..]&
) -> bool {
    let init_node = audit_lookup_const_init_at(
        p,
        parents,
        ctx_node,
        src,
        call_start,
        ns_name,
        ident_name,
        global_only
    );
    if init_node < 0 { return false; }
    return audit_const_string_node(
        p,
        parents,
        init_node,
        src,
        out
    );
}

fn audit_resolve_path_token_range(
    p: const Program&,
    parents: const i64[:],
    ctx_node: i64,
    src: i64,
    call_start: i32,
    lo_in: i64,
    hi_in: i64,
    out: u8[>..]&
) -> bool {
    var lo = lo_in;
    var hi = hi_in;
    while lo + 2 <= hi &&
        p.tokens[lo].kind == T_LPAREN &&
        p.tokens[hi - 1].kind == T_RPAREN {
        lo++;
        hi--;
    }
    if hi <= lo { return false; }
    var raw: u8[>..] = [];
    if hi == lo + 1 && p.tokens[lo].kind == T_STRLIT {
        let at: const Token& = p.tokens[lo];
        raw.append(p.text[at.text_start..at.text_start + at.text_len]);
    } else if hi == lo + 1 && p.tokens[lo].kind == T_IDENT {
        let ident = token_text_ro(p, lo);
        if !audit_resolve_const_name_at(
            p,
            parents,
            ctx_node,
            src,
            call_start,
            "",
            ident,
            false,
            raw
        ) {
            return false;
        }
    } else if hi == lo + 2 &&
        p.tokens[lo].kind == T_COLONCOLON &&
        p.tokens[lo + 1].kind == T_IDENT {
        let ident = token_text_ro(p, lo + 1);
        if !audit_resolve_const_name_at(
            p,
            parents,
            ctx_node,
            src,
            call_start,
            "",
            ident,
            true,
            raw
        ) {
            return false;
        }
    } else if hi >= lo + 3 &&
        p.tokens[hi - 1].kind == T_IDENT &&
        p.tokens[hi - 2].kind == T_COLONCOLON {
        var ns: u8[>..] = [];
        var k = lo;
        if k < hi - 2 && p.tokens[k].kind == T_COLONCOLON {
            k++;
        }
        while k < hi - 2 {
            let tk = p.tokens[k].kind as i64;
            if tk != T_IDENT && tk != T_COLONCOLON { return false; }
            ns.append(token_text_ro(p, k));
            k++;
        }
        let ident = token_text_ro(p, hi - 1);
        if !audit_resolve_const_name_at(
            p,
            parents,
            ctx_node,
            src,
            call_start,
            ns,
            ident,
            false,
            raw
        ) {
            return false;
        }
    } else {
        return false;
    }
    audit_normalize_embed_path(p, src, raw, out);
    return out.len > 0;
}

// Inspect tokens around `embed_shader(...)` / `embed_file(...)` (including UFCS
// `PATH.embed_shader()` / `"a.frag".embed_shader()`) to distinguish 1-arg
// file-backed calls from inline shaders. Returns (is_file_form, resolved_path).
fn audit_resolve_shader_arg_tokens(
    p: const Program&,
    parents: const i64[:],
    ctx_node: i64,
    src: i64,
    call_ti: i64,
    out: u8[>..]&
) -> bool, bool {
    let tstart = p.sources[src].token_start;
    let limit = p.sources[src].token_end;
    if call_ti < tstart || call_ti + 1 >= limit || p.tokens[call_ti + 1].kind != T_LPAREN {
        return false, false;
    }
    let arg_start = call_ti + 2;
    var depth = 0;
    var commas = 0;
    var close_ti = -1;
    var ti = arg_start;
    while ti < limit {
        let k = p.tokens[ti].kind as i64;
        if k == T_LPAREN || k == T_LBRACKET || k == T_LCURLY {
            depth++;
        } else if k == T_RPAREN || k == T_RBRACKET || k == T_RCURLY {
            if depth == 0 && k == T_RPAREN {
                close_ti = ti;
                break;
            }
            depth--;
        } else if k == T_COMMA && depth == 0 {
            commas++;
        }
        ti++;
    }
    if close_ti < arg_start { return false, false; }
    // UFCS form: `<expr>.embed_shader()` (0 args inside parens, preceded by `.`).
    if close_ti == arg_start {
        if call_ti >= tstart + 2 && p.tokens[call_ti - 1].kind == T_DOT {
            let hi = call_ti - 1;
            var lo = hi - 1;
            if p.tokens[lo].kind == T_RPAREN {
                var pdepth = 1;
                lo--;
                while lo >= tstart && pdepth > 0 {
                    if p.tokens[lo].kind == T_RPAREN { pdepth++; } else if p.tokens[lo].kind == T_LPAREN { pdepth--; }
                    if pdepth > 0 { lo--; }
                }
                if pdepth != 0 { return true, false; }
            } else if p.tokens[lo].kind == T_IDENT {
                while lo >= tstart + 1 && p.tokens[lo - 1].kind == T_COLONCOLON {
                    lo--;
                    if lo > tstart && p.tokens[lo - 1].kind == T_IDENT {
                        lo--;
                    } else {
                        break;
                    }
                }
            }
            let ok = audit_resolve_path_token_range(
                p,
                parents,
                ctx_node,
                src,
                p.tokens[call_ti].start,
                lo,
                hi,
                out
            );
            return true, ok;
        }
        return false, false;
    }
    // UFCS with extra args (`"vert".embed_shader("...")`) is inline, not 1-arg file form.
    if call_ti > tstart && p.tokens[call_ti - 1].kind == T_DOT {
        return false, false;
    }
    if commas > 0 { return false, false; }
    let ok = audit_resolve_path_token_range(
        p,
        parents,
        ctx_node,
        src,
        p.tokens[call_ti].start,
        arg_start,
        close_ti,
        out
    );
    return true, ok;
}

fn audit_is_primitive_non_str_type_name(name: const u8[:]) -> bool {
    return name == "i8" ||
        name == "i16" ||
        name == "i32" ||
        name == "i64" ||
        name == "u8" ||
        name == "u16" ||
        name == "u32" ||
        name == "u64" ||
        name == "f32" ||
        name == "f64" ||
        name == "bool" ||
        name == "void";
}

// Return true if a parameter type could plausibly accept a Goose string
// literal (`const u8[:]`), so an incompatible overload like `fn embed_file(x: i64)`
// does NOT suppress builtin embed detection.
fn audit_type_accepts_embed_str(
    p: const Program&,
    type_id: i64,
    syntax_node: i64
) -> bool {
    if type_id >= 0 && type_id < p.types.len && p.types[type_id].kind != TY_UNKNOWN {
        var tid = type_id;
        if p.types[tid].kind == TY_REF && p.types[tid].element >= 0 {
            if (p.types[tid].flags & TF_CONST) == 0 { return false; }
            tid = p.types[tid].element;
        }
        let t: const Type& = p.types[tid];
        if t.kind == TY_GENERIC { return true; }
        if t.kind == TY_SLICE {
            if (t.flags & TF_CONST) == 0 { return false; }
            if t.element == TYPE_U8 { return true; }
            if t.element >= 0 && t.element < p.types.len && p.types[t.element].kind == TY_GENERIC {
                return true;
            }
        }
        return false;
    }
    if syntax_node < 0 || syntax_node >= p.nodes.len { return true; }
    var syn = syntax_node;
    if p.nodes[syn].kind == N_TYPE_REF && p.nodes[syn].left >= 0 {
        if (p.nodes[syn].flags & TF_CONST) == 0 { return false; }
        syn = p.nodes[syn].left;
    }
    let sn: const Node& = p.nodes[syn];
    if sn.kind == N_TYPE_ARRAY {
        if sn.integer != A_SLICE { return false; }
        if (sn.flags & TF_CONST) == 0 { return false; }
        if sn.left < 0 || sn.left >= p.nodes.len { return true; }
        let elem: const Node& = p.nodes[sn.left];
        if elem.kind != N_TYPE_NAME { return false; }
        let ename = token_text_ro(p, elem.token);
        if ename == "u8" { return true; }
        if audit_is_primitive_non_str_type_name(ename) { return false; }
        return true;
    }
    if sn.kind == N_TYPE_NAME {
        let name = token_text_ro(p, sn.token);
        if audit_is_primitive_non_str_type_name(name) { return false; }
        for sym in p.symbols {
            if (sym.flags & S_TYPE) != 0 &&
                sym.node >= 0 &&
                sym.node < p.nodes.len &&
                (p.nodes[sym.node].kind == N_STRUCT || p.nodes[sym.node].kind == N_ENUM) &&
                token_text_ro(p, sym.name_token) == name {
                return false;
            }
        }
        return true;
    }
    return false;
}

fn audit_fn_matches_embed_call(
    p: const Program&,
    fn_node: i64,
    argc: i64
) -> bool {
    if fn_node < 0 || fn_node >= p.nodes.len || p.nodes[fn_node].kind != N_FUNCTION {
        return false;
    }
    var min_params = 0;
    var max_params = 0;
    var pm = p.nodes[fn_node].first as i64;
    while pm >= 0 {
        let pn: const Node& = p.nodes[pm];
        if max_params < argc {
            if !audit_type_accepts_embed_str(p, pn.type_id, pn.left) {
                return false;
            }
        }
        if pn.right < 0 {
            min_params++;
        }
        max_params++;
        pm = pn.next;
    }
    return argc >= min_params && argc <= max_params;
}

fn audit_param_is_callable(p: const Program&, param_node: i64) -> bool {
    if param_node < 0 || param_node >= p.nodes.len { return false; }
    let pn: const Node& = p.nodes[param_node];
    if pn.type_id >= 0 && pn.type_id < p.types.len && p.types[pn.type_id].kind != TY_UNKNOWN {
        let tk = p.types[pn.type_id].kind;
        return tk == TY_FN || tk == TY_GENERIC;
    }
    if pn.left < 0 || pn.left >= p.nodes.len { return true; }
    let tk = p.nodes[pn.left].kind;
    if tk == N_TYPE_FN { return true; }
    if tk == N_TYPE_NAME {
        let name = token_text_ro(p, p.nodes[pn.left].token);
        if audit_is_primitive_non_str_type_name(name) { return false; }
        for sym in p.symbols {
            if (sym.flags & S_TYPE) != 0 &&
                sym.node >= 0 &&
                sym.node < p.nodes.len &&
                (p.nodes[sym.node].kind == N_STRUCT || p.nodes[sym.node].kind == N_ENUM) &&
                token_text_ro(p, sym.name_token) == name {
                return false;
            }
        }
        return true;
    }
    return false;
}

// Return true if an unchecked `N_CALL` named `embed_file`/`embed_shader` is
// actually a qualified call or shadowed by an applicable user function in scope.
fn audit_is_non_builtin_embed_call(
    p: const Program&,
    parents: const i64[:],
    call_node: i64,
    callee_tok: i64,
    src: i64,
    raw_tok: const u8[:],
    is_ufcs: bool,
    argc: i64
) -> bool {
    let n: const Node& = p.nodes[call_node];
    var global_only = false;
    if !is_ufcs {
        if n.left >= 0 && n.left < p.nodes.len {
            let cn: const Node& = p.nodes[n.left];
            if cn.kind != N_NAME { return true; }
            if cn.aux > 1 {
                if cn.aux == 2 && cn.integer >= 0 && p.tokens[cn.integer].kind == T_COLONCOLON {
                    global_only = true;
                } else {
                    return true;
                }
            }
        }
        let src_tstart = p.sources[src].token_start;
        if callee_tok > src_tstart {
            let prev_k = p.tokens[callee_tok - 1].kind as i64;
            if prev_k == T_DOT { return true; }
            if prev_k == T_COLONCOLON {
                if callee_tok - 2 >= src_tstart && p.tokens[callee_tok - 2].kind == T_IDENT {
                    return true;
                }
                global_only = true;
            }
        }
    }
    // Check lexical shadowing by an applicable nested function or callable param
    // (never by non-callable variables or a binding's own initializer).
    if !global_only && call_node >= 0 && call_node < parents.len {
        var cur = parents[call_node];
        var steps = 0;
        while cur >= 0 && cur < p.nodes.len && steps < 128 {
            let an: const Node& = p.nodes[cur];
            if an.kind == N_BLOCK {
                var st = an.first as i64;
                while st >= 0 {
                    let sn: const Node& = p.nodes[st];
                    if sn.kind == N_FUNCTION &&
                        sn.token >= 0 &&
                        sn.token < p.tokens.len &&
                        token_text_ro(p, sn.token) == raw_tok &&
                        audit_fn_matches_embed_call(p, st, argc) {
                        return true;
                    }
                    st = sn.next;
                }
            } else if an.kind == N_FUNCTION {
                var pm = an.first as i64;
                while pm >= 0 {
                    if p.nodes[pm].token >= 0 &&
                        p.nodes[pm].token < p.tokens.len &&
                        token_text_ro(p, p.nodes[pm].token) == raw_tok &&
                        audit_param_is_callable(p, pm) {
                        return true;
                    }
                    pm = p.nodes[pm].next;
                }
            } else if an.kind == N_NAMESPACE {
                var st = an.first as i64;
                while st >= 0 {
                    let sn: const Node& = p.nodes[st];
                    if sn.kind == N_FUNCTION &&
                        sn.token >= 0 &&
                        sn.token < p.tokens.len &&
                        token_text_ro(p, sn.token) == raw_tok &&
                        audit_fn_matches_embed_call(p, st, argc) {
                        return true;
                    }
                    st = sn.next;
                }
            }
            cur = parents[cur];
            steps++;
        }
    }
    // Check top-level user functions in the global namespace or the call's own
    // namespace (respecting explicit declaration qualifiers like `fn lib::embed_file`
    // and checking arity + string-parameter applicability).
    let cur_ns_tok = if global_only { -1 } else { audit_source_ns_token(p, src) };
    var sns: u8[>..] = [];
    for sym in p.symbols {
        if (sym.flags & S_FUNCTION) == 0 || (sym.flags & S_BUILTIN) != 0 || sym.owner >= 0 {
            continue;
        }
        if sym.node < 0 || sym.node >= p.nodes.len { continue; }
        if token_text_ro(p, sym.name_token) != raw_tok { continue; }
        if !audit_fn_matches_embed_call(p, sym.node, argc) { continue; }
        audit_decl_ns_prefix(p, parents, sym.node, sns);
        if sns.len == 0 { return true; }
        if cur_ns_tok >= 0 && sns == token_text_ro(p, cur_ns_tok) {
            return true;
        }
    }
    return false;
}

fn audit_shader_ext_stage(path: const u8[:]) -> const u8[:] {
    if ends_with(path, ".vert") { return "vert"; }
    if ends_with(path, ".frag") { return "frag"; }
    if ends_with(path, ".comp") { return "comp"; }
    return "";
}

fn audit_collect_embeds(
    p: const Program&,
    options: AuditOptions,
    rep: AuditReport&
) {
    var parents: i64[>..] = [];
    audit_build_node_parents(p, parents);

    // 1. Checked & replaced embed_file / embed_shader nodes (now N_STRING with
    //    token.start..token.end still spanning "embed_file" / "embed_shader").
    for n, id in p.nodes {
        if n.kind != N_STRING || n.token < 0 || n.token >= p.tokens.len { continue; }
        let t: const Token& = p.tokens[n.token];
        if t.start < 0 || t.end <= t.start || t.end > p.text.len { continue; }
        let raw_tok = p.text[t.start..t.end];
        let is_file = raw_tok == "embed_file";
        let is_shader = !is_file && raw_tok == "embed_shader";
        if !is_file && !is_shader { continue; }

        let src, start, end = inspect_token_span(p, n.token);
        let is_lib = p.sources[src].library;
        if is_lib && !options.include_stdlib { continue; }

        var asset: u8[>..] = [];
        var stage: u8[>..] = [];
        let bytes = t.text_len as i64;

        if is_file {
            var found_src = -1;
            for s, si in p.sources {
                if s.text_start == t.text_start && s.text_len == bytes {
                    found_src = si;
                    break;
                }
            }
            if found_src >= 0 {
                asset.append(source_path(p, found_src));
            } else {
                let call_ti = find_source_token_at(p, src, t.start);
                var resolved: u8[>..] = [];
                let _, ok = audit_resolve_shader_arg_tokens(
                    p,
                    parents,
                    id,
                    src,
                    call_ti,
                    resolved
                );
                if ok {
                    asset.append(resolved);
                } else {
                    asset.append("<embedded-file>");
                }
            }
        } else {
            // GWEB\0<stage>\0<source_bytes>
            let bstart = t.text_start as i64;
            let bend = bstart + bytes;
            if bytes >= 7 &&
                bend <= p.text.len &&
                p.text[bstart..bstart + 4] == "GWEB" &&
                p.text[bstart + 4] == 0 {
                var at = bstart + 5;
                while at < bend && p.text[at] != 0 {
                    stage.push(p.text[at]);
                    at++;
                }
            }
            let call_ti = find_source_token_at(p, src, t.start);
            let is_file_shader, resolved_ok = audit_resolve_shader_arg_tokens(
                p,
                parents,
                id,
                src,
                call_ti,
                asset
            );
            if !resolved_ok {
                asset.clear();
                if is_file_shader {
                    asset.append("<shader-file:");
                    asset.append(if stage.len > 0 { stage[..] } else { "shader" });
                    asset.push('>');
                } else {
                    asset.append("<inline:");
                    asset.append(if stage.len > 0 { stage[..] } else { "shader" });
                    asset.push('>');
                }
            }
        }

        let kind_str: const u8[:] = if is_file { "embed_file" } else { "embed_shader" };
        if audit_embed_dedup(
            rep,
            src,
            start,
            kind_str,
            asset
        ) { continue; }
        rep.embeds.push(AuditEmbed {
            kind: span_push(rep.buf, kind_str),
            asset: span_push(rep.buf, asset),
            stage: span_push(rep.buf, stage),
            bytes: bytes,
            source: src,
            start: start,
            end: end,
            stdlib: is_lib,
        });
    }

    // 2. Uninstantiated / unchecked embed_file & embed_shader N_CALL sites
    //    (e.g. inside uninstantiated generic functions, including UFCS calls
    //    like `"asset.txt".embed_file()` and `PATH.embed_shader()`).
    for n, id in p.nodes {
        if n.kind != N_CALL || n.token < 0 || n.token >= p.tokens.len { continue; }
        if n.symbol >= 0 &&
            n.symbol < p.symbols.len &&
            (p.symbols[n.symbol].flags & S_BUILTIN) == 0 { continue; }
        var is_ufcs = false;
        var callee_tok = n.token as i64;
        var arg0 = n.first as i64;
        var arg1 = if arg0 >= 0 && arg0 < p.nodes.len { p.nodes[arg0].next as i64 } else { -1 };
        if n.left >= 0 && n.left < p.nodes.len {
            let lk = p.nodes[n.left].kind;
            if lk == N_NAME {
                callee_tok = p.nodes[n.left].token;
            } else if lk == N_MEMBER {
                is_ufcs = true;
                callee_tok = p.nodes[n.left].token;
                arg0 = p.nodes[n.left].left;
                arg1 = n.first;
            }
        }
        let raw_tok = token_text_ro(p, callee_tok);
        let is_file = raw_tok == "embed_file";
        let is_shader = !is_file && raw_tok == "embed_shader";
        if !is_file && !is_shader { continue; }

        let src, start, end = inspect_token_span(p, callee_tok);
        let is_lib = p.sources[src].library;
        if is_lib && !options.include_stdlib { continue; }

        var argc = if arg0 >= 0 { 1 } else { 0 };
        var a_iter = arg1;
        while a_iter >= 0 {
            argc++;
            a_iter = p.nodes[a_iter].next;
        }
        if is_ufcs {
            // Only treat `recv.embed_file()` / `recv.embed_shader(...)` as a
            // builtin embed when the receiver is a string/const-string expression.
            var recv_str: u8[>..] = [];
            if arg0 < 0 || !audit_const_string_node(p, parents, arg0, src, recv_str) {
                continue;
            }
        }
        if n.symbol < 0 &&
            audit_is_non_builtin_embed_call(
                p,
                parents,
                id,
                callee_tok,
                src,
                raw_tok,
                is_ufcs,
                argc
            ) { continue; }
        let kind_str: const u8[:] = if is_file { "embed_file" } else { "embed_shader" };
        if audit_embed_seen_at(
            rep,
            src,
            start,
            kind_str
        ) { continue; }

        var asset: u8[>..] = [];
        var stage: u8[>..] = [];
        var bytes: i64 = -1;
        if is_file {
            var raw_path: u8[>..] = [];
            if arg0 >= 0 &&
                audit_const_string_node(
                    p,
                    parents,
                    arg0,
                    src,
                    raw_path
                ) {
                audit_normalize_embed_path(p, src, raw_path, asset);
            } else {
                let call_ti = find_source_token_at(p, src, p.tokens[callee_tok].start);
                let _, ok = audit_resolve_shader_arg_tokens(
                    p,
                    parents,
                    id,
                    src,
                    call_ti,
                    asset
                );
                if !ok {
                    asset.clear();
                    asset.append("<embedded-file>");
                }
            }
            if asset.len > 0 && file_exists(asset) {
                var tmp: u8[>..] = [];
                if read_file(asset, tmp) {
                    bytes = tmp.len;
                }
            }
        } else {
            if arg0 >= 0 && arg1 < 0 {
                var raw_path: u8[>..] = [];
                if audit_const_string_node(
                    p,
                    parents,
                    arg0,
                    src,
                    raw_path
                ) {
                    audit_normalize_embed_path(p, src, raw_path, asset);
                    stage.append(audit_shader_ext_stage(asset));
                } else {
                    let call_ti = find_source_token_at(p, src, p.tokens[callee_tok].start);
                    let _, ok = audit_resolve_shader_arg_tokens(
                        p,
                        parents,
                        id,
                        src,
                        call_ti,
                        asset
                    );
                    if ok {
                        stage.append(audit_shader_ext_stage(asset));
                    } else {
                        asset.clear();
                        asset.append("<shader-file>");
                    }
                }
                if stage.len > 0 && asset.len > 0 && file_exists(asset) {
                    var tmp: u8[>..] = [];
                    if read_file(asset, tmp) {
                        // Mirror `source_embed_shader_blob`: "GWEB\0" + stage + "\0" + contents
                        bytes = 6 + stage.len + tmp.len;
                    }
                }
            } else {
                if arg0 >= 0 {
                    audit_const_string_node(
                        p,
                        parents,
                        arg0,
                        src,
                        stage
                    );
                }
                if source_shader_stage(stage) {
                    var part = arg1;
                    var part_buf: u8[>..] = [];
                    var parts_bytes: i64 = 0;
                    var part_count: i64 = 0;
                    var all_ok = true;
                    while part >= 0 {
                        part_buf.clear();
                        if !audit_const_string_node(
                            p,
                            parents,
                            part,
                            src,
                            part_buf
                        ) {
                            all_ok = false;
                            break;
                        }
                        parts_bytes += part_buf.len;
                        part_count++;
                        part = p.nodes[part].next;
                    }
                    if all_ok && part_count > 0 {
                        // Mirror `source_embed_shader_blob`: "GWEB\0" + stage + "\0" + parts joined by '\n'
                        bytes = 6 + stage.len + parts_bytes + (part_count - 1);
                    }
                }
                asset.append("<inline:");
                asset.append(if stage.len > 0 { stage[..] } else { "shader" });
                asset.push('>');
            }
        }

        rep.embeds.push(AuditEmbed {
            kind: span_push(rep.buf, kind_str),
            asset: span_push(rep.buf, asset),
            stage: span_push(rep.buf, stage),
            bytes: bytes,
            source: src,
            start: start,
            end: end,
            stdlib: is_lib,
        });
    }

    sort(rep.embeds) { a, b =>
        audit_embed_less(
            p,
            rep.buf,
            a,
            b
        )
    };
}

// ---- Section 4: thread_fn isolation (globals, queues, indirect calls) ----

// Complete thread dependency walker augmenting `thread_globals`: traverses
// every sibling initializer in multi-initializer `N_VARIABLE.right` lists
// (`let a, b = 1, g;`) for both global variable captures and queue operations.
fn audit_thread_details(
    p: Program&,
    fn_node: i64,
    globals: bool[>..]&,
    rep: AuditReport&
) -> bool, i64, i64 {
    let qstart = rep.thread_queues.len;
    var uses_indirect = false;
    var seen: bool[>..] = [];
    seen.resize(p.nodes.len, false);
    var types_seen: bool[>..] = [];
    types_seen.resize(p.types.len, false);
    thread_type_globals(
        p,
        p.nodes[fn_node].type_id,
        globals,
        types_seen
    );
    var work: i64[>..] = [p.nodes[fn_node].right];
    var tmp: u8[>..] = [];

    while work.len > 0 {
        let node = work.pop();
        if node < 0 || node >= p.nodes.len || seen[node] { continue; }
        seen[node] = true;
        let n: const Node& = p.nodes[node];
        if n.kind == N_FUNCTION || n.kind == N_STRUCT || n.kind == N_ENUM || n.kind == N_ALIAS {
            continue;
        }
        thread_type_globals(
            p,
            n.type_id,
            globals,
            types_seen
        );
        if n.kind == N_CALL && n.symbol >= 0 && n.symbol < p.symbols.len {
            let qty = thread_queue_type(p, node);
            if qty >= 0 {
                let op_idx = p.symbols[n.symbol].index as i64;
                let op_bit = if op_idx == 10 { QOP_PUT } else if op_idx == 11 { QOP_GET } else if op_idx == 12 {
                    QOP_POLL
                } else { QOP_LIMIT };
                var matched = -1;
                for qi in qstart..rep.thread_queues.len {
                    if thread_queue_same(p, rep.thread_queues[qi].type_id, qty) {
                        matched = qi;
                        break;
                    }
                }
                if matched >= 0 {
                    rep.thread_queues[matched].ops |= op_bit;
                } else {
                    tmp.clear();
                    inspect_render_type(
                        p,
                        qty,
                        tmp,
                        0,
                        false
                    );
                    rep.thread_queues.push(AuditThreadQueue {
                        type_id: qty,
                        type_name: span_push(rep.buf, tmp),
                        ops: op_bit,
                    });
                }
            }
        }
        if (n.kind == N_NAME || n.kind == N_CALL) && n.symbol >= 0 && n.symbol < p.symbols.len {
            let s: const Symbol& = p.symbols[n.symbol];
            thread_type_globals(
                p,
                s.type_id,
                globals,
                types_seen
            );
            if (s.flags & S_GLOBAL) != 0 {
                globals[n.symbol] = true;
            }
            if (s.flags & S_FUNCTION) != 0 && s.node >= 0 && s.node < p.nodes.len {
                work.push(p.nodes[s.node].right);
            }
        }
        if n.kind == N_CALL && n.left >= 0 && n.left < p.nodes.len {
            let callee: const Node& = p.nodes[n.left];
            if callee.type_id >= 0 &&
                callee.type_id < p.types.len &&
                p.types[callee.type_id].kind == TY_FN &&
                (callee.symbol < 0 ||
                    callee.symbol >= p.symbols.len ||
                    (p.symbols[callee.symbol].flags & S_FUNCTION) == 0) {
                uses_indirect = true;
                for cand in p.nodes {
                    if (cand.kind == N_FUNCTION || cand.kind == N_FUNCTION_VALUE) &&
                        cand.type_id == callee.type_id &&
                        (cand.flags & F_GENERIC) == 0 {
                        work.push(cand.right);
                    }
                }
            }
        }
        var ch = n.first as i64;
        while ch >= 0 {
            work.push(ch);
            ch = p.nodes[ch].next;
        }
        if n.kind != N_VARIABLE && n.kind != N_PARAM && n.kind != N_FIELD && n.kind != N_RECORD {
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
        if n.kind == N_CALL && (n.flags & F_DISPATCH) != 0 {
            var arm = n.third as i64;
            while arm >= 0 {
                let sel: const Node& = p.nodes[arm];
                if sel.symbol >= 0 && sel.symbol < p.symbols.len {
                    let target = p.symbols[sel.symbol].node as i64;
                    if target >= 0 && target < p.nodes.len {
                        work.push(p.nodes[target].right);
                    }
                }
                arm = sel.next;
            }
        } else if n.kind != N_CALL {
            work.push(n.third);
        }
    }
    return uses_indirect, qstart, rep.thread_queues.len - qstart;
}

fn audit_collect_threads(
    p: Program&,
    options: AuditOptions,
    rep: AuditReport&
) {
    var globals: bool[>..] = [];
    var tmp_name: u8[>..] = [];
    var tmp_type: u8[>..] = [];

    for id in 0..p.nodes.len {
        let kind = p.nodes[id].kind;
        let flags = p.nodes[id].flags;
        if kind != N_FUNCTION || (flags & F_THREAD) == 0 { continue; }
        if node_origin(p, id) >= 0 { continue; }
        let tok = p.nodes[id].token as i64;
        if tok < 0 || tok >= p.tokens.len { continue; }
        let src, start, end = inspect_token_span(p, tok);
        let is_lib = p.sources[src].library;
        if is_lib && !options.include_stdlib { continue; }

        thread_globals(p, id, globals, false);
        let uses_indirect, qstart, qlen = audit_thread_details(
            p,
            id,
            globals,
            rep
        );
        let gstart = rep.thread_globals.len;
        for sym_id in 0..globals.len {
            if !globals[sym_id] { continue; }
            let sym: const Symbol& = p.symbols[sym_id];
            let gtok = sym.name_token as i64;
            let gsrc, gstart_b, gend_b = inspect_token_span(p, gtok);
            let glib = p.sources[gsrc].library;
            tmp_name.clear();
            if sym.node >= 0 && sym.node < p.nodes.len {
                inspect_decl_name(p, sym.node, tmp_name);
            } else {
                tmp_name.append(token_text_ro(p, gtok));
            }
            tmp_type.clear();
            inspect_render_type(p, sym.type_id, tmp_type);
            rep.thread_globals.push(AuditThreadGlobal {
                name: span_push(rep.buf, tmp_name),
                type_name: span_push(rep.buf, tmp_type),
                mutable: (sym.flags & S_MUTABLE) != 0,
                source: gsrc,
                start: gstart_b,
                end: gend_b,
                stdlib: glib,
            });
        }
        let glen = rep.thread_globals.len - gstart;

        tmp_name.clear();
        inspect_decl_name(p, id, tmp_name);
        rep.threads.push(AuditThread {
            name: span_push(rep.buf, tmp_name),
            source: src,
            start: start,
            end: end,
            stdlib: is_lib,
            main_thread_only: p.sources[src].main_thread_only,
            uses_indirect_calls: uses_indirect,
            globals_start: gstart,
            globals_len: glen,
            queues_start: qstart,
            queues_len: qlen,
        });
    }

    sort(rep.threads) { a, b =>
        audit_thread_less(
            p,
            rep.buf,
            a,
            b
        )
    };
}

// ---- Output: JSON & structured terminal report ----

fn put_queue_ops_json(ops: i64, out: u8[>..]&) {
    out.push('[');
    var n = 0;
    if (ops & QOP_PUT) != 0 {
        out.append("\"qput\"");
        n++;
    }
    if (ops & QOP_GET) != 0 {
        if n > 0 { out.push(','); }
        out.append("\"qget\"");
        n++;
    }
    if (ops & QOP_POLL) != 0 {
        if n > 0 { out.push(','); }
        out.append("\"qpoll\"");
        n++;
    }
    if (ops & QOP_LIMIT) != 0 {
        if n > 0 { out.push(','); }
        out.append("\"qlimit\"");
    }
    out.push(']');
}

fn put_queue_ops_text(ops: i64, out: u8[>..]&) {
    var n = 0;
    if (ops & QOP_PUT) != 0 {
        out.append("qput");
        n++;
    }
    if (ops & QOP_GET) != 0 {
        if n > 0 { out.append(", "); }
        out.append("qget");
        n++;
    }
    if (ops & QOP_POLL) != 0 {
        if n > 0 { out.append(", "); }
        out.append("qpoll");
        n++;
    }
    if (ops & QOP_LIMIT) != 0 {
        if n > 0 { out.append(", "); }
        out.append("qlimit");
    }
}

fn audit_is_pure(rep: const AuditReport&) -> bool {
    for c in 0..CAP_COUNT {
        if rep.cap_present[c] { return false; }
    }
    return true;
}

fn audit_print_json(
    p: const Program&,
    entry: const u8[:],
    rep: const AuditReport&,
    failed_gates: const u8[:][:]
) {
    utf8_columns = true;
    var out: u8[>..] = [];
    out.append("{\"entry\":");
    put_string(out, entry);

    // externs
    out.append(",\"externs\":[");
    for e, i in rep.externs {
        if i > 0 { out.push(','); }
        var c = LineCursor { text: source_text(p, e.source) };
        out.append("{\"name\":");
        put_string(out, span_text(rep.buf, e.name));
        out.append(",\"symbol\":");
        put_string(out, span_text(rep.buf, e.symbol));
        let lib = span_text(rep.buf, e.library);
        if lib.len > 0 {
            out.append(",\"library\":");
            put_string(out, lib);
        }
        out.append(",\"path\":");
        put_string(out, source_path(p, e.source));
        out.append(",\"range\":");
        put_range(
            out,
            c,
            e.start,
            e.end
        );
        format(
            out,
            ",\"stdlib\":",
            e.stdlib,
            ",\"mainThreadOnly\":",
            e.main_thread_only,
            ",\"reachable\":",
            e.reachable,
            "}"
        );
    }
    out.push(']');

    // trusted
    out.append(",\"trusted\":[");
    for tr, i in rep.trusted {
        if i > 0 { out.push(','); }
        var c = LineCursor { text: source_text(p, tr.source) };
        out.append("{\"name\":");
        put_string(out, span_text(rep.buf, tr.name));
        out.append(",\"path\":");
        put_string(out, source_path(p, tr.source));
        out.append(",\"range\":");
        put_range(
            out,
            c,
            tr.start,
            tr.end
        );
        format(
            out,
            ",\"stdlib\":",
            tr.stdlib,
            ",\"reachable\":",
            tr.reachable,
            "}"
        );
    }
    out.push(']');

    // unsafeRefCast summary + unsafeCasts
    format(
        out,
        ",\"unsafeRefCast\":{\"detected\":",
        rep.has_unsafe_ref_cast,
        ",\"exact\":",
        rep.unsafe_ref_cast_exact,
        ",\"userRefCastCount\":",
        rep.user_ref_cast_count,
        "}"
    );
    out.append(",\"unsafeCasts\":[");
    for uc, i in rep.casts {
        if i > 0 { out.push(','); }
        var c = LineCursor { text: source_text(p, uc.source) };
        out.append("{\"path\":");
        put_string(out, source_path(p, uc.source));
        out.append(",\"range\":");
        put_range(
            out,
            c,
            uc.start,
            uc.end
        );
        out.append(",\"sourceType\":");
        put_string(out, span_text(rep.buf, uc.source_type));
        out.append(",\"targetType\":");
        put_string(out, span_text(rep.buf, uc.target_type));
        format(
            out,
            ",\"refCast\":",
            uc.ref_cast,
            ",\"stdlib\":",
            uc.stdlib,
            ",\"reachable\":",
            uc.reachable,
            "}"
        );
    }
    out.push(']');

    // embeds
    out.append(",\"embeds\":[");
    for emb, i in rep.embeds {
        if i > 0 { out.push(','); }
        var c = LineCursor { text: source_text(p, emb.source) };
        out.append("{\"kind\":");
        put_string(out, span_text(rep.buf, emb.kind));
        out.append(",\"asset\":");
        put_string(out, span_text(rep.buf, emb.asset));
        let st = span_text(rep.buf, emb.stage);
        if st.len > 0 {
            out.append(",\"stage\":");
            put_string(out, st);
        }
        format(out, ",\"bytes\":", emb.bytes);
        out.append(",\"path\":");
        put_string(out, source_path(p, emb.source));
        out.append(",\"range\":");
        put_range(
            out,
            c,
            emb.start,
            emb.end
        );
        format(out, ",\"stdlib\":", emb.stdlib, "}");
    }
    out.push(']');

    // threads
    out.append(",\"threads\":[");
    for th, i in rep.threads {
        if i > 0 { out.push(','); }
        var c = LineCursor { text: source_text(p, th.source) };
        out.append("{\"name\":");
        put_string(out, span_text(rep.buf, th.name));
        out.append(",\"path\":");
        put_string(out, source_path(p, th.source));
        out.append(",\"range\":");
        put_range(
            out,
            c,
            th.start,
            th.end
        );
        format(
            out,
            ",\"stdlib\":",
            th.stdlib,
            ",\"mainThreadOnly\":",
            th.main_thread_only,
            ",\"usesIndirectCalls\":",
            th.uses_indirect_calls,
            ",\"globals\":["
        );
        for gi in 0..th.globals_len {
            if gi > 0 { out.push(','); }
            let g = rep.thread_globals[th.globals_start + gi];
            var gc = LineCursor { text: source_text(p, g.source) };
            out.append("{\"name\":");
            put_string(out, span_text(rep.buf, g.name));
            out.append(",\"type\":");
            put_string(out, span_text(rep.buf, g.type_name));
            format(out, ",\"mutable\":", g.mutable);
            out.append(",\"path\":");
            put_string(out, source_path(p, g.source));
            out.append(",\"range\":");
            put_range(
                out,
                gc,
                g.start,
                g.end
            );
            format(out, ",\"stdlib\":", g.stdlib, "}");
        }
        out.append("],\"queues\":[");
        for qi in 0..th.queues_len {
            if qi > 0 { out.push(','); }
            let q = rep.thread_queues[th.queues_start + qi];
            out.append("{\"type\":");
            put_string(out, span_text(rep.buf, q.type_name));
            out.append(",\"ops\":");
            put_queue_ops_json(q.ops, out);
            out.push('}');
        }
        out.append("]}");
    }
    out.push(']');

    // capabilities
    let pure = audit_is_pure(rep);
    format(out, ",\"capabilities\":{\"pure\":", pure, ",\"required\":[");
    if pure {
        out.append("\"pure\"");
    } else {
        var ci = 0;
        for cap in 0..CAP_COUNT {
            if !rep.cap_present[cap] { continue; }
            if ci > 0 { out.push(','); }
            put_string(out, cap_name(cap));
            ci++;
        }
    }
    out.append("],\"wtimeFlags\":[");
    var fi = 0;
    for cap in 0..CAP_COUNT {
        if !rep.cap_present[cap] { continue; }
        let flag = cap_wtime_flag(cap);
        if flag.len == 0 { continue; }
        if fi > 0 { out.push(','); }
        put_string(out, flag);
        fi++;
    }
    out.append("],\"reasons\":[");
    var ri = 0;
    for cap in 0..CAP_COUNT {
        if !rep.cap_present[cap] { continue; }
        if ri > 0 { out.push(','); }
        out.append("{\"capability\":");
        put_string(out, cap_name(cap));
        let flag = cap_wtime_flag(cap);
        if flag.len > 0 {
            out.append(",\"flag\":");
            put_string(out, flag);
        }
        out.append(",\"symbols\":[");
        var si = 0;
        for cs in rep.cap_symbols {
            if cs.cap != cap { continue; }
            if si > 0 { out.push(','); }
            put_string(out, span_text(rep.buf, cs.symbol));
            si++;
        }
        out.append("]}");
        ri++;
    }
    out.append("]}");

    // policy
    out.append(",\"failedGates\":[");
    for fg, i in failed_gates {
        if i > 0 { out.push(','); }
        put_string(out, fg);
    }
    out.append("]}\n");
    write_stdout(out);
}

fn audit_print_text(
    p: const Program&,
    entry: const u8[:],
    rep: const AuditReport&,
    failed_gates: const u8[:][:]
) {
    utf8_columns = true;
    var out: u8[>..] = [];
    format(out, "Audit: ", entry, "\n");

    // Minimal wtime sandbox capabilities
    let pure = audit_is_pure(rep);
    out.append("\nCapabilities (minimal wtime sandbox):\n");
    if pure {
        out.append("  pure (no host capabilities required)\n");
    } else {
        for cap in 0..CAP_COUNT {
            if !rep.cap_present[cap] { continue; }
            format(out, "  ", cap_name(cap));
            let flag = cap_wtime_flag(cap);
            if flag.len > 0 {
                format(out, " (", flag, ")");
            }
            out.append(": ");
            var si = 0;
            for cs in rep.cap_symbols {
                if cs.cap != cap { continue; }
                if si > 0 { out.append(", "); }
                out.append(span_text(rep.buf, cs.symbol));
                si++;
            }
            out.push('\n');
        }
    }

    // extern declarations
    format(out, "\nExtern declarations (", rep.externs.len, "):\n");
    if rep.externs.len == 0 {
        out.append("  none\n");
    } else {
        for e in rep.externs {
            format(
                out,
                "  ",
                span_text(rep.buf, e.name),
                " = \"",
                span_text(rep.buf, e.symbol),
                "\"  "
            );
            let lib = span_text(rep.buf, e.library);
            if lib.len > 0 {
                format(out, "[lib ", lib, "] ");
            }
            format(out, source_path(p, e.source), ":");
            inspect_put_pos_text(source_text(p, e.source), e.start, out);
            out.append(if e.reachable { "  reachable" } else { "  unreachable" });
            if e.main_thread_only {
                out.append("  main_thread_only");
            }
            if e.stdlib { out.append("  stdlib"); }
            out.push('\n');
        }
    }

    // trusted functions
    format(out, "\nTrusted functions (", rep.trusted.len, "):\n");
    if rep.trusted.len == 0 {
        out.append("  none\n");
    } else {
        for tr in rep.trusted {
            format(out, "  ", span_text(rep.buf, tr.name), "  ", source_path(p, tr.source), ":");
            inspect_put_pos_text(source_text(p, tr.source), tr.start, out);
            out.append(if tr.reachable { "  reachable" } else { "  unreachable" });
            if tr.stdlib { out.append("  stdlib"); }
            out.push('\n');
        }
    }

    // unchecked as! and unsafe ref casts
    format(
        out,
        "\nUnchecked casts (as!: ",
        rep.casts.len,
        ", unsafe ref casts: ",
        rep.user_ref_cast_count,
        ", compiler ref-cast flag: ",
        rep.has_unsafe_ref_cast,
        ", exact: ",
        rep.unsafe_ref_cast_exact,
        "):\n"
    );
    if rep.casts.len == 0 {
        out.append("  none\n");
    } else {
        for uc in rep.casts {
            format(out, "  ", source_path(p, uc.source), ":");
            inspect_put_pos_text(source_text(p, uc.source), uc.start, out);
            format(
                out,
                "  ",
                span_text(rep.buf, uc.source_type),
                " -> ",
                span_text(rep.buf, uc.target_type)
            );
            if uc.ref_cast {
                out.append("  [unsafe-ref-cast]");
            }
            out.append(if uc.reachable { "  reachable" } else { "  unreachable" });
            if uc.stdlib { out.append("  stdlib"); }
            out.push('\n');
        }
    }

    // embedded assets
    format(out, "\nEmbedded assets (", rep.embeds.len, "):\n");
    if rep.embeds.len == 0 {
        out.append("  none\n");
    } else {
        for emb in rep.embeds {
            format(
                out,
                "  ",
                span_text(rep.buf, emb.kind),
                "  ",
                span_text(rep.buf, emb.asset)
            );
            let st = span_text(rep.buf, emb.stage);
            if st.len > 0 {
                format(out, " [", st, "]");
            }
            format(out, "  ", emb.bytes, " bytes  ", source_path(p, emb.source), ":");
            inspect_put_pos_text(source_text(p, emb.source), emb.start, out);
            if emb.stdlib { out.append("  stdlib"); }
            out.push('\n');
        }
    }

    // thread_fn isolation
    format(out, "\nThread functions (", rep.threads.len, "):\n");
    if rep.threads.len == 0 {
        out.append("  none\n");
    } else {
        for th in rep.threads {
            format(
                out,
                "  thread_fn ",
                span_text(rep.buf, th.name),
                "  ",
                source_path(p, th.source),
                ":"
            );
            inspect_put_pos_text(source_text(p, th.source), th.start, out);
            if th.main_thread_only {
                out.append("  main_thread_only");
            }
            if th.uses_indirect_calls { out.append("  indirect_calls"); }
            out.push('\n');
            if th.globals_len == 0 {
                out.append("    globals: none\n");
            } else {
                format(out, "    globals (", th.globals_len, "):\n");
                for gi in 0..th.globals_len {
                    let g = rep.thread_globals[th.globals_start + gi];
                    format(
                        out,
                        "      ",
                        if g.mutable { "var " } else { "let " },
                        span_text(rep.buf, g.name),
                        ": ",
                        span_text(rep.buf, g.type_name),
                        "  ",
                        source_path(p, g.source),
                        ":"
                    );
                    inspect_put_pos_text(source_text(p, g.source), g.start, out);
                    if g.stdlib { out.append("  stdlib"); }
                    out.push('\n');
                }
            }
            if th.queues_len == 0 {
                out.append("    queues: none\n");
            } else {
                format(out, "    queues (", th.queues_len, "):\n");
                for qi in 0..th.queues_len {
                    let q = rep.thread_queues[th.queues_start + qi];
                    format(out, "      ", span_text(rep.buf, q.type_name), " (");
                    put_queue_ops_text(q.ops, out);
                    out.append(")\n");
                }
            }
        }
    }

    if failed_gates.len > 0 {
        out.append("\nPolicy gate failed (--fail-on): ");
        for fg, i in failed_gates {
            if i > 0 { out.append(", "); }
            out.append(fg);
        }
        out.push('\n');
    }
    write_stdout(out);
}

fn audit_run(
    p: Program&,
    entry: const u8[:],
    options: AuditOptions
) -> i64 {
    if is_dir(entry) || !file_exists(entry) {
        fmt_error("goose-tools audit: cannot open file: ", entry);
        return 2;
    }
    var scopes = Scopes {};
    if analyze(p, entry, scopes) {
        analyze_lifetimes(p, scopes);
    }
    if p.sources.len == 0 {
        fmt_error("goose-tools audit: cannot read ", entry);
        return 2;
    }
    inspect_name_build_source(p, entry);
    if p.diagnostics.len > 0 {
        inspect_print_errors(p, "goose-tools audit", options.json);
        return 2;
    }

    var reachable: bool[>..] = [];
    audit_compute_reachability(p, reachable);

    var rep = AuditReport {};
    rep.cap_present.resize(CAP_COUNT, false);
    audit_collect_externs(
        p,
        reachable,
        options,
        rep
    );
    audit_collect_trusted(
        p,
        reachable,
        options,
        rep
    );
    audit_collect_casts(
        p,
        reachable,
        options,
        rep
    );
    audit_collect_embeds(p, options, rep);
    audit_collect_threads(p, options, rep);

    var failed_gates: const u8[:][>..] = [];
    if options.fail_extern && rep.externs.len > 0 {
        failed_gates.push("extern");
    }
    if options.fail_trusted && rep.trusted.len > 0 {
        failed_gates.push("trusted");
    }
    if options.fail_unsafe_cast && rep.casts.len > 0 {
        failed_gates.push("unsafe-cast");
    }
    if options.fail_embed && rep.embeds.len > 0 {
        failed_gates.push("embed");
    }
    if options.fail_thread_global {
        var any_tg = false;
        for th in rep.threads {
            for gi in 0..th.globals_len {
                let g = rep.thread_globals[th.globals_start + gi];
                if !g.stdlib || options.include_stdlib {
                    any_tg = true;
                    break;
                }
            }
            if any_tg { break; }
        }
        if any_tg {
            failed_gates.push("thread-global");
        }
    }

    if options.json {
        audit_print_json(
            p,
            entry,
            rep,
            failed_gates
        );
    } else {
        audit_print_text(
            p,
            entry,
            rep,
            failed_gates
        );
    }
    return if failed_gates.len > 0 { 1 } else { 0 };
}
