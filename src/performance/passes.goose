// Costs in the pinned mutating algorithms. Keep all of these conditional.
// Even writing the same bytes can be observable through aliased memory.
import performance.evidence;
import performance.flow;
import performance.materials;

// A trailing comparator is erased from the checked call. Check the
// declaration's generic list and the resolved call in the default wrapper.
fn perf_default_order(
    p: const Program&,
    lib: i64,
    id: i64,
    name: const u8[:]
) -> bool {
    if name != "sort" && name != "stable_sort" && name != "make_heap" { return false; }
    let callee = p.symbols[p.nodes[id].symbol].node;
    let origin = node_origin(p, callee);
    if origin < 0 ||
        p.nodes[origin].third < 0 ||
        p.nodes[p.nodes[origin].third].next >= 0 { return false; }
    let inner = perf_tail(p, callee);
    return perf_std(p, lib, inner) == name &&
        p.nodes[inner].symbol != p.nodes[id].symbol;
}

fn perf_tail(p: const Program&, callee: i64) -> i64 {
    if callee < 0 || p.nodes[callee].right < 0 { return -1; }
    let first = p.nodes[p.nodes[callee].right].first;
    if first < 0 ||
        p.nodes[first].kind != N_RETURN ||
        p.nodes[first].next >= 0 ||
        p.nodes[first].symbol != p.nodes[callee].symbol { return -1; }
    return p.nodes[first].first;
}

fn perf_push_n(
    p: Program&,
    checker: Checker&,
    id: i64,
    dst: i64,
    rows: LintRow[>..]&
) {
    let v = perf_second(p, id);
    if !perf_scalar(p, v) { return; }
    let count = p.nodes[v].next;
    let ty = perf_receiver(p, dst);
    if !perf_grow(p, ty) ||
        p.types[ty].element != p.nodes[v].type_id ||
        !perf_scalar(p, count) ||
        perf_trips(p, checker, count) < 2 { return; }
    let loop_node = perf_tail(p, p.symbols[p.nodes[id].symbol].node);
    if loop_node < 0 ||
        p.nodes[loop_node].kind != N_FOR ||
        p.nodes[loop_node].right < 0 ||
        !perf_builtin(p, p.nodes[p.nodes[loop_node].right].first, 24) { return; }
    perf_note(
        p,
        rows,
        p.nodes[id].token,
        "bulk-push",
        "This push_n specialization loops over builtin push with one length update per element. Consider resize to the checked final length for nonnegative counts if capacity and failure order permit."
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[count].token,
        fact: "count passed to the push loop",
        receiver: dst,
        input: v,
        iterations: perf_iterations(p, count),
        element_bytes: p.types[p.types[ty].element].size
    };
}

fn perf_pass(
    p: Program&,
    checker: Checker&,
    lib: i64,
    step: PerfStep,
    rows: LintRow[>..]&
) {
    let id = step.id;
    let n = p.nodes[id];
    let name = perf_std(p, lib, id);
    if name.len == 0 { return; }
    let dst = perf_borrowed_place(p, id);
    if !perf_place(p, dst) { return; }
    if name == "push_n" {
        perf_push_n(
            p,
            checker,
            id,
            dst,
            rows
        );
        return;
    }
    let prev = step.previous;
    if prev < 0 ||
        !perf_call(p, prev) ||
        p.nodes[prev].symbol != n.symbol ||
        !perf_same_place(p, dst, perf_borrowed_place(p, prev)) { return; }
    let ty = perf_receiver(p, dst);
    if ty < 0 { return; }
    let t = p.types[ty];
    if (t.kind != TY_ARRAY &&
        t.kind != TY_SLICE) ||
        t.storage != 0 ||
        t.holds_linear ||
        t.element < TYPE_I8 ||
        t.element > TYPE_U64 ||
        t.kind == TY_ARRAY &&
        t.array_kind == A_FIXED &&
        t.count < 2 { return; }
    let mark = rows.len;
    if name == "reverse" {
        // Each pair cancels. Do not propose two overlapping pairs in a triple.
        if n.next >= 0 &&
            perf_call(p, n.next) &&
            p.nodes[n.next].symbol == n.symbol &&
            perf_same_place(p, dst, perf_borrowed_place(p, n.next)) { return; }
        perf_note(
            p,
            rows,
            n.token,
            "double-reverse",
            "Two consecutive reverse calls swap the same integer sequence twice. Consider removing this pair if the writes and their failures are unobservable."
        );
    } else if name == "to_lower" || name == "to_upper" {
        perf_note(
            p,
            rows,
            n.token,
            "repeat-case",
            "The same ASCII case conversion scans this byte sequence twice in succession. Consider keeping one pass if repeated writes are unobservable."
        );
    } else if name == "dedup" && perf_grow(p, ty) {
        perf_note(
            p,
            rows,
            n.token,
            "repeat-dedup",
            "The second dedup scans the same integer array for consecutive duplicates immediately after compaction. Consider keeping the first pass if intermediate writes are unobserved."
        );
    } else if name == "fill" &&
        perf_scalar(p, perf_second(p, id)) &&
        perf_scalar(
            p,
            perf_second(p, prev)
        ) {
        perf_note(
            p,
            rows,
            p.nodes[prev].token,
            "overwritten-fill",
            "A second full fill immediately overwrites this integer sequence with an independent scalar. Consider omitting the first fill if its writes, wiping and failure behavior are immaterial."
        );
    } else if perf_default_order(
        p,
        lib,
        id,
        name
    ) {
        if name == "make_heap" {
            perf_note(
                p,
                rows,
                n.token,
                "repeat-heap",
                "The second make_heap visits the parent nodes of the same integer heap again with the default ordering. Consider one heap construction if the writes are unobserved."
            );
        } else {
            perf_note(
                p,
                rows,
                n.token,
                "repeat-sort",
                "The same default integer sort is called twice. Even sorted input goes through run detection or the short insertion pass. Consider one sort if writes and failures permit."
            );
        }
    }
    if rows.len > mark {
        rows[mark].evidence = PerfEvidence {
            token: if name == "fill" { n.token } else { p.nodes[prev].token },
            fact: if name == "fill" {
                "following fill of the same sequence"
            } else {
                "previous call on the same sequence"
            },
            receiver: dst,
            element_bytes: p.types[t.element].size,
            operations: 2
        };
    }
}

// Check that no other use observes the newly sorted order. A heap only
// guarantees the minimum at index zero, never the maximum at its last slot.
fn perf_extremum(
    p: const Program&,
    lib: i64,
    v: Node,
    uses: i64,
    rows: LintRow[>..]&
) {
    if !perf_builtin(p, v.right, 15) ||
        !perf_grow(p, v.type_id) ||
        !perf_place(p, p.nodes[v.right].first) ||
        uses < 2 ||
        uses > 3 { return; }
    let elem = p.types[v.type_id].element;
    if elem < TYPE_I8 || elem > TYPE_U64 { return; }
    let op = p.nodes[v.next];
    let name = perf_std(p, lib, v.next);
    if op.next < 0 || !perf_default_order(
        p,
        lib,
        v.next,
        name
    ) { return; }
    let dst = perf_borrowed_place(p, v.next);
    if dst < 0 ||
        p.nodes[dst].kind != N_NAME ||
        p.nodes[dst].symbol != v.symbol { return; }
    let read = p.nodes[op.next];
    if read.kind != N_VARIABLE ||
        read.right < 0 ||
        read.first >= 0 ||
        read.left >= 0 ||
        read.type_id != elem ||
        (read.flags & (F_REFERENCE | F_CONST | F_SYNTHETIC)) != 0 { return; }
    let index = p.nodes[read.right];
    if index.kind != N_INDEX ||
        index.right < 0 ||
        (index.flags & (F_FROM_END | F_DISPATCH | F_REFERENCE_CONTEXT | F_SYNTHETIC | F_REACHABLE | F_CHECKED)) != (F_REACHABLE | F_CHECKED) ||
        !perf_same_place(p, index.left, dst) { return; }
    let pos = p.nodes[index.right];
    let mark = rows.len;
    if uses == 2 && pos.kind == N_INTEGER && pos.integer == 0 {
        if name == "make_heap" {
            perf_note(
                p,
                rows,
                op.token,
                "heap-extremum",
                "A fresh integer copy is heapified just to read the root. Consider min on the original if empty-input traps and allocation failure behavior permit."
            );
        } else {
            perf_note(
                p,
                rows,
                op.token,
                "sort-extremum",
                "A fresh integer copy is sorted just to read element zero. Consider min on the original if empty-input traps and allocation failure behavior permit."
            );
        }
    } else if name != "make_heap" &&
        uses == 3 &&
        pos.kind == N_BINARY &&
        pos.integer == T_MINUS &&
        perf_builtin(p, pos.left, 21) &&
        perf_same_place(
            p,
            p.nodes[pos.left].first,
            dst
        ) &&
        pos.right >= 0 &&
        p.nodes[pos.right].kind == N_INTEGER &&
        p.nodes[pos.right].integer == 1 {
        perf_note(
            p,
            rows,
            op.token,
            "sort-extremum",
            "A fresh integer copy is sorted just to read the last element. Consider max on the original if empty-input traps and allocation failure behavior permit."
        );
    }
    if rows.len > mark {
        rows[mark].evidence = PerfEvidence {
            token: pos.token,
            fact: if uses == 2 { "read of the first slot" } else { "read of the last slot" },
            receiver: dst,
            input: p.nodes[v.right].first,
            element_bytes: p.types[elem].size
        };
    }
}

// Forward one immutable, inferred temporary to its sole checked use, in
// the very next statement. Do not look through expressions with other work.
fn perf_saved(
    p: const Program&,
    lib: i64,
    v: Node,
    uses: const u8[:],
    rows: LintRow[>..]&
) {
    if v.symbol < 0 ||
        v.next < 0 ||
        v.left >= 0 ||
        v.first >= 0 ||
        !perf_call(p, v.right) ||
        v.type_id != p.nodes[v.right].type_id ||
        (v.flags & (F_REFERENCE | F_CONST | F_REUSABLE | F_SYNTHETIC | F_MULTI)) != 0 {
        return;
    }
    let count = uses[v.symbol];
    if p.symbols[v.symbol].flags == S_MUTABLE {
        perf_extremum(
            p,
            lib,
            v,
            count,
            rows
        );
        return;
    }
    if count != 1 || p.symbols[v.symbol].flags != 0 { return; }
    var parent = v.next;
    let after = p.nodes[parent];
    if after.kind == N_VARIABLE &&
        after.first < 0 &&
        (after.flags & (F_CONST | F_SYNTHETIC | F_REFERENCE)) == 0 {
        parent = after.right;
    } else if after.kind == N_RETURN &&
        after.first >= 0 &&
        p.nodes[after.first].next < 0 {
        parent = after.first;
    }
    if parent < 0 { return; }
    let use = p.nodes[parent];
    if (use.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_LINEAR_MOVE | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) {
        return;
    }
    var arg = -1;
    if use.kind == N_FOR || use.kind == N_INDEX {
        arg = use.left;
    } else if perf_call(p, parent) {
        if perf_builtin(p, parent, 25) {
            if !perf_place(p, use.first) { return; }
            arg = perf_second(p, parent);
        } else if perf_builtin(p, parent, 21) ||
            perf_std(p, lib, parent) == "sum" ||
            perf_std(p, lib, parent) == "position" ||
            perf_std(p, lib, parent) == "contains" {
            arg = use.first;
        }
    }
    if arg < 0 ||
        p.nodes[arg].kind != N_NAME ||
        p.nodes[arg].symbol != v.symbol { return; }
    perf_material(
        p,
        lib,
        PerfStep {
            id: arg,
            parent: parent,
            repeated: false
        },
        rows,
        v.right
    );
}
