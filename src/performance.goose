import performance.loops;
import performance.builders;
import performance.materials;
import performance.dictionaries;
import performance.passes;
import performance.queries;

fn perf_trim(
    p: const Program&,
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
        p.symbols[src.symbol].flags != S_PARAMETER { return; }
    perf_note(
        p,
        rows,
        n.token,
        "repeat-trim",
        "The inner byte trim already covers this boundary. The outer trim repeats the boundary test. Keep the inner call alone.",
        false
    );
}

// A checked node may appear under a compile-time branch, a zero-trip
// loop, or in a specialization sharing tokens with other instantiations.
// Follow child roles, not arbitrary graph edges (especially not 'next'
// on an expression). A bit per node also bounds reuse of shared subtrees.
fn performance_checks(
    p: Program&,
    scopes: const Scopes&,
    advice: bool,
    rows: LintRow[>..]&
) {
    var lib = -1;
    var dict = -1;
    for s, i in p.sources {
        if s.library && s.text_len > 0 && source_text(p, i) == PERF_STD {
            lib = i;
        }
        if s.library && s.text_len > 0 && source_text(p, i) == PERF_DICTIONARY {
            dict = i;
        }
    }
    var seen: u8[>..] = [];
    seen.resize(p.tokens.len, 0);
    var walked: bool[>..] = [];
    walked.resize(p.nodes.len, false);
    // Saturate at four. Include reads outside our flow walk, even in
    // potentially dead arms. Missing an optimization is safer than silently
    // treating a second observation of an array as a single-use value.
    var uses: u8[>..] = [];
    if advice {
        uses.resize(p.symbols.len, 0);
    }
    var single_thread = !p.has_unsafe_ref_cast;
    for n in p.nodes {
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
                    n.kind == N_IF) {
            if seen[n.token] < 2 {
                seen[n.token]++;
            }
        }
    }
    var c = Checker {};
    var work: PerfStep[>..] = [];
    // A checked callee can be reached only from a folded-out branch.
    // Start at the same program roots as goosew and discover direct calls
    // while walking live expression positions. A check-only module can
    // have no main. In that case keep the checker's reachable declarations.
    var pending: i64[>..] = [];
    for sym, sid in p.symbols {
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
        let report = f.kind == N_FUNCTION && !library_node(p, owner) &&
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
            // The checker assigns scopes to each binding of a tuple, not
            // necessarily to the container. Record fields and deferred
            // blocks have the same distinction. Only descend from verified
            // parent positions. Each operand still needs its own live scope.
            if !walked[id] &&
                ((n.kind == N_VARIABLE &&
                        n.first >= 0 &&
                        p.nodes[step.parent].kind == N_BLOCK &&
                        (n.flags & (F_CHECKED | F_CONST | F_SYNTHETIC)) == F_CHECKED) ||
                        (n.kind == N_BINDING &&
                                p.nodes[step.parent].kind == N_RECORD) ||
                        (n.kind == N_DEFER &&
                                p.nodes[step.parent].kind == N_BLOCK) ||
                        (n.kind == N_RESULT &&
                                n.integer == 0 &&
                                (n.flags & (F_SYNTHETIC | F_REACHABLE | F_CHECKED)) == (F_SYNTHETIC | F_REACHABLE | F_CHECKED))) {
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
            if walked[id] ||
                n.token < 0 ||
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
                    callee.node >= 0 &&
                    !walked[callee.node] {
                    pending.push(callee.node);
                }
            }
            if report && seen[n.token] == 1 {
                if advice &&
                    lib >= 0 &&
                    dict >= 0 &&
                    single_thread &&
                    (n.kind == N_IF ||
                            n.kind == N_VARIABLE) {
                    perf_dictionary(
                        p,
                        dict,
                        id,
                        rows
                    );
                }
                if advice && n.kind == N_CALL {
                    if single_thread && p.nodes[step.parent].kind == N_BLOCK {
                        perf_resize(p, id, rows);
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
                        perf_pair(
                            p,
                            scopes,
                            lib,
                            owner,
                            n,
                            rows
                        );
                    }
                    if advice {
                        perf_accumulate(
                            p,
                            scopes,
                            lib,
                            owner,
                            n,
                            rows
                        );
                    }
                } else if advice &&
                    visits > 1 &&
                    (n.kind == N_FOR ||
                            n.kind == N_WHILE) {
                    perf_loop(
                        p,
                        id,
                        rows
                    );
                } else if n.kind == N_CALL {
                    if single_thread {
                        perf_trim(
                            p,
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
                } else if advice && n.kind == N_BINARY {
                    perf_prefix(
                        p,
                        scopes,
                        lib,
                        owner,
                        n,
                        rows
                    );
                }
            }
            perf_children(
                p,
                c,
                step,
                work,
                visits
            );
        }
    }
}
