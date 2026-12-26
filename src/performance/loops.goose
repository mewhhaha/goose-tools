// Costs the pinned backend retains. Indexed store loops alone are
// deliberately absent. cg_bulk_loop can use memory.copy or memory.fill.
import performance.flow;

fn perf_front(
    p: const Program&,
    lib: i64,
    id: i64,
    rows: LintRow[>..]&
) {
    let name = perf_std(p, lib, id);
    if name != "remove_at" && name != "insert_at" { return; }
    let call = p.nodes[id];
    let index = perf_second(p, id);
    if index < 0 ||
        p.nodes[index].kind != N_INTEGER ||
        p.nodes[index].integer != 0 { return; }
    if name == "remove_at" {
        perf_note(
            p,
            rows,
            call.token,
            "front-removal",
            "In this loop remove_at at zero shifts the remaining suffix. Consider a head cursor or queue if intermediate states are unobserved."
        );
    } else {
        perf_note(
            p,
            rows,
            call.token,
            "front-insertion",
            "In this loop insert_at at zero shifts the existing elements. Consider batching in reverse order if intermediate states and failure order permit."
        );
    }
}

fn perf_indexed_push(
    p: const Program&,
    loop_id: i64,
    push: i64
) -> bool {
    let n = p.nodes[loop_id];
    let dst = p.nodes[push].first;
    let x = p.nodes[p.nodes[dst].next];
    if x.kind != N_INDEX ||
        x.right < 0 ||
        (x.flags & (F_FROM_END | F_DISPATCH)) != 0 ||
        !perf_place(p, x.left) || perf_same_place(p, dst, x.left) || !perf_raw_sequence(
            p,
            x.left,
            x.type_id
        ) { return false; }
    let i = p.nodes[x.right];
    if i.kind != N_NAME ||
        i.symbol < 0 ||
        i.symbol != p.nodes[n.first].symbol { return false; }
    let seq = p.nodes[n.left];
    if seq.type_id < 0 || p.types[seq.type_id].kind != TY_INT { return false; }
    if seq.kind == N_RANGE &&
        ((seq.flags & F_INCLUSIVE) != 0 ||
                seq.left < 0 ||
                (!perf_scalar(p, seq.left) && !perf_place(p, seq.left))) {
        return false;
    }
    let end = if seq.kind == N_RANGE { seq.right } else { n.left };
    if perf_builtin(p, end, 21) {
        return perf_same_place(p, p.nodes[end].first, x.left);
    }
    return perf_scalar(p, end) || perf_place(p, end);
}

fn perf_loop(
    p: const Program&,
    lib: i64,
    loop_id: i64,
    rows: LintRow[>..]&
) {
    let n = p.nodes[loop_id];
    if n.right < 0 || n.left < 0 { return; }
    let seq = p.nodes[n.left];
    if n.kind == N_FOR {
        let name = perf_std(p, lib, n.left);
        if name == "split" {
            perf_note(
                p,
                rows,
                seq.token,
                "split-iteration",
                "split builds the entire array of views before iteration. Consider each_split if the body cannot change input, separator or control flow."
            );
        } else if name == "words" {
            perf_note(
                p,
                rows,
                seq.token,
                "word-iteration",
                "words stores all word views before iteration. Consider each_word if input stays stable and control flow permits streaming."
            );
        }
    }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        body.right >= 0 ||
        p.nodes[body.first].next >= 0 ||
        (body.flags & F_DIVERGES) != 0 { return; }
    let call = p.nodes[body.first];
    if !perf_builtin(p, body.first, 24) && !perf_builtin(p, body.first, 26) { return; }
    let dst = p.nodes[call.first];
    let ty = perf_receiver(p, call.first);
    if !perf_grow(p, ty) || !perf_place(p, call.first) { return; }
    if perf_builtin(p, body.first, 26) {
        if n.kind == N_FOR &&
            seq.type_id >= 0 &&
            p.types[seq.type_id].kind == TY_INT {
            perf_note(
                p,
                rows,
                call.token,
                "pop-loop",
                "Each discarded pop checks for emptiness and updates length. Consider pop_n only for a valid nonnegative count with no observable partial removals."
            );
        } else if n.kind == N_WHILE &&
            seq.kind == N_BINARY &&
            seq.integer == T_GT &&
            perf_builtin(p, seq.left, 21) &&
            perf_same_place(p, call.first, p.nodes[seq.left].first) &&
            seq.right >= 0 &&
            p.nodes[seq.right].kind == N_INTEGER &&
            p.nodes[seq.right].integer == 0 {
            perf_note(
                p,
                rows,
                call.token,
                "drain-loop",
                "The loop tests length and discards one pop until empty. Consider clear if capacity, live views and removal semantics permit."
            );
        }
        return;
    }
    if n.kind != N_FOR ||
        n.first < 0 ||
        dst.next < 0 ||
        seq.type_id < 0 ||
        (n.flags & F_REFERENCE) != 0 { return; }
    let x = p.nodes[dst.next];
    if x.type_id != p.types[ty].element || x.next >= 0 { return; }
    if perf_raw_sequence(p, n.left, x.type_id) &&
        x.kind == N_NAME &&
        x.symbol >= 0 &&
        p.nodes[n.first].symbol == x.symbol &&
        perf_place(p, n.left) && !perf_same_place(p, n.left, call.first) {
        perf_note(
            p,
            rows,
            call.token,
            "push-loop",
            "The sole loop operation pushes each unchanged scalar with a length update per element. Consider append after checking overlap, capacity visibility and failure order."
        );
    } else if perf_indexed_push(p, loop_id, body.first) {
        perf_note(
            p,
            rows,
            call.token,
            "indexed-append",
            "The sole operation pushes consecutive indexed elements with one length update per element. Consider append of the corresponding slice if bounds, overlap, empty ranges and failure order permit."
        );
    } else if p.types[seq.type_id].kind == TY_INT && perf_scalar(p, dst.next) {
        perf_note(
            p,
            rows,
            call.token,
            "fill-loop",
            "The loop pushes one invariant scalar with a length update per iteration. Consider resize with fill after checking the trip count, new length overflow and growth semantics."
        );
    }
}
