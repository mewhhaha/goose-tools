import performance.loops;
import performance.builders;
import performance.materials;
import performance.dictionaries;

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
    var single_thread = !p.has_unsafe_ref_cast;
    for n in p.nodes {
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
    for sym, sid in p.symbols {
        let owner = sym.node;
        if (sym.flags & S_FUNCTION) == 0 || owner < 0 { continue; }
        let f = p.nodes[owner];
        if f.symbol != sid ||
            f.kind != N_FUNCTION ||
            f.right < 0 ||
            library_node(p, owner) ||
            (f.flags & (F_CHECKED | F_REACHABLE | F_CORO | F_GENERIC | F_TRUSTED | F_CHECKFREE | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) {
            continue;
        }
        let origin = node_origin(p, owner);
        if origin >= 0 && p.nodes[origin].third >= 0 { continue; }
        work.push(PerfStep {
            id: f.right,
            parent: owner,
            repeated: false
        });
        while work.len > 0 {
            let step = work.pop();
            let id = step.id;
            let n = p.nodes[id];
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
            if seen[n.token] == 1 {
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
