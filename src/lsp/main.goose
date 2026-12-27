// Command lines for lint and lsp. The server needs two programs. The lifetime
// checker follows a program's tables apart only where each is a local here:
// through a struct or a function that makes a program, clearing one table
// counts as clearing them all.
import std;
import os;
import lsp.server;
import lint;
import catalogue;

fn checker_main(arguments: u8[:][:], lint: bool) -> i64 {
    let name = if lint { "goose-tools lint: " } else { "goose-tools lsp: " };
    var entry: u8[>..] = [];
    var options = LintOptions {};
    var catalogue = false;
    var explain = -1;
    var i = 0;
    while i < arguments.len {
        let a = arguments[i];
        i++;
        if lint && (a == "--list-rules" || a == "--explain") {
            if catalogue {
                fmt_error(name, "give one rule lookup");
                return 2;
            }
            catalogue = true;
            if a == "--explain" {
                if i >= arguments.len || arguments[i].len == 0 || arguments[i][0] == '-' {
                    fmt_error(name, "--explain requires a rule ID");
                    return 2;
                }
                explain = i;
                i++;
            }
            continue;
        }
        if lint && a == "--explain-skipped" {
            options.explain_skipped = true;
            continue;
        }
        if lint && a == "--advice" {
            options.advice = true;
            continue;
        }
        if lint && a == "--sarif" {
            options.sarif = true;
            continue;
        }
        if lint && a == "--json" {
            options.json = true;
            continue;
        }
        if lint && a == "--performance-only" {
            options.performance_only = true;
            continue;
        }
        if lint && a == "--no-fixes" {
            options.no_fixes = true;
            continue;
        }
        if lint && a == "--diff" {
            options.diff = true;
            continue;
        }
        if !lint && a == "--stdio" { continue; }
        if a == "--help" || a == "-h" {
            write_stdout(if lint { LINT_USAGE } else { LSP_USAGE });
            return 0;
        }
        if a == "--stdlib" && i < arguments.len {
            standard_library.clear();
            if !absolute_path(arguments[i], standard_library) {
                fmt_error(name, "give --stdlib an absolute path");
                return 2;
            }
            i++;
            continue;
        }
        if lint && a.len > 0 && a[0] != '-' {
            if entry.len > 0 {
                fmt_error(name, "give one entry file");
                return 2;
            }
            if !absolute_path(a, entry) {
                fmt_error(name, "unknown working directory, give an absolute path");
                return 2;
            }
            continue;
        }
        fmt_error(name, "unknown option ", a);
        return 2;
    }
    if catalogue {
        if entry.len > 0 ||
            options.sarif ||
            options.diff ||
            options.advice ||
            options.explain_skipped ||
            options.no_fixes ||
            options.performance_only {
            fmt_error(
                name,
                "rule lookups accept --json and no entry file or checking options"
            );
            return 2;
        }
        return lint_catalogue(
            options.json,
            if explain >= 0 {
                arguments[explain][..]
            } else { "" }
        );
    }
    if options.sarif && (options.json || options.diff) {
        fmt_error(name, "--sarif cannot be combined with --json or --diff");
        return 2;
    }
    if options.diff && options.no_fixes {
        fmt_error(name, "--diff cannot be combined with --no-fixes");
        return 2;
    }
    if options.diff && options.json {
        fmt_error(name, "--diff cannot be combined with --json");
        return 2;
    }
    if lint && entry.len == 0 {
        write_stderr(LINT_USAGE);
        return 2;
    }
    if !file_exists(str(standard_library, "/std.goose")) {
        fmt_error(
            name,
            "no standard library in ",
            if standard_library.len > 0 { standard_library[..] } else {
                "(no --stdlib)"
            }
        );
        return 2;
    }
    var text_a: u8[>..] = [];
    var messages_a: u8[>..] = [];
    var sources_a: Source[>..] = [];
    var tokens_a: Token[>..] = [];
    var nodes_a: Node[>..] = [];
    var types_a: Type[>..] = [];
    var node_extra_slots_a: i32[>..] = [];
    var node_extra_direct_a: i32[>..] = [];
    var node_extras_a: NodeExtra[>..] = [];
    var token_columns_a: TokenColumn[>..] = [];
    var symbols_a: Symbol[>..] = [];
    var diagnostics_a: Diagnostic[>..] = [];
    var warnings_a: Diagnostic[>..] = [];
    var type_properties_a: i8[>..] = [];
    var builtin_symbols_a: i64[>..] = [];
    var type_buckets_a: TypeBucket[>..] = [];
    var type_links_a: TypeLink[>..] = [];
    var type_scan_marks_a: i64[>..] = [];
    var type_holds_a: i64[>..] = [];
    var enum_fixed_cache_a: i8[>..] = [];
    var inline_sites_a: InlineSite[>..] = [];
    var function_order_a: i64[>..] = [];
    var instantiation_stack_a: InstantiationSite[>..] = [];
    var region_profile_a: i64[>..] = [];
    var cache_probes_a: CacheProbe[>..] = [];
    var cache_probe_text_a: u8[>..] = [];
    var index_a = DiagnosticIndex {};
    var idents_a = IdentPool {};
    var coro_a = CoroData {};
    var a = Program {
        diag_index: index_a,
        text: text_a,
        messages: messages_a,
        sources: sources_a,
        tokens: tokens_a,
        nodes: nodes_a,
        types: types_a,
        node_extra_slots: node_extra_slots_a,
        node_extra_direct: node_extra_direct_a,
        node_extras: node_extras_a,
        token_columns: token_columns_a,
        symbols: symbols_a,
        diagnostics: diagnostics_a,
        warnings: warnings_a,
        type_properties: type_properties_a,
        builtin_symbols: builtin_symbols_a,
        type_buckets: type_buckets_a,
        type_links: type_links_a,
        type_scan_marks: type_scan_marks_a,
        type_holds: type_holds_a,
        enum_fixed_cache: enum_fixed_cache_a,
        inline_sites: inline_sites_a,
        function_order: function_order_a,
        instantiation_stack: instantiation_stack_a,
        region_profile: region_profile_a,
        idents: idents_a,
        cache_probes: cache_probes_a,
        cache_probe_text: cache_probe_text_a,
        coro: coro_a,
    };
    var text_b: u8[>..] = [];
    var messages_b: u8[>..] = [];
    var sources_b: Source[>..] = [];
    var tokens_b: Token[>..] = [];
    var nodes_b: Node[>..] = [];
    var types_b: Type[>..] = [];
    var node_extra_slots_b: i32[>..] = [];
    var node_extra_direct_b: i32[>..] = [];
    var node_extras_b: NodeExtra[>..] = [];
    var token_columns_b: TokenColumn[>..] = [];
    var symbols_b: Symbol[>..] = [];
    var diagnostics_b: Diagnostic[>..] = [];
    var warnings_b: Diagnostic[>..] = [];
    var type_properties_b: i8[>..] = [];
    var builtin_symbols_b: i64[>..] = [];
    var type_buckets_b: TypeBucket[>..] = [];
    var type_links_b: TypeLink[>..] = [];
    var type_scan_marks_b: i64[>..] = [];
    var type_holds_b: i64[>..] = [];
    var enum_fixed_cache_b: i8[>..] = [];
    var inline_sites_b: InlineSite[>..] = [];
    var function_order_b: i64[>..] = [];
    var instantiation_stack_b: InstantiationSite[>..] = [];
    var region_profile_b: i64[>..] = [];
    var cache_probes_b: CacheProbe[>..] = [];
    var cache_probe_text_b: u8[>..] = [];
    var index_b = DiagnosticIndex {};
    var idents_b = IdentPool {};
    var coro_b = CoroData {};
    var b = Program {
        diag_index: index_b,
        text: text_b,
        messages: messages_b,
        sources: sources_b,
        tokens: tokens_b,
        nodes: nodes_b,
        types: types_b,
        node_extra_slots: node_extra_slots_b,
        node_extra_direct: node_extra_direct_b,
        node_extras: node_extras_b,
        token_columns: token_columns_b,
        symbols: symbols_b,
        diagnostics: diagnostics_b,
        warnings: warnings_b,
        type_properties: type_properties_b,
        builtin_symbols: builtin_symbols_b,
        type_buckets: type_buckets_b,
        type_links: type_links_b,
        type_scan_marks: type_scan_marks_b,
        type_holds: type_holds_b,
        enum_fixed_cache: enum_fixed_cache_b,
        inline_sites: inline_sites_b,
        function_order: function_order_b,
        instantiation_stack: instantiation_stack_b,
        region_profile: region_profile_b,
        idents: idents_b,
        cache_probes: cache_probes_b,
        cache_probe_text: cache_probe_text_b,
        coro: coro_b,
    };
    if lint {
        return lint_program(
            a,
            b,
            entry,
            options
        );
    }
    var state = State {};
    var v = Server {
        s: state,
        a: a,
        b: b
    };
    return serve(v);
}
