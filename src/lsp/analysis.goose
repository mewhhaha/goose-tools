// One checked program: goosew's front end over a root file and what it imports.
import std;
import os;
import lsp.documents;
import frontend.model;
import frontend.sources;
import frontend.checker;

// The front end declares these in its driver, which this program leaves out.
// They fetch `import ... from "host/repo@ref"` packages with git: a server
// answers from what is on the disk, so here the fetch fails.
fn driver_is_windows() -> bool { return false; }
fn driver_quote(out: u8[>..]&, value: const u8[:], win: bool = false) { out.append(value); }
fn driver_exec(command: u8[>..]&, win: bool = false) -> i64 { return 1; }

// Where the standard library is.
var standard_library: u8[>..] = [];

fn clear_program(p: Program&) {
    p.text.clear(); p.messages.clear(); p.sources.clear();
    p.tokens.clear(); p.nodes.clear(); p.types.clear();
    p.node_extra_slots.clear(); p.node_extra_direct.clear(); p.node_extras.clear();
    p.node_extra_neg = 0;
    p.token_columns.clear(); p.symbols.clear();
    diagnostic_index_reset(p.diag_index);
    p.diagnostics.clear(); p.warnings.clear();
    p.type_properties.clear(); p.builtin_symbols.clear();
    p.type_buckets.clear(); p.type_links.clear(); p.type_indexed = 0;
    p.type_scan_marks.clear(); p.type_scan_stamp = 0; p.type_holds.clear(); p.enum_fixed_cache.clear();
    p.inline_sites.clear(); p.instantiation_stack.clear(); p.instantiation_depth = 0;
    p.region_profile.clear(); ident_pool_reset(p.idents); p.ident_count = 0;
    p.cache_probes.clear(); p.cache_probe_text.clear();
    p.entry = -1; p.first_decl_source = -1;
    p.saw_inline_checkfree = false; p.has_checked_checkfree = false;
    p.any_linear_type = false; p.has_expansion_bindings = false;
    p.has_optional_operand = false; p.has_unsafe_ref_cast = false; p.unsafe_ref_cast_exact = true;
    coro_reset(p.coro);
}

// Loads and checks the program of `root`. What it finds is in `p`. False where
// a file is missing or does not parse, and nothing was checked.
fn analyze(p: Program&, root: const u8[:]) -> bool {
    clear_program(p);
    p.check_only = true;
    initialize_types(p);
    var library: u8[>..] = [];
    library.append(standard_library);
    load_sources(p, root, library);
    if p.diagnostics.len > 0 { return false; }
    check_program(p);
    return true;
}
