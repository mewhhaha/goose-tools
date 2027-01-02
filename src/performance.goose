import performance.cost;
import performance.context;
import performance.loops;
import performance.evidence;
import performance.shrink;
import performance.bounded;
import performance.counted;
import performance.shifts;
import performance.right;
import performance.words;
import performance.builders;
import performance.materials;
import performance.dictionaries;
import performance.removal;
import performance.passes;
import performance.queries;
import performance.heads;
import performance.reuse;
import performance.bounds_layout;
import performance.scratch_stdlib;
import performance.control_cost;

// Source bytes can be program data. source_embed_file leaves a T_STRLIT
// pointing to the whole embedded file, even for an import or a constant
// path. Compare actual content so a second spelling cannot hide an alias.
// Scan tokens once for the whole entry, and only if there are edits.
fn perf_guard_edits(p: const Program&, rows: LintRow[>..]&) {
    var pending: bool[>..] = [];
    var blocked = false;
    for &row in rows {
        if row.reuse < 0 { continue; }
        if pending.len == 0 {
            pending.resize(p.sources.len, false);
        }
        pending[row.d.source] = true;
    }
    if pending.len == 0 { return; }
    for &t, i in p.tokens {
        if t.kind != T_STRLIT || t.text_start < 0 { continue; }
        // Shader payloads start with GWEB, NUL, four-letter stage, NUL.
        let skip = if token_is(p, i, "embed_shader") { 10 } else { 0 };
        if skip == 0 && !token_is(p, i, "embed_file") { continue; }
        for &s, source in p.sources {
            if pending[source] &&
                t.text_len == s.text_len + skip &&
                p.text[t.text_start + skip..t.text_start + t.text_len] == source_text(
                    p,
                    source
                ) {
                pending[source] = false;
                blocked = true;
            }
        }
    }
    if !blocked { return; }
    // Withhold the entire suggestion for an observed source.
    var kept = 0;
    for i in rows.len {
        let row = rows[i];
        if row.reuse >= 0 && !pending[row.d.source] { continue; }
        if kept != i {
            rows[kept] = row;
        }
        kept++;
    }
    while rows.len > kept {
        rows.pop();
    }
}

fn perf_trim(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    id: i64,
    rows: LintRow[>..]&
) {
    let outer = perf_std(p, lib, id);
    if outer != "trim" && outer != "trim_start" && outer != "trim_end" { return; }
    let n = p.nodes[id];
    let inner = perf_std(p, lib, n.first);
    if (inner != outer &&
        inner != "trim") ||
        p.nodes[n.first].type_id != n.type_id { return; }
    let src = p.nodes[p.nodes[n.first].first];
    if src.kind != N_NAME ||
        src.symbol < 0 ||
        p.symbols[src.symbol].flags != S_PARAMETER ||
        !perf_readonly(
            p,
            scopes,
            lib,
            p.symbols[n.symbol].node
        ) ||
        !perf_readonly(
            p,
            scopes,
            lib,
            p.symbols[p.nodes[n.first].symbol].node
        ) { return; }
    let k = n.token;
    let simple = k + 6 < p.tokens.len &&
        p.nodes[n.first].token == k + 2 &&
        src.token == k + 4 &&
        p.tokens[k].kind == T_IDENT &&
        p.tokens[k + 1].kind == T_LPAREN &&
        p.tokens[k + 2].kind == T_IDENT &&
        p.tokens[k + 3].kind == T_LPAREN &&
        p.tokens[k + 4].kind == T_IDENT &&
        p.tokens[k + 5].kind == T_RPAREN &&
        p.tokens[k + 6].kind == T_RPAREN &&
        (k == 0 ||
            (p.tokens[k - 1].kind != T_COLONCOLON && p.tokens[k - 1].kind != T_DOT)) &&
        perf_flat_tokens(p, k, k + 6);
    perf_note(
        p,
        rows,
        n.token,
        "repeat-trim",
        "The inner byte trim already covers this boundary. The outer trim repeats the boundary test. Keep the inner call alone.",
        false,
        if simple { k + 2 } else { -1 },
        if simple { k + 6 } else { -1 }
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[n.first].token,
        fact: "inner trim covers this boundary",
        input: p.nodes[n.first].first,
        query: id
    };
}

// A checked node may appear under a compile-time branch, a zero-trip
// loop, or in a specialization sharing tokens with other instantiations.
// Follow child roles, not arbitrary graph edges (especially not 'next'
// on an expression). A bit per node also bounds reuse of shared subtrees.
fn performance_checks(
    p: Program&,
    scopes: const Scopes&,
    advice: bool,
    explain: bool,
    rows: LintRow[>..]&
) {
    var lib = -1;
    var dict = -1;
    for s, i in p.sources {
        if s.library && s.text_len > 0 && source_text(p, i) == PERF_STD {
            lib = i;
        }
        if s.library &&
            s.text_len > 0 &&
            source_text(p, i) == PERF_DICTIONARY {
            dict = i;
        }
    }
    if !advice && p.has_unsafe_ref_cast { return; }
    var seen: u8[>..] = [];
    seen.resize(p.tokens.len, 0);
    // Saturate at four. Include reads outside our flow walk, even in
    // potentially dead arms. Missing an optimization is safer than silently
    // treating a second observation of an array as a single-use value.
    var uses: u8[>..] = [];
    if advice {
        uses.resize(p.symbols.len, 0);
    }
    var single_thread = !p.has_unsafe_ref_cast;
    // Reuse the token census to avoid a whole-program walk in their absence.
    // These are necessary conditions only. The live walk still has to prove
    // every contract, including which specialization the caller reached.
    var possible = advice;
    for &n, id in p.nodes {
        if !possible && (n.flags & F_CHECKED) != 0 {
            if n.kind == N_CALL &&
                n.token >= 0 &&
                !p.sources[p.tokens[n.token].source].library &&
                (perf_builtin(p, id, 24) &&
                    (perf_limited(p, perf_receiver(p, n.first)) ||
                        perf_dynamic_limit(p, perf_receiver(p, n.first))) ||
                    perf_builtin(p, id, 27) ||
                    perf_builtin(p, id, 26) ||
                    perf_builtin(p, id, 28) ||
                    dict >= 0 &&
                    perf_std(p, dict, id) == "remove") {
                possible = true;
            } else if lib >= 0 &&
                n.kind == N_BINARY &&
                n.left >= 0 &&
                p.nodes[n.left].kind == N_CALL &&
                perf_number(p, n.right, 0) &&
                (n.integer == T_EQ || n.integer == T_NEQ) {
                let name = perf_std(p, lib, n.left);
                possible = name == "find" || name == "position";
            } else if n.kind == N_CALL &&
                n.first >= 0 &&
                p.nodes[n.first].kind == N_CALL {
                let name = perf_std(p, lib, id);
                possible = name == "trim" || name == "trim_start" || name == "trim_end";
            } else if n.kind == N_BINARY &&
                n.token >= 0 &&
                !p.sources[p.tokens[n.token].source].library &&
                perf_word_candidate(p, n) {
                possible = true;
            } else if (perf_right_candidate(p, n) || perf_shift_candidate(p, n)) &&
                n.token >= 0 &&
                !p.sources[p.tokens[n.token].source].library {
                possible = true;
            } else if n.kind == N_VARIABLE && perf_reserved_loop(p, n) {
                // A direct [..N] reservation can justify a bulk push
                // without an earlier resize, clear or pop in the program.
                possible = true;
            } else if n.kind == N_VARIABLE && lib >= 0 && perf_fixed_trip(p, n.next) {
                possible = true;
            } else if n.kind == N_VARIABLE &&
                n.right >= 0 &&
                (p.nodes[n.right].kind == N_BINARY ||
                    n.next >= 0 &&
                    (p.nodes[n.next].kind == N_VARIABLE ||
                        p.nodes[n.next].kind == N_CALL &&
                        p.nodes[n.next].next >= 0 ||
                        perf_plain_store(p, n.next))) {
                let q = perf_plain_let(p, n);
                if q.call >= 0 {
                    let name = perf_std(p, lib, q.call);
                    possible = perf_query_name(name) &&
                        (q.test == 0 || name == "position" || name == "find");
                }
            }
        }
        if advice &&
            n.kind == N_NAME &&
            n.symbol >= 0 &&
            (n.flags & F_CHECKED) != 0 &&
            uses[n.symbol] < 4 {
            uses[n.symbol]++;
        }
        if n.kind == N_FUNCTION &&
            (n.flags & (F_THREAD | F_REACHABLE)) == (F_THREAD | F_REACHABLE) {
            single_thread = false;
        }
        if n.token >= 0 &&
            (n.flags & F_CHECKED) != 0 &&
            (n.kind == N_VARIABLE ||
                n.kind == N_CALL ||
                n.kind == N_FOR ||
                n.kind == N_WHILE ||
                n.kind == N_BINARY ||
                n.kind == N_INDEX ||
                n.kind == N_ASSIGN ||
                n.kind == N_IF) {
            if seen[n.token] < 2 {
                seen[n.token]++;
            }
        }
    }
    if !possible || !advice && !single_thread { return; }
    var walked: bool[>..] = [];
    walked.resize(p.nodes.len, false);
    // Use goosew's serial table layout from check_program_types.
    var tables = CheckTables {};
    var records = CheckReplay {};
    var c = Checker {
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
    var work: PerfStep[>..] = [];
    var past: PerfQuery[>..] = [];
    // A checked callee can be reached only from a folded-out branch.
    // Start at the same program roots as goosew and discover direct calls
    // while walking live expression positions. A check-only module can
    // have no main. In that case keep the checker's reachable declarations.
    var pending: i64[>..] = [];
    for &sym, sid in p.symbols {
        if (sym.flags & S_FUNCTION) == 0 || sym.node < 0 { continue; }
        let f = p.nodes[sym.node];
        if f.kind == N_FUNCTION &&
            f.symbol == sid &&
            (p.entry < 0 ||
                sym.node == p.entry ||
                (f.flags & (F_EXPORT | F_THREAD)) != 0) {
            pending.push(sym.node);
        }
    }
    while pending.len > 0 {
        let owner = pending.pop();
        let f = p.nodes[owner];
        if walked[owner] ||
            f.right < 0 ||
            (f.kind != N_FUNCTION &&
                f.kind != N_FUNCTION_VALUE) ||
            (f.flags & (F_CHECKED | F_REACHABLE)) != (F_CHECKED | F_REACHABLE) {
            continue;
        }
        walked[owner] = true;
        let origin = node_origin(p, owner);
        let report = f.kind == N_FUNCTION &&
            !library_node(p, owner) &&
            (f.flags & (F_CORO | F_GENERIC | F_TRUSTED | F_CHECKFREE | F_SYNTHETIC)) == 0 &&
            (origin < 0 ||
                p.nodes[origin].third < 0);
        work.push(PerfStep {
            id: f.right,
            parent: owner,
            repeated: false
        });
        while work.len > 0 {
            let step = work.pop();
            let id = step.id;
            let n = p.nodes[id];
            if walked[id] { continue; }
            if perf_container(n, p.nodes[step.parent].kind) {
                walked[id] = true;
                perf_children(
                    p,
                    c,
                    step,
                    work,
                    2
                );
                continue;
            }
            if n.token < 0 ||
                n.scope < 0 ||
                n.scope >= scopes.functions.len ||
                scopes.functions[n.scope] != owner ||
                (n.flags & (F_CHECKED | F_SYNTHETIC | F_LINEAR_MOVE | F_DISPATCH)) != F_CHECKED {
                continue;
            }
            walked[id] = true;
            if n.kind != N_VARIABLE &&
                n.kind != N_RETURN &&
                (n.flags & F_REACHABLE) == 0 { continue; }
            if n.kind == N_VARIABLE && (n.flags & F_CONST) != 0 { continue; }
            var visits = 2;
            if n.kind == N_FOR {
                visits = perf_trips(p, c, n.left);
            }
            if n.kind == N_WHILE && perf_truth(p, c, n.left) == 0 {
                visits = 0;
            }
            if n.kind == N_CALL && n.symbol >= 0 {
                let callee = p.symbols[n.symbol];
                if (callee.flags & (S_FUNCTION | S_BUILTIN | S_EXTERN)) == S_FUNCTION &&
                    callee.node >= 0 {
                    if !walked[callee.node] { pending.push(callee.node); }
                }
            }
            let begin = rows.len;
            if report &&
                single_thread &&
                lib >= 0 &&
                n.kind == N_BLOCK &&
                n.first >= 0 {
                perf_bindings(
                    p,
                    scopes,
                    lib,
                    owner,
                    n,
                    c,
                    seen,
                    past,
                    rows
                );
            }
            if report &&
                single_thread &&
                p.nodes[step.parent].kind == N_BLOCK &&
                (n.kind == N_VARIABLE || n.kind == N_ASSIGN || n.kind == N_RETURN) {
                perf_word(
                    p,
                    step,
                    seen,
                    rows
                );
            }
            if report && seen[n.token] == 1 {
                var reduced = false;
                if single_thread && p.nodes[step.parent].kind == N_BLOCK {
                    if n.kind == N_CALL {
                        reduced = perf_shrink(p, perf_after_shift(p, step), seen, rows);
                    }
                    if n.kind == N_FOR && visits > 1 {
                        reduced = perf_bounded(p, step, work, rows) ||
                            perf_counted_pop(p, step, rows) ||
                            perf_shift(
                                p,
                                id,
                                advice,
                                rows
                            );
                    }
                    if n.kind == N_WHILE {
                        reduced = perf_drain(p, step, rows) || perf_shift_right(p, c, step, rows);
                    }
                }
                if !reduced &&
                    (n.kind == N_IF || n.kind == N_WHILE) &&
                    single_thread &&
                    lib >= 0 &&
                    dict >= 0 {
                    reduced = perf_remove_once(
                        p,
                        scopes,
                        lib,
                        dict,
                        step,
                        rows
                    );
                }
                if advice &&
                    !reduced &&
                    lib >= 0 &&
                    dict >= 0 &&
                    single_thread &&
                    (n.kind == N_IF ||
                        n.kind == N_VARIABLE) {
                    perf_dictionary(
                        p,
                        scopes,
                        c,
                        lib,
                        dict,
                        id,
                        rows
                    );
                }
                if advice && n.kind == N_CALL {
                    if single_thread && p.nodes[step.parent].kind == N_BLOCK {
                        if !reduced {
                            perf_resize(p, id, rows);
                        }
                        if n.next >= 0 {
                            perf_tail_copy(
                                p,
                                c,
                                lib,
                                step,
                                rows
                            );
                        }
                        perf_pass(
                            p,
                            c,
                            lib,
                            step,
                            rows
                        );
                    }
                    if step.repeated {
                        perf_front(
                            p,
                            lib,
                            id,
                            rows
                        );
                    }
                    if p.nodes[step.parent].kind == N_BLOCK && n.next >= 0 {
                        perf_batch(p, step, rows);
                        perf_overwrite(p, step, rows);
                    }
                }
                if n.kind == N_VARIABLE && single_thread {
                    if n.next >= 0 &&
                        p.nodes[n.next].token >= 0 &&
                        seen[p.nodes[n.next].token] == 1 {
                        if advice && p.nodes[step.parent].kind == N_BLOCK {
                            perf_saved(
                                p,
                                lib,
                                n,
                                uses,
                                rows
                            );
                        }
                    }
                    if advice || (lib >= 0 && perf_fixed_trip(p, n.next)) {
                        perf_accumulate(
                            p,
                            scopes,
                            lib,
                            owner,
                            n,
                            seen,
                            advice,
                            rows
                        );
                    }
                } else if advice &&
                    !reduced &&
                    visits > 1 &&
                    (n.kind == N_FOR ||
                        n.kind == N_WHILE) {
                    let before = rows.len;
                    perf_loop(
                        p,
                        c,
                        id,
                        rows
                    );
                    perf_loop_evidence(
                        p,
                        id,
                        before,
                        rows
                    );
                } else if n.kind == N_CALL {
                    if single_thread {
                        perf_trim(
                            p,
                            scopes,
                            lib,
                            id,
                            rows
                        );
                    }
                    if advice {
                        perf_material(
                            p,
                            lib,
                            step,
                            rows
                        );
                    }
                } else if lib >= 0 && n.kind == N_BINARY && (advice || single_thread) {
                    perf_prefix(
                        p,
                        scopes,
                        lib,
                        owner,
                        step,
                        seen,
                        single_thread,
                        advice,
                        rows
                    );
                }
            }
            for at in begin..rows.len { rows[at].site = id; }
            perf_children(
                p,
                c,
                step,
                work,
                visits
            );
        }
    }
    if advice {
        perf_bounds_and_layout(p, c, scopes, walked, rows);
        perf_scratch_and_stdlib(p, c, scopes, walked, rows);
        perf_control_costs(p, c, scopes, walked, rows);
    }
    perf_guard_edits(p, rows);
    perf_screen(p, scopes, walked, dict, single_thread, rows, explain);
}
