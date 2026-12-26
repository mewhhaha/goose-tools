// Match a temporary to its immediate consumer. No intervening assignment,
// assumption about a saved value, or cross-function ownership inference.
import performance.flow;
import performance.predicates;

// A known empty input cannot enter the element loop. split is
// different, since it always emits at least one field.
fn perf_empty_input(p: const Program&, id: i64) -> bool {
    if id < 0 { return false; }
    let v = p.nodes[id];
    if v.kind == N_STRING && v.token >= 0 && token_text(p, v.token).len == 2 {
        return true;
    }
    if v.kind == N_ARRAY && v.first < 0 && v.right < 0 { return true; }
    if v.type_id < 0 { return false; }
    let t = p.types[v.type_id];
    return t.kind == TY_ARRAY && t.array_kind == A_FIXED && t.count == 0;
}

fn perf_producer(
    p: const Program&,
    lib: i64,
    id: i64
) -> const u8[:] {
    if !perf_call(p, id) { return ""; }
    let n = p.nodes[id];
    let name = perf_std(p, lib, id);
    if (name == "words" ||
        name == "filter" ||
        name == "map" ||
        name == "count") &&
        perf_empty_input(p, n.first) { return ""; }
    if name == "split" || name == "words" || name == "count" { return name; }
    if !perf_grow(p, n.type_id) { return ""; }
    if name == "map" && perf_map(p, id) { return name; }
    if name == "concat" || name == "filter" && perf_predicate(p, id) { return name; }
    if perf_builtin(p, id, 15) && perf_place(p, n.first) { return "copy"; }
    if perf_builtin(p, id, 1) &&
        p.nodes[n.first].next < 0 &&
        perf_scalar(p, n.first) {
        return "str";
    }
    return "";
}

fn perf_length(
    p: const Program&,
    name: const u8[:],
    at: i64,
    rows: LintRow[>..]&
) {
    if name == "map" {
        perf_note(
            p,
            rows,
            at,
            "map-length",
            "map builds one result per input just to read the length. The checked transform is a direct scalar read, comparison or bit operation. Consider the input length if allocation failures are immaterial."
        );
        return;
    }
    if name == "split" {
        perf_note(
            p,
            rows,
            at,
            "split-count",
            "split builds a growable array of views just to read its length. Consider counting with each_split, including empty fields."
        );
    } else if name == "words" {
        perf_note(
            p,
            rows,
            at,
            "word-count",
            "words builds a growable array of views just to read its length. Consider counting with each_word."
        );
    } else if name == "concat" {
        perf_note(
            p,
            rows,
            at,
            "concat-length",
            "concat appends both inputs to a temporary array before len. Consider checked length addition if evaluation order, size limits and allocation failures permit."
        );
    } else if name == "copy" {
        perf_note(
            p,
            rows,
            at,
            "copy-length",
            "copy constructs a separate growable array before len. Consider reading the original length if the copy and its possible failures are unnecessary."
        );
    } else if name == "filter" {
        perf_note(
            p,
            rows,
            at,
            "filter-count",
            "filter collects matching scalars in a growable array only to count them. Consider count with the same comparison if allocation failures are immaterial."
        );
    }
}

fn perf_iteration(
    p: const Program&,
    name: const u8[:],
    at: i64,
    rows: LintRow[>..]&
) {
    if name == "map" {
        perf_note(
            p,
            rows,
            at,
            "map-iteration",
            "map builds every transformed scalar before iteration. Consider applying the transform in the loop if the input stays stable and failure order permits."
        );
        return;
    }
    if name == "split" {
        perf_note(
            p,
            rows,
            at,
            "split-iteration",
            "split builds the entire array of views before iteration. Consider each_split if the body cannot change input, separator or control flow."
        );
    } else if name == "words" {
        perf_note(
            p,
            rows,
            at,
            "word-iteration",
            "words stores all word views before iteration. Consider each_word if input stays stable and control flow permits streaming."
        );
    } else if name == "copy" {
        perf_note(
            p,
            rows,
            at,
            "copy-iteration",
            "copy constructs a separate array before value iteration. Consider iterating the original only if the body needs no snapshot and iteration permits the same borrows."
        );
    } else if name == "filter" {
        perf_note(
            p,
            rows,
            at,
            "filter-iteration",
            "filter collects every match before iteration. Consider a conditional in the loop if the input remains stable and indices, early exits and failure order permit."
        );
    } else if name == "concat" {
        perf_note(
            p,
            rows,
            at,
            "concat-iteration",
            "concat copies both inputs into one array for iteration. Consider consecutive loops if the inputs stay stable and indices, evaluation order and early exits permit."
        );
    }
}

fn perf_index(
    p: const Program&,
    name: const u8[:],
    at: i64,
    read: Node,
    rows: LintRow[>..]&
) {
    if (read.flags & (F_FROM_END | F_REFERENCE_CONTEXT | F_DISPATCH)) != 0 ||
        !perf_scalar(p, read.right) { return; }
    if name == "map" {
        perf_note(
            p,
            rows,
            at,
            "map-index",
            "map transforms the entire input before one scalar read. Consider transforming the selected input element only, preserving index evaluation, bounds and failure behavior."
        );
        return;
    }
    let pos = p.nodes[read.right];
    if name == "copy" {
        perf_note(
            p,
            rows,
            at,
            "copy-index",
            "copy duplicates a growable array before reading one scalar. Consider indexing the original if snapshot, bounds and failure behavior permit."
        );
    } else if name == "concat" {
        perf_note(
            p,
            rows,
            at,
            "concat-index",
            "concat copies both sequences to read one scalar. Consider selecting the input by length, preserving bounds traps, evaluation order and index arithmetic."
        );
    } else if pos.kind == N_INTEGER && pos.integer == 0 {
        if name == "split" {
            perf_note(
                p,
                rows,
                at,
                "split-first",
                "split materializes every field before selecting index zero. Consider the first result of split_once if view lifetimes and allocation failure behavior permit."
            );
        } else if name == "words" {
            perf_note(
                p,
                rows,
                at,
                "word-first",
                "words builds all word views before selecting the first. Consider scanning to the first word boundary with is_space, preserving the empty-input trap and view lifetime."
            );
        } else if name == "filter" {
            perf_note(
                p,
                rows,
                at,
                "filter-first",
                "filter collects every match before reading element zero. Consider a first-match search with the same comparison, preserving the no-match trap and value semantics."
            );
        }
    }
}

fn perf_append(
    p: const Program&,
    name: const u8[:],
    n: Node,
    dst: i64,
    rows: LintRow[>..]&
) {
    if name == "map" && !perf_same_place(p, dst, n.first) {
        perf_note(
            p,
            rows,
            n.token,
            "append-map",
            "map collects transformed scalars in a temporary buffer before append copies it. Consider pushing transformed elements directly if overlap, lifetime and failure order permit."
        );
        return;
    }
    if name == "concat" {
        if perf_same_place(p, dst, n.first) ||
            perf_same_place(
                p,
                dst,
                p.nodes[n.first].next
            ) { return; }
        perf_note(
            p,
            rows,
            n.token,
            "append-concat",
            "concat builds a temporary array that append copies again. Consider two appends only if the destination cannot alias either input and evaluation and failure order permit."
        );
    } else if name == "copy" && !perf_same_place(p, dst, n.first) {
        perf_note(
            p,
            rows,
            n.token,
            "append-copy",
            "copy makes a temporary scalar array that append copies again. Consider appending the original if overlap, source lifetime and failure order permit."
        );
    } else if name == "str" {
        perf_note(
            p,
            rows,
            n.token,
            "append-str",
            "str formats a scalar into a temporary byte buffer before append copies it. Consider format directly into the destination if output and partial failure semantics match."
        );
    } else if name == "filter" && !perf_same_place(p, dst, n.first) {
        perf_note(
            p,
            rows,
            n.token,
            "append-filter",
            "filter collects matching scalars before append copies them again. Consider a conditional push loop only for stable non-overlapping input and compatible failure order."
        );
    }
}

fn perf_render(
    p: const Program&,
    name: const u8[:],
    n: Node,
    parent: i64,
    rows: LintRow[>..]&
) {
    if perf_builtin(p, parent, 0) {
        if name == "str" {
            perf_note(
                p,
                rows,
                n.token,
                "print-str",
                "str builds a temporary byte buffer and print snapshots it. Consider printing the scalar directly after checking rendering, host calls and failure order."
            );
        } else if name == "copy" {
            perf_note(
                p,
                rows,
                n.token,
                "print-copy",
                "copy duplicates the array before direct Wasm print takes its own aggregate snapshot. Consider printing the original if output and failure order match."
            );
        } else if name == "concat" && p.types[n.type_id].element == TYPE_U8 {
            perf_note(
                p,
                rows,
                n.token,
                "print-concat",
                "concat copies both byte inputs into one buffer before print snapshots it. Consider separate arguments if byte output, host calls and evaluation order permit."
            );
        }
    } else if name == "str" &&
        (perf_builtin(p, parent, 2) || perf_builtin(p, parent, 1)) {
        perf_note(
            p,
            rows,
            n.token,
            "nested-format",
            "The inner str formats a scalar into a separate buffer before the outer formatter copies it. Consider passing the scalar directly if rendering and failure order agree."
        );
    }
}

fn perf_read(
    p: const Program&,
    name: const u8[:],
    at: i64,
    callee: const u8[:],
    arg: i64,
    rows: LintRow[>..]&
) {
    if callee == "sum" {
        if name == "map" {
            perf_note(
                p,
                rows,
                at,
                "map-reduction",
                "map builds the entire transformed array before sum. Consider applying the transform in one accumulation loop with identical element type, overflow and addition order."
            );
            return;
        }
        if name == "filter" {
            perf_note(
                p,
                rows,
                at,
                "filter-reduction",
                "filter collects matching scalars before sum reads them. Consider one conditional accumulator with the same comparison, preserving type, overflow and addition order."
            );
        }
        if name == "copy" {
            perf_note(
                p,
                rows,
                at,
                "copy-reduction",
                "copy duplicates the scalar array before sum reads it. Consider summing the original if snapshot and allocation failures are immaterial."
            );
        } else if name == "concat" {
            perf_note(
                p,
                rows,
                at,
                "concat-reduction",
                "concat copies both inputs before sum. Consider one accumulator over both inputs in order, preserving element type, overflow, evaluation order and floating-point rounding."
            );
        }
    } else if (callee == "position" || callee == "contains") &&
        perf_scalar(p, arg) {
        if name == "map" {
            perf_note(
                p,
                rows,
                at,
                "map-search",
                "map transforms every input before a scalar search. Consider find_index or any with the same transform and comparison if stopping early and skipping allocation are acceptable."
            );
            return;
        }
        if name == "copy" {
            perf_note(
                p,
                rows,
                at,
                "copy-search",
                "copy duplicates the full scalar array for a read-only element search. Consider searching the original if snapshot and allocation failures are immaterial."
            );
        } else if name == "concat" {
            perf_note(
                p,
                rows,
                at,
                "concat-search",
                "concat copies both sequences before an element search. Consider searching them in order if inputs are stable, preserving evaluation, missing results and offset arithmetic."
            );
        }
    }
}

fn perf_material(
    p: const Program&,
    lib: i64,
    step: PerfStep,
    rows: LintRow[>..]&,
    saved: i64 = -1
) {
    if saved < 0 {
        perf_slice_length(p, step.id, rows);
    }
    let producer = if saved < 0 { step.id } else { saved };
    let name = perf_producer(p, lib, producer);
    if name.len == 0 { return; }
    let n = p.nodes[producer];
    let parent = p.nodes[step.parent];
    let mark = rows.len;
    if name == "count" {
        perf_count_test(
            p,
            step.id,
            parent,
            rows
        );
    } else if parent.kind == N_FOR &&
        parent.left == step.id &&
        (parent.flags & F_REFERENCE) == 0 {
        var budget = 96;
        if !perf_read_loop(p, parent.right, budget) { return; }
        perf_iteration(
            p,
            name,
            n.token,
            rows
        );
    } else if parent.kind == N_INDEX && parent.left == step.id {
        perf_index(
            p,
            name,
            n.token,
            parent,
            rows
        );
    } else if parent.kind == N_CALL && perf_call(p, step.parent) {
        let callee = perf_std(p, lib, step.parent);
        if perf_builtin(p, step.parent, 21) {
            if perf_length_test(
                p,
                step,
                name,
                n,
                rows
            ) {
                rows[mark].evidence = PerfEvidence {
                    token: p.nodes[p.nodes[step.enclosing].right].token,
                    fact: "test of the result length",
                    input: n.first
                };
                return;
            }
            perf_length(
                p,
                name,
                n.token,
                rows
            );
        } else if perf_builtin(p, step.parent, 25) &&
            perf_second(p, step.parent) == step.id {
            perf_append(
                p,
                name,
                n,
                parent.first,
                rows
            );
        } else if callee == "concat" &&
            name == "concat" &&
            perf_grow(p, parent.type_id) {
            perf_note(
                p,
                rows,
                n.token,
                "nested-concat",
                "The inner concat copies into a temporary that the outer concat copies again. Consider one output builder, preserving input evaluation and failure order."
            );
        } else {
            perf_render(
                p,
                name,
                n,
                step.parent,
                rows
            );
            if parent.first == step.id {
                perf_read(
                    p,
                    name,
                    n.token,
                    callee,
                    p.nodes[step.id].next,
                    rows
                );
            }
        }
    }
    if rows.len == mark { return; }
    // Point to the use, even when it follows the initializer on another
    // line. Do not present just one of concat's operands as the input.
    var e = PerfEvidence {
        token: parent.token,
        fact: "call consuming the temporary",
        input: if name == "concat" { -1 } else { n.first }
    };
    if parent.kind == N_FOR {
        e.fact = "iteration over the result";
    } else if parent.kind == N_INDEX {
        e.fact = "indexed read of the result";
    } else if parent.kind == N_BINARY {
        e.token = p.nodes[parent.right].token;
        e.fact = if perf_builtin(p, parent.right, 21) {
            "count compared with the input length"
        } else { "count compared with zero" };
    } else if perf_builtin(p, step.parent, 21) {
        e.fact = "length of the materialized result";
    } else if perf_builtin(p, step.parent, 25) {
        e.fact = "append of the materialized result";
        e.receiver = parent.first;
    }
    rows[mark].evidence = e;
}

// For a view whose sole consumer is len, the temporary cannot supply
// storage to the caller. Still retain all checks on slice endpoints.
fn perf_slice_length(
    p: const Program&,
    id: i64,
    rows: LintRow[>..]&
) {
    if !perf_builtin(p, id, 21) { return; }
    let view = p.nodes[p.nodes[id].first];
    if view.kind != N_SLICE ||
        !perf_builtin(p, view.left, 15) ||
        (view.flags & (F_FROM_END | F_TO_END)) != 0 {
        return;
    }
    let source = p.nodes[view.left];
    if !perf_grow(p, source.type_id) ||
        !perf_place(p, source.first) ||
        view.right >= 0 &&
        !perf_scalar(p, view.right) ||
        view.third >= 0 &&
        !perf_scalar(
            p,
            view.third
        ) { return; }
    perf_note(
        p,
        rows,
        source.token,
        "copy-slice-length",
        "copy duplicates the entire buffer before reading the length of a view. Consider slicing the original, retaining endpoint evaluation and bounds checks if allocation failures are immaterial."
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: p.nodes[id].token,
        fact: "length of a view backed by the copy",
        input: source.first
    };
}

// Prefer an early-exit opportunity over the general count suggestion.
// Only match a comparison whose left operand is the exact length read.
fn perf_length_test(
    p: const Program&,
    step: PerfStep,
    name: const u8[:],
    n: Node,
    rows: LintRow[>..]&
) -> bool {
    if step.enclosing < 0 { return false; }
    let cmp = p.nodes[step.enclosing];
    if cmp.kind != N_BINARY ||
        cmp.left != step.parent ||
        cmp.right < 0 ||
        (cmp.flags & (F_SYNTHETIC | F_DISPATCH)) != 0 { return false; }
    let op = cmp.integer;
    if name == "filter" &&
        (op == T_EQ ||
            op == T_NEQ) &&
        perf_builtin(p, cmp.right, 21) &&
        perf_same_place(p, n.first, p.nodes[cmp.right].first) {
        perf_note(
            p,
            rows,
            n.token,
            "filter-all",
            "filter builds all matches to compare their count with the original length. Consider all with the same comparison and polarity, preserving input stability and failure behavior."
        );
        return true;
    }
    if op != T_EQ &&
        op != T_NEQ &&
        op != T_GT &&
        op != T_LTEQ { return false; }
    if name == "split" &&
        perf_number(p, cmp.right, 1) &&
        p.nodes[n.first].next >= 0 &&
        p.nodes[p.nodes[n.first].next].type_id == TYPE_U8 &&
        perf_scalar(p, p.nodes[n.first].next) {
        perf_note(
            p,
            rows,
            n.token,
            "split-existence",
            "The byte split builds every field just to test for more than one field. Consider contains on the separator, negated for == or <=, if early exit and failures permit."
        );
        return true;
    }
    if !perf_number(p, cmp.right, 0) { return false; }
    if name == "filter" {
        perf_note(
            p,
            rows,
            n.token,
            "filter-existence",
            "filter builds every match for a zero-length test. Consider any with the same comparison, negated for == or <=, if early exit and allocation failures permit."
        );
        return true;
    }
    if name == "words" {
        perf_note(
            p,
            rows,
            n.token,
            "word-existence",
            "words builds all word views for a zero-length test. Consider searching for a byte outside is_space, negating the result for == or <=, if early exit and failures permit."
        );
        return true;
    }
    return false;
}
