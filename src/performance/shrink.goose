// Direct Wasm shrink-only edits. Restrict storage to the ordinary
// growable layout with a fixed-width, non-owning scalar element. For a
// well-formed buffer the region cursor is base + len * sizeof(element).
// All three operations rewind that same cursor and publish the new length.
// No capacity change, allocation or element destructor is involved.
import performance.flow;
import performance.cursor;
import performance.reuse;
import performance.buffers;

fn perf_plain_buffer(p: const Program&, receiver: i64) -> bool {
    let ty = perf_receiver(p, receiver);
    return perf_grow(p, ty) &&
        p.types[ty].length_storage < 0 &&
        !p.types[ty].length_explicit &&
        p.types[ty].size == 6 * p.pointer_bytes &&
        perf_place(p, receiver) &&
        perf_same_place(p, receiver, receiver);
}

// The fact is local to the exact receiver. On a conjunction only the
// last test is unconditionally fresh on entry to the true edge. Do not
// carry a fact past an opaque call or from an earlier iteration.
fn perf_at_least(
    p: const Program&,
    id: i64,
    root: i64,
    count: i64,
    truth: bool
) -> bool {
    if id < 0 { return false; }
    var n = p.nodes[id];
    if n.kind == N_BINARY &&
        n.integer == T_ANDAND &&
        truth &&
        n.right >= 0 {
        n = p.nodes[n.right];
    }
    if n.kind != N_BINARY ||
        n.type_id != TYPE_BOOL ||
        (n.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) ||
        !perf_builtin(p, n.left, 21) ||
        p.nodes[n.left].type_id != TYPE_I64 ||
        !perf_same_place(p, root, p.nodes[n.left].first) ||
        n.right < 0 { return false; }
    let v = p.nodes[n.right];
    if v.kind != N_INTEGER || v.type_id != TYPE_I64 || v.integer < 0 { return false; }
    let op = n.integer;
    if truth {
        return op == T_GT &&
            v.integer >= count - 1 ||
            (op == T_GTEQ || op == T_EQ) &&
            v.integer >= count ||
            op == T_NEQ &&
            v.integer == 0 &&
            count == 1;
    }
    return op == T_LTEQ &&
        v.integer >= count - 1 ||
        (op == T_LT || op == T_NEQ) &&
        v.integer >= count ||
        op == T_EQ &&
        v.integer == 0 &&
        count == 1;
}

// If this checked scalar read traps, it stays exactly where it is. If
// control reaches the following shrink, index j was inside this buffer.
// For b[b.len-k] that implies b.len >= k. Only stable index expressions
// qualify. A call in a subscript could invalidate the receiver.
fn perf_read_bound(
    p: const Program&,
    access: i64,
    root: i64,
    count: i64
) -> bool {
    if access < 0 { return false; }
    let n = p.nodes[access];
    if n.kind != N_INDEX ||
        n.right < 0 ||
        (n.flags & (F_CHECKED | F_REACHABLE | F_FROM_END | F_REFERENCE_CONTEXT | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != (F_CHECKED | F_REACHABLE) ||
        !perf_same_place(p, root, n.left) ||
        p.types[perf_receiver(p, root)].element != n.type_id { return false; }
    let i = p.nodes[n.right];
    if i.type_id != TYPE_I64 { return false; }
    if i.kind == N_INTEGER {
        return i.integer >= count - 1;
    }
    if count == 1 && perf_scalar(p, n.right) { return true; }
    if i.kind != N_BINARY ||
        i.integer != T_MINUS ||
        (i.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) ||
        i.right < 0 ||
        !perf_builtin(p, i.left, 21) ||
        p.nodes[i.left].type_id != TYPE_I64 ||
        !perf_same_place(p, root, p.nodes[i.left].first) { return false; }
    let k = p.nodes[i.right];
    return k.kind == N_INTEGER &&
        k.type_id == TYPE_I64 &&
        k.integer >= count &&
        k.integer <= 2147483647;
}

fn perf_read_test(
    p: const Program&,
    test: Node,
    root: i64,
    count: i64
) -> PerfEvidence {
    var fuel = 16;
    if test.kind == N_BINARY &&
        test.type_id == TYPE_BOOL &&
        test.integer >= T_EQ &&
        test.integer <= T_GTEQ &&
        (test.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC)) == (F_CHECKED | F_REACHABLE) &&
        perf_cursor_read(p, test.right, fuel) &&
        perf_read_bound(
            p,
            test.left,
            root,
            count
        ) {
        return PerfEvidence {
            token: p.nodes[test.left].token,
            fact: "successful indexed read"
        };
    }
    return PerfEvidence {};
}

// Only an ordinary scalar store. Keep the original bounds check and the
// write, including any failure. A successful store proves its own index
// was in bounds. A store to a distinct owner cannot invalidate a preceding
// read if neither evaluating the index nor the value can run user code.
fn perf_store_bound(
    p: const Program&,
    step: PerfStep,
    root: i64,
    count: i64
) -> PerfEvidence {
    let none = PerfEvidence {};
    let op = p.nodes[step.previous];
    if op.kind != N_ASSIGN ||
        op.integer != T_ASSIGN ||
        op.left < 0 ||
        op.right < 0 ||
        op.first >= 0 ||
        p.nodes[op.right].next >= 0 ||
        (op.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != (F_CHECKED | F_REACHABLE) ||
        !perf_scalar(p, op.right) { return none; }
    let dst = p.nodes[op.left];
    if dst.kind != N_INDEX ||
        dst.left < 0 ||
        dst.right < 0 ||
        (dst.flags & (F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE | F_FROM_END)) != 0 ||
        dst.type_id != p.nodes[op.right].type_id ||
        !perf_plain_buffer(p, dst.left) { return none; }
    if perf_read_bound(
        p,
        op.left,
        root,
        count
    ) {
        return PerfEvidence {
            token: dst.token,
            fact: "successful indexed store"
        };
    }
    if step.prior < 0 ||
        !perf_scalar(p, dst.right) ||
        !perf_independent(p, root, dst.left) { return none; }
    let prior = p.nodes[step.prior];
    if perf_let(p, prior) && perf_read_bound(
        p,
        prior.right,
        root,
        count
    ) {
        return PerfEvidence {
            token: p.nodes[prior.right].token,
            fact: "successful indexed read before an independent store"
        };
    }
    return none;
}

fn perf_has_tail(
    p: const Program&,
    step: PerfStep,
    root: i64,
    count: i64
) -> PerfEvidence {
    let no = PerfEvidence {};
    if step.previous >= 0 {
        let prev = p.nodes[step.previous];
        if prev.kind == N_ASSIGN {
            return perf_store_bound(
                p,
                step,
                root,
                count
            );
        }
        if perf_builtin(p, step.previous, 24) {
            let item = perf_second(p, step.previous);
            if count == 1 &&
                perf_scalar(p, item) &&
                perf_same_place(p, root, prev.first) {
                return PerfEvidence {
                    token: prev.token,
                    fact: "preceding push"
                };
            }
            // A successful load into a distinct, directly owned sibling
            // also proves a lower bound. No user call may intervene.
            if perf_plain_buffer(p, prev.first) &&
                perf_independent(p, root, prev.first) &&
                perf_read_bound(
                    p,
                    item,
                    root,
                    count
                ) {
                return PerfEvidence {
                    token: p.nodes[item].token,
                    fact: "successful indexed read"
                };
            }
            return no;
        }
        if perf_let(p, prev) && perf_read_bound(
            p,
            prev.right,
            root,
            count
        ) {
            return PerfEvidence {
                token: p.nodes[prev.right].token,
                fact: "successful indexed read"
            };
        }
        if prev.kind != N_IF || prev.third >= 0 || prev.right < 0 { return no; }
        let then = p.nodes[prev.right];
        if then.kind == N_BLOCK &&
            then.first >= 0 &&
            p.nodes[then.first].kind == N_RETURN &&
            perf_at_least(
                p,
                prev.left,
                root,
                count,
                false
            ) {
            return PerfEvidence {
                token: prev.token,
                fact: "early return on a short buffer"
            };
        }
        if then.kind == N_BLOCK &&
            then.first >= 0 &&
            p.nodes[then.first].kind == N_RETURN &&
            prev.left >= 0 {
            return perf_read_test(
                p,
                p.nodes[prev.left],
                root,
                count
            );
        }
        return no;
    }
    if step.enclosing < 0 { return no; }
    let parent = p.nodes[step.enclosing];
    if (parent.kind != N_IF && parent.kind != N_WHILE) ||
        parent.right != step.parent ||
        parent.left < 0 { return no; }
    var test = p.nodes[parent.left];
    if test.kind == N_BINARY && test.integer == T_ANDAND && test.right >= 0 {
        test = p.nodes[test.right];
    }
    if perf_at_least(
        p,
        parent.left,
        root,
        count,
        true
    ) {
        return PerfEvidence {
            token: test.token,
            fact: "length test"
        };
    }
    if parent.kind == N_IF && step.prior >= 0 {
        let prior = p.nodes[step.prior];
        var fuel = 32;
        if perf_let(p, prior) &&
            perf_read_bound(
                p,
                prior.right,
                root,
                count
            ) &&
            perf_cursor_read(p, parent.left, fuel) {
            return PerfEvidence {
                token: p.nodes[prior.right].token,
                fact: "successful indexed read before a read-only condition"
            };
        }
    }
    return perf_read_test(
        p,
        test,
        root,
        count
    );
}

// The only mutable state is the length and region cursor of an ordinary
// scalar owner. Accept exact member calls used as statements. No callback,
// arithmetic operand, conversion, temporary receiver or result is discarded.
struct PerfDiscard {
    count: i64 = -1,
    last: i64 = -1,
}

fn perf_discard(p: const Program&, id: i64) -> PerfDiscard {
    let none = PerfDiscard {};
    if !perf_builtin(p, id, 26) && !perf_builtin(p, id, 27) && !perf_builtin(p, id, 28) { return none; }
    let n = p.nodes[id];
    let at = n.token;
    if at < 1 ||
        at + 3 >= p.tokens.len ||
        !perf_plain_buffer(p, n.first) ||
        p.tokens[at - 1].kind != T_DOT ||
        p.tokens[at + 1].kind != T_LPAREN ||
        (n.flags & (F_VALUE_USED | F_LINEAR_MOVE | F_DISPATCH)) != 0 { return none; }
    let arg = perf_second(p, id);
    if perf_builtin(p, id, 26) {
        if arg < 0 &&
            token_is(p, at, "pop") &&
            p.tokens[at + 2].kind == T_RPAREN &&
            p.tokens[at + 3].kind == T_SEMI &&
            perf_flat_tokens(p, at, at + 3) {
            return PerfDiscard { count: 1, last: at + 3 };
        }
        return none;
    }
    if arg < 0 || p.nodes[arg].next >= 0 { return none; }
    let x = p.nodes[arg];
    let resize = perf_builtin(p, id, 28);
    if resize {
        if !token_is(p, at, "resize") ||
            x.kind != N_BINARY ||
            x.integer != T_MINUS ||
            x.type_id != TYPE_I64 ||
            (x.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) ||
            x.right < 0 ||
            !perf_builtin(p, x.left, 21) ||
            !perf_same_place(p, n.first, p.nodes[x.left].first) ||
            x.token < at + 5 ||
            x.token >= p.tokens.len ||
            p.tokens[x.token].kind != T_MINUS ||
            !token_is(p, x.token - 1, "len") ||
            (x.token - at) % 2 != 1 { return none; }
        for i in at + 2..x.token {
            if p.tokens[i].kind != (if (i - at) % 2 == 0 { T_IDENT } else { T_DOT }) { return none; }
        }
    } else if !token_is(p, at, "pop_n") { return none; }
    let v = if resize { p.nodes[x.right] } else { x };
    if v.kind != N_INTEGER ||
        v.type_id != TYPE_I64 ||
        v.integer <= 0 ||
        v.integer > 2147483647 ||
        (v.flags & (F_UNSIGNED | F_SYNTHETIC)) != 0 ||
        v.token != (if resize { x.token + 1 } else { at + 2 }) ||
        v.token + 2 >= p.tokens.len ||
        p.tokens[v.token].kind != T_INTLIT ||
        p.tokens[v.token + 1].kind != T_RPAREN ||
        p.tokens[v.token + 2].kind != T_SEMI ||
        !perf_flat_tokens(p, at, v.token + 2) { return none; }
    return PerfDiscard { count: v.integer, last: v.token + 2 };
}

// A single resize-to-pop_n comparison goes both ways on x64. Compress
// a run only when its combined count fits at entry. Each prefix therefore
// fits too. No intervening code can observe an intermediate cursor.
fn perf_discard_run(
    p: const Program&,
    step: PerfStep,
    seen: const u8[:],
    rows: LintRow[>..]&
) -> bool {
    let first = perf_discard(p, step.id);
    if first.count < 0 { return false; }
    let n = p.nodes[step.id];
    // The statement walker uses a stack. Later members are visited
    // first. Leave the decision about a run to its first removal.
    if step.previous >= 0 &&
        perf_discard(p, step.previous).count > 0 &&
        perf_same_place(p, p.nodes[step.previous].first, n.first) { return true; }
    let source = p.tokens[n.token].source;
    let label = perf_label(p, n.first, source);
    if label.len == 0 { return false; }
    var next = n.next;
    var total = first.count;
    var ops = 1;
    var last = first.last;
    while next >= 0 && ops < 32 {
        let d = perf_discard(p, next);
        if d.count < 0 || total > 2147483647 - d.count { break; }
        let call = p.nodes[next];
        let k = call.token;
        if seen[k] != 1 ||
            k <= last + 2 ||
            !perf_same_place(p, n.first, call.first) ||
            !perf_layout_gap(p, last) ||
            !perf_flat_tokens(p, last + 1, k) ||
            p.text[p.tokens[last + 1].start..p.tokens[k - 2].end] != label { break; }
        total += d.count;
        ops++;
        last = d.last;
        next = call.next;
    }
    if ops < 4 && !perf_builtin(p, step.id, 28) { return false; }
    var e = perf_has_tail(p, step, n.first, total);
    if e.token < 0 { return false; }
    e.receiver = n.first;
    e.operations = ops;
    perf_note(
        p,
        rows,
        n.token,
        "guarded-pop",
        "Adjacent scalar discards repeatedly check and update the same length and region cursor. Their sum fits before the first removal. Rewind once with pop_n.",
        false,
        last,
        last,
        total
    );
    rows[rows.len - 1].evidence = e;
    return true;
}

// Clearing a plain buffer publishes its base and sets length to zero.
// An immediately following zero resize cannot change either value.
// Keep the original clear spelling. Only remove the second operation
// if it is a complete adjacent statement with whitespace-only gaps.
fn perf_repeat_reset(
    p: const Program&,
    step: PerfStep,
    seen: const u8[:],
    rows: LintRow[>..]&
) -> bool {
    let prev = p.nodes[step.previous];
    let n = p.nodes[step.id];
    let first = prev.token;
    let last = n.token + 4;
    if prev.next != step.id ||
        first < 1 ||
        first + 6 > n.token ||
        last >= p.tokens.len ||
        seen[first] != 1 ||
        perf_second(p, step.previous) >= 0 ||
        !perf_same_place(p, prev.first, n.first) ||
        p.tokens[first - 1].kind != T_DOT ||
        !token_is(p, first, "clear") ||
        p.tokens[first + 1].kind != T_LPAREN ||
        p.tokens[first + 2].kind != T_RPAREN ||
        p.tokens[first + 3].kind != T_SEMI ||
        p.tokens[last].kind != T_SEMI ||
        !perf_flat_tokens(p, first, first + 3) ||
        !perf_layout_gap(p, first + 3) ||
        !perf_flat_tokens(p, first + 4, last) { return false; }
    let label = perf_label(p, n.first, p.tokens[first].source);
    if label.len == 0 ||
        p.text[p.tokens[first + 4].start..p.tokens[n.token - 2].end] != label {
        return false;
    }
    perf_note(
        p,
        rows,
        first,
        "resize-zero",
        "Clear has already reset this buffer. The adjacent resize checks growth and publishes the same empty state again. Keep the first reset.",
        false,
        last,
        last,
        first + 3
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: n.token,
        fact: "zero resize immediately after clear",
        receiver: n.first,
        operations: 2
    };
    return true;
}

// The declaration alone initializes the length and region cursor.
// Require the exact adjacent local and an unqualified receiver, not a
// length inferred through callers. Keep the declaration byte for byte.
fn perf_fresh_reset(
    p: const Program&,
    step: PerfStep,
    rows: LintRow[>..]&
) -> bool {
    if step.previous < 0 || !perf_empty_declaration(p, step.previous) { return false; }
    let prev = p.nodes[step.previous];
    let n = p.nodes[step.id];
    let base = p.nodes[n.first];
    let first = prev.token - 1;
    let end = n.token - 3;
    let last = n.token + 4;
    if prev.next != step.id ||
        base.kind != N_NAME ||
        base.symbol < 0 ||
        base.symbol != prev.symbol ||
        p.symbols[base.symbol].node != step.previous ||
        base.token != n.token - 2 ||
        first < 0 ||
        end < first ||
        last >= p.tokens.len ||
        p.tokens[first].kind != T_VAR ||
        p.tokens[end].kind != T_SEMI ||
        p.tokens[base.token].kind != T_IDENT ||
        p.tokens[last].kind != T_SEMI ||
        !perf_flat_tokens(p, first, end) ||
        !perf_layout_gap(p, end) ||
        !perf_flat_tokens(p, base.token, last) { return false; }
    perf_note(
        p,
        rows,
        first,
        "resize-zero",
        "This declaration initializes an empty buffer. The adjacent resize checks for growth and writes the same length and region cursor. Keep the declaration alone.",
        false,
        last,
        last,
        end
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: n.token,
        fact: "zero resize immediately after an empty declaration",
        receiver: n.first,
        operations: 2
    };
    return true;
}

fn perf_shrink(
    p: const Program&,
    step: PerfStep,
    seen: const u8[:],
    rows: LintRow[>..]&
) -> bool {
    if perf_discard_run(p, step, seen, rows) { return true; }
    if !perf_builtin(p, step.id, 28) { return false; }
    let n = p.nodes[step.id];
    let arg = perf_second(p, step.id);
    let at = n.token;
    if arg < 0 ||
        p.nodes[arg].next >= 0 ||
        !perf_plain_buffer(p, n.first) ||
        at < 1 ||
        at + 3 >= p.tokens.len ||
        p.tokens[at - 1].kind != T_DOT ||
        !token_is(p, at, "resize") ||
        p.tokens[at + 1].kind != T_LPAREN { return false; }
    let x = p.nodes[arg];
    if x.kind != N_INTEGER ||
        x.integer != 0 ||
        x.token != at + 2 ||
        p.tokens[x.token].kind != T_INTLIT ||
        p.tokens[at + 3].kind != T_RPAREN ||
        !perf_flat_tokens(p, at, at + 3) { return false; }
    if perf_builtin(p, step.previous, 29) &&
        perf_same_place(p, p.nodes[step.previous].first, n.first) {
        return perf_repeat_reset(p, step, seen, rows);
    }
    if perf_fresh_reset(p, step, rows) { return true; }
    // A standalone spelling change is an explanation only. The cost
    // screen withholds it even when the previous length is zero.
    perf_note(p, rows, at, "resize-zero", "", true, -1, at + 3);
    rows[rows.len - 1].evidence = PerfEvidence {
        token: x.token,
        fact: "literal zero length",
        receiver: n.first
    };
    return true;
}

// Keep the first length test, including the zero-trip path. No replacement
// of the receiver or guard spelling is needed. The only discarded bytes
// are the while and pop identifiers. Preserve all trivia and source lines.
fn perf_drain(
    p: const Program&,
    step: PerfStep,
    rows: LintRow[>..]&
) -> bool {
    let n = p.nodes[step.id];
    if n.kind != N_WHILE ||
        n.left < 0 ||
        n.right < 0 ||
        n.third >= 0 ||
        p.tokens[n.token].kind != T_WHILE { return false; }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        body.right >= 0 ||
        p.nodes[body.first].next >= 0 ||
        !perf_builtin(p, body.first, 26) { return false; }
    let call = p.nodes[body.first];
    let test = p.nodes[n.left];
    if test.kind != N_BINARY ||
        test.integer != T_GT ||
        (test.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) ||
        test.right < 0 ||
        !perf_builtin(p, test.left, 21) ||
        p.nodes[test.left].type_id != TYPE_I64 ||
        !perf_plain_buffer(p, call.first) ||
        !perf_same_place(p, call.first, p.nodes[test.left].first) ||
        call.token <= n.token ||
        call.token + 4 >= p.tokens.len ||
        p.tokens[call.token + 1].kind != T_LPAREN ||
        p.tokens[call.token + 2].kind != T_RPAREN ||
        p.tokens[call.token + 3].kind != T_SEMI ||
        p.tokens[call.token + 4].kind != T_RCURLY ||
        p.tokens[call.token + 4].source != p.tokens[n.token].source ||
        p.tokens[call.token + 4].end < p.tokens[call.token].end ||
        p.tokens[call.token - 1].kind != T_DOT ||
        !token_is(p, call.token, "pop") ||
        p.tokens[n.token].source != p.tokens[call.token].source ||
        p.tokens[n.token].end > p.tokens[call.token].start { return false; }
    if !perf_number(p, test.right, 0) {
        // The loop cannot run immediately after saving this very length.
        // Consume the match here so the advisory pass also stays silent.
        let limit = p.nodes[test.right];
        if step.previous >= 0 &&
            limit.kind == N_NAME &&
            limit.symbol >= 0 &&
            p.symbols[limit.symbol].node == step.previous {
            let init = p.nodes[step.previous].right;
            if perf_builtin(p, init, 21) &&
                perf_same_place(p, call.first, p.nodes[init].first) { return true; }
        }
        let e = perf_nonnegative_cut(p, step, test.right);
        if e.token < 0 { return false; }
        perf_note(
            p,
            rows,
            n.token,
            "bounded-truncate",
            "Each discarded pop repeats a length check and update. The stable limit is nonnegative, so a guarded resize can shrink once. For very short tails the extra resize checks may cost more.",
            false,
            call.token,
            call.token + 4,
            step.id
        );
        rows[rows.len - 1].evidence = e;
        rows[rows.len - 1].evidence.receiver = call.first;
        return true;
    }
    perf_note(
        p,
        rows,
        n.token,
        "drain-loop",
        "Only a discarded scalar pop follows each nonempty test. One guarded clear keeps the empty path untouched and avoids repeated length tests, rewinds and stores.",
        false,
        call.token,
        call.token + 4,
        step.id
    );
    rows[rows.len - 1].evidence = PerfEvidence {
        token: call.token,
        fact: "discarded pop is the only loop action",
        receiver: call.first
    };
    return true;
}
