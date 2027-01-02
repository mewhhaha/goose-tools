// One checked program: goosew's front end over a root file and what it imports.
import std;
import os;
import lsp.documents;
import lsp.text;
import frontend.model;
import frontend.parser;
import frontend.sources;
import frontend.checker;

// The front end declares these in its driver, which this program leaves out.
// They fetch `import ... from "host/repo@ref"` packages with git: a server
// answers from what is on the disk, so here the fetch fails.
fn driver_is_windows() -> bool {
    return false;
}

fn driver_quote(
    out: u8[>..]&,
    value: const u8[:],
    win: bool = false
) {
    out.append(value);
}

fn driver_exec(command: u8[>..]&, win: bool = false) -> i64 {
    return 1;
}

// Where the standard library is.
var standard_library: u8[>..] = [];

fn clear_program(p: Program&) {
    p.text.clear();
    p.messages.clear();
    p.sources.clear();
    p.tokens.clear();
    p.nodes.clear();
    p.types.clear();
    p.node_extra_slots.clear();
    p.node_extra_direct.clear();
    p.node_extras.clear();
    p.node_extra_neg = 0;
    p.token_columns.clear();
    p.symbols.clear();
    diagnostic_index_reset(p.diag_index);
    p.diagnostics.clear();
    p.warnings.clear();
    p.type_properties.clear();
    p.builtin_symbols.clear();
    p.type_buckets.clear();
    p.type_links.clear();
    p.type_indexed = 0;
    p.type_scan_marks.clear();
    p.type_scan_stamp = 0;
    p.type_holds.clear();
    p.enum_fixed_cache.clear();
    p.inline_sites.clear();
    p.function_order.clear();
    p.instantiation_stack.clear();
    p.instantiation_depth = 0;
    p.region_profile.clear();
    ident_pool_reset(p.idents);
    p.ident_count = 0;
    p.cache_probes.clear();
    p.cache_probe_text.clear();
    p.entry = -1;
    p.first_decl_source = -1;
    p.saw_inline_checkfree = false;
    p.has_checked_checkfree = false;
    p.any_linear_type = false;
    p.has_expansion_bindings = false;
    p.has_optional_operand = false;
    p.has_unsafe_ref_cast = false;
    p.unsafe_ref_cast_exact = true;
    coro_reset(p.coro);
}

// Snapshot records retained optionally by `expand` during `analyze`.
struct ConstSite {
    node: i64 = -1,
    kind: i32 = 0,
    context: i64 = 0,
    owner_fn: i64 = -1,
    top_fn: i64 = -1,
    owner_var: i64 = -1,
    parent: i64 = -1,
    parent_token: i64 = -1,
    token: i64 = -1,
    end_token: i64 = -1,
    branch_start: i64 = 0,
    branch_len: i64 = 0,
    is_stdlib: bool = false,
}

struct SavedSpec {
    original: i64 = -1,
    symbol: i64 = -1,
    binding_start: i64 = 0,
    binding_count: i64 = 0,
    layout_only: bool = false,
}

struct SavedBinding {
    parameter: i64 = -1,
    value: i64 = -1,
}

// What checking a program's lifetimes needs from checking its types.
root struct Scopes {
    parents: i64[>..] = [],
    depths: i64[>..] = [],
    functions: i64[>..] = [],
    pools: i64[>..] = [],
    // The CLI can retain a conservative veto per function node. Empty in
    // the editor. Absence of a recorded effect does not establish purity.
    effects: bool[>..] = [],
    // Retained only when `retain_specs` is true (for `goose-tools expand`).
    const_sites: ConstSite[>..] = [],
    branch_tokens: i64[>..] = [],
    specs: SavedSpec[>..] = [],
    bindings: SavedBinding[>..] = [],
    due: bool = false, // The types are fine, the lifetimes unchecked.
}

fn analysis_brace_end(p: const Program&, open_tok: i64) -> i64 {
    if open_tok < 0 || open_tok >= p.tokens.len { return open_tok; }
    let src = p.tokens[open_tok].source as i64;
    if src < 0 || src >= p.sources.len { return open_tok; }
    // Tokens produced by `parse_deferred_body` are appended past `p.sources[src].token_end`.
    let limit = if open_tok < p.sources[src].token_end {
        p.sources[src].token_end
    } else {
        p.tokens.len
    };
    var depth = 0;
    var at = open_tok;
    while at < limit {
        if p.tokens[at].source != src { break; }
        let k = p.tokens[at].kind as i64;
        if k == T_EOF { break; }
        if k == T_LCURLY || k == T_LAZY_BODY {
            if k == T_LAZY_BODY && depth == 0 { return at; }
            depth++;
        } else if k == T_RCURLY {
            depth--;
            if depth <= 0 { return at; }
        }
        at++;
    }
    return open_tok;
}

recursive fn analysis_snapshot_const_walk(
    p: const Program&,
    node: i64,
    parent: i64,
    owner_fn: i64,
    top_fn: i64,
    owner_var: i64,
    is_stdlib: bool,
    scopes: Scopes&
) {
    if node < 0 || node >= p.nodes.len { return; }
    let n: const Node& = p.nodes[node];
    if n.kind == N_IMPORT || n.kind == N_EMPTY { return; }

    if n.kind == N_CONST_IF {
        let bstart = scopes.branch_tokens.len;
        var at = node;
        var last_branch = -1;
        while at >= 0 && p.nodes[at].kind == N_CONST_IF {
            let br = p.nodes[at].right as i64;
            if br >= 0 {
                scopes.branch_tokens.push(p.nodes[br].token);
                last_branch = br;
            }
            at = p.nodes[at].third;
        }
        if at >= 0 {
            scopes.branch_tokens.push(p.nodes[at].token);
            last_branch = at;
        }
        let end_tok = if last_branch >= 0 {
            analysis_brace_end(p, p.nodes[last_branch].token)
        } else { n.token };
        let ptok = if parent >= 0 { p.nodes[parent].token as i64 } else { -1 };
        scopes.const_sites.push(ConstSite {
            node: node,
            kind: N_CONST_IF,
            context: n.integer,
            owner_fn: owner_fn,
            top_fn: top_fn,
            owner_var: owner_var,
            parent: parent,
            parent_token: ptok,
            token: n.token,
            end_token: end_tok,
            branch_start: bstart,
            branch_len: scopes.branch_tokens.len - bstart,
            is_stdlib: is_stdlib,
        });
        return;
    }

    if n.kind == N_CONST_FOR {
        let br = n.right as i64;
        let end_tok = if br >= 0 {
            analysis_brace_end(p, p.nodes[br].token)
        } else { n.token };
        let ptok = if parent >= 0 { p.nodes[parent].token as i64 } else { -1 };
        scopes.const_sites.push(ConstSite {
            node: node,
            kind: N_CONST_FOR,
            context: if br >= 0 && p.nodes[br].kind == N_RECORD { 1 } else if br >= 0 &&
                p.nodes[br].kind == N_MATCH { 2 } else { 0 },
            owner_fn: owner_fn,
            top_fn: top_fn,
            owner_var: owner_var,
            parent: parent,
            parent_token: ptok,
            token: n.token,
            end_token: end_tok,
            is_stdlib: is_stdlib,
        });
        return;
    }

    var next_fn = owner_fn;
    var next_top = top_fn;
    var next_var = owner_var;
    if n.kind == N_FUNCTION {
        if (n.flags & F_CORO_RESUME_FN) != 0 { return; }
        next_fn = node;
        if next_top < 0 {
            next_top = node;
        }
    } else if n.kind == N_VARIABLE && owner_fn < 0 {
        next_var = node;
    }

    var child = n.first as i64;
    while child >= 0 {
        analysis_snapshot_const_walk(
            p,
            child,
            node,
            next_fn,
            next_top,
            next_var,
            is_stdlib,
            scopes
        );
        child = p.nodes[child].next;
    }
    if n.kind != N_FUNCTION && n.kind != N_STRUCT && n.kind != N_ENUM && n.kind != N_ALIAS {
        analysis_snapshot_const_walk(
            p,
            n.left,
            node,
            next_fn,
            next_top,
            next_var,
            is_stdlib,
            scopes
        );
    }
    if n.kind == N_VARIABLE {
        var init = n.right as i64;
        while init >= 0 {
            analysis_snapshot_const_walk(
                p,
                init,
                node,
                next_fn,
                next_top,
                next_var,
                is_stdlib,
                scopes
            );
            init = p.nodes[init].next;
        }
    } else {
        analysis_snapshot_const_walk(
            p,
            n.right,
            node,
            next_fn,
            next_top,
            next_var,
            is_stdlib,
            scopes
        );
    }
    if n.kind != N_FUNCTION && n.kind != N_STRUCT && n.kind != N_ENUM && n.kind != N_ALIAS {
        analysis_snapshot_const_walk(
            p,
            n.third,
            node,
            next_fn,
            next_top,
            next_var,
            is_stdlib,
            scopes
        );
    }
}

// Loads the program of `root` and checks its types. What it finds is in `p`.
// False where a file is missing or does not parse, and nothing was checked.
fn analyze(
    p: Program&,
    root: const u8[:],
    scopes: Scopes&,
    retain_effects: bool = false,
    retain_specs: bool = false,
    parse_stdlib_bodies: bool = false
) -> bool {
    clear_program(p);
    p.check_only = true;
    initialize_types(p);
    var library: u8[>..] = [];
    library.append(standard_library);
    load_sources(p, root, library);
    if p.diagnostics.len > 0 { return false; }
    scopes.parents.clear();
    scopes.depths.clear();
    scopes.functions.clear();
    scopes.pools.clear();
    scopes.const_sites.clear();
    scopes.branch_tokens.clear();
    scopes.specs.clear();
    scopes.bindings.clear();
    if retain_specs {
        if parse_stdlib_bodies {
            let parsed_nodes = p.nodes.len;
            for id in 0..parsed_nodes {
                if p.nodes[id].kind == N_FUNCTION {
                    parse_deferred_body(p, id);
                }
            }
        }
        for s in p.sources {
            if s.root < 0 { continue; }
            analysis_snapshot_const_walk(
                p,
                s.root,
                -1,
                -1,
                -1,
                -1,
                s.library,
                scopes
            );
        }
    }
    // Use goosew's serial table layout from check_program_types.
    var tables = CheckTables {};
    var records = CheckReplay {};
    var checker = Checker {
        records: records,
        scopes: tables.scopes,
        variable_lookup: tables.variable_lookup,
        roots: tables.roots,
        root_nodes: tables.root_nodes,
        root_symbols: tables.root_symbols,
        link_scopes: tables.link_scopes,
        name_hashes: tables.name_hashes,
        effects: tables.effects,
        fn_lists: tables.fn_lists,
        return_roots: tables.return_roots,
        specializations: tables.specializations,
        spec_originals: tables.spec_originals,
        spec_hash_table: tables.spec_hash_table,
        bindings: tables.bindings,
        operation_functions: tables.operation_functions,
        syntax_nodes: tables.syntax_nodes,
        syntax_lookup: tables.syntax_lookup,
        reparse_body_tok: tables.reparse_body_tok,
        reparse_body_node: tables.reparse_body_node,
        reparse_nodes: tables.reparse_nodes,
        reparse_extra_slots: tables.reparse_extra_slots,
        reparse_extra_direct: tables.reparse_extra_direct,
        reparse_extras: tables.reparse_extras,
        global_table: tables.global_table,
        format_symbols: tables.format_symbols,
        namespace_aliases: tables.namespace_aliases,
        parameter_default_contexts: tables.parameter_default_contexts,
        render_cache: tables.render_cache,
        render_uses: tables.render_uses,
        render_hooks: tables.render_hooks,
        literal_uses: tables.literal_uses,
    };
    let whole = check_program_types_into(
        p,
        checker,
        false,
        scopes.parents,
        scopes.depths,
        scopes.functions,
        scopes.pools
    );
    scopes.due = whole && p.diagnostics.len == 0;
    if retain_effects && scopes.due {
        scopes.effects.clear();
        scopes.effects.resize(p.nodes.len, false);
        // Keep all entries, including root mutations that are only
        // propagated between callers in goosew's watch mode.
        for effect in checker.effects {
            if effect.function_node >= 0 &&
                effect.function_node < scopes.effects.len {
                scopes.effects[effect.function_node] = true;
            }
        }
        for head, id in checker.linear_effect_heads {
            if head >= 0 && id < scopes.effects.len {
                scopes.effects[id] = true;
            }
        }
    }
    if retain_specs && scopes.due {
        for b in tables.bindings {
            scopes.bindings.push(SavedBinding {
                parameter: b.parameter,
                value: b.value,
            });
        }
        for s in tables.specializations {
            scopes.specs.push(SavedSpec {
                original: s.original,
                symbol: s.symbol,
                binding_start: s.binding_start,
                binding_count: s.binding_count,
                layout_only: s.layout_only,
            });
        }
    }
    return true;
}

// The rest of the front end's check_program. In large programs it takes longer
// than checking the types, and only errors come of it.
fn analyze_lifetimes(p: Program&, scopes: Scopes&) {
    if !scopes.due { return; }
    scopes.due = false;
    // Copies, because the lifetime checker cannot tell these from p's arrays.
    var parents: i64[>..] = [];
    var depths: i64[>..] = [];
    var functions: i64[>..] = [];
    var pools: i64[>..] = [];
    parents.append(scopes.parents);
    depths.append(scopes.depths);
    functions.append(scopes.functions);
    pools.append(scopes.pools);
    check_lifetimes(
        p,
        parents,
        depths,
        functions,
        pools
    );
    if p.diagnostics.len == 0 {
        check_validate_thread_globals(p);
    }
}

// The pinned front end gives warnings text but no rule codes. Keep lint
// and the editor's quick fixes in agreement about which ones these are.
fn is_redundant_cast(message: const u8[:]) -> bool {
    return starts_with(message, "redundant `as");
}

fn is_redundant_reference(message: const u8[:]) -> bool {
    return starts_with(message, "redundant &");
}

// From program offsets to the source file's half-open byte range.
fn diagnostic_span(
    text: const u8[:],
    base: i64,
    d: Diagnostic
) -> i64, i64 {
    var start = d.start - base;
    var end = d.end - base;
    // One about code the compiler wrote itself has only a line.
    if start < 0 || start > text.len {
        start = min(line_start(text, d.line - 1) + max(d.column - 1, 0), text.len);
        end = start;
    }
    if end <= start && start < text.len && text[start] != '\n' {
        end = start + char_bytes(text[start]);
    }
    return start, end;
}
