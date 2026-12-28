// One checked program: goosew's front end over a root file and what it imports.
import std;
import os;
import lsp.documents;
import lsp.text;
import frontend.model;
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

// What checking a program's lifetimes needs from checking its types.
root struct Scopes {
    parents: i64[>..] = [],
    depths: i64[>..] = [],
    functions: i64[>..] = [],
    pools: i64[>..] = [],
    // The CLI can retain a conservative veto per function node. Empty in
    // the editor. Absence of a recorded effect does not establish purity.
    effects: bool[>..] = [],
    due: bool = false, // The types are fine, the lifetimes unchecked.
}

// Loads the program of `root` and checks its types. What it finds is in `p`.
// False where a file is missing or does not parse, and nothing was checked.
fn analyze(
    p: Program&,
    root: const u8[:],
    scopes: Scopes&,
    retain_effects: bool = false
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
