// Left shifts only. Earlier writes are strictly below every future
// source index. A right shift in this direction would propagate data,
// which cannot be replaced by an overlap-safe snapshot copy.
import performance.bounded;

fn perf_shift_candidate(p: const Program&, n: Node) -> bool {
    if n.kind != N_FOR || n.left < 0 || n.right < 0 { return false; }
    let seq = p.nodes[n.left];
    if seq.kind != N_RANGE &&
        (seq.kind != N_BINARY || seq.integer != T_MINUS) { return false; }
    let at = p.nodes[n.right].first;
    if at < 0 { return false; }
    let a = p.nodes[at];
    return a.kind == N_ASSIGN &&
        a.integer == T_ASSIGN &&
        a.next < 0 &&
        a.left >= 0 &&
        a.right >= 0 &&
        p.nodes[a.left].kind == N_INDEX &&
        p.nodes[a.right].kind == N_INDEX;
}

fn perf_shift_editable(
    p: const Program&,
    n: Node,
    dst: Node,
    src: Node,
    ranged: bool
) -> bool {
    let open = p.nodes[n.right].token;
    let end = src.token + (if ranged { 4 } else { 6 });
    if n.token < 0 ||
        open < n.token + 8 ||
        end <= open + 4 ||
        end >= p.tokens.len ||
        p.tokens[n.token].kind != T_FOR ||
        p.tokens[n.token + 1].kind != T_IDENT ||
        p.tokens[n.token + 2].kind != T_IN ||
        p.tokens[open].kind != T_LCURLY ||
        p.tokens[end].kind != T_RCURLY ||
        p.tokens[end - 1].kind != T_SEMI ||
        (end + 1 < p.tokens.len && p.tokens[end + 1].kind == T_SEMI) ||
        dst.token <= open + 1 ||
        dst.token >= src.token ||
        p.tokens[dst.token].kind != T_LBRACKET ||
        !perf_flat_tokens(p, n.token, open) ||
        !perf_flat_tokens(p, open + 1, end - 1) ||
        !perf_layout_gap(p, open) ||
        !perf_layout_gap(p, end - 1) { return false; }
    // The destination spelling must be a complete bare path, without
    // a namespace, parentheses or a qualifier that would be lost.
    let path = perf_label(p, dst.left, p.tokens[open].source);
    return path.len > 0 &&
        path == p.text[p.tokens[open + 1].start..p.tokens[dst.token - 1].end];
}

fn perf_shift(
    p: const Program&,
    id: i64,
    advice: bool,
    rows: LintRow[>..]&
) -> bool {
    let n = p.nodes[id];
    if !perf_shift_candidate(p, n) ||
        n.first < 0 ||
        p.nodes[n.first].next >= 0 ||
        (n.flags & (F_REFERENCE | F_DIVERGES | F_SYNTHETIC)) != 0 { return false; }
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK || body.right >= 0 { return false; }
    let assign = p.nodes[body.first];
    let dst = p.nodes[assign.left];
    let src = p.nodes[assign.right];
    let seq = p.nodes[n.left];
    let ranged = seq.kind == N_RANGE;
    if seq.left < 0 ||
        seq.right < 0 ||
        dst.right < 0 ||
        src.right < 0 ||
        seq.type_id != TYPE_I64 ||
        (seq.flags & F_INCLUSIVE) != 0 ||
        ((assign.flags | seq.flags | src.flags | dst.flags) & (F_DISPATCH | F_LINEAR_MOVE | F_FROM_END | F_SYNTHETIC)) != 0 ||
        dst.type_id < TYPE_I8 ||
        dst.type_id > TYPE_U64 ||
        src.type_id != dst.type_id ||
        !perf_same_place(p, dst.left, src.left) { return false; }
    let length = if ranged { seq.right } else { seq.left };
    if !perf_builtin(p, length, 21) ||
        p.nodes[length].type_id != TYPE_I64 ||
        !perf_same_place(p, dst.left, p.nodes[length].first) { return false; }
    let ty = perf_receiver(p, dst.left);
    if ty < 0 { return false; }
    let t = p.types[ty];
    if t.element != dst.type_id ||
        t.storage != 0 ||
        t.holds_linear ||
        (t.kind != TY_SLICE &&
            !perf_plain_buffer(p, dst.left) &&
            !perf_limited(p, ty)) { return false; }
    let counter = p.nodes[n.first].symbol;
    let adjusted = p.nodes[if ranged { dst.right } else { src.right }];
    if !perf_binding(p, if ranged { src.right } else { dst.right }, counter) ||
        adjusted.kind != N_BINARY ||
        adjusted.type_id != TYPE_I64 ||
        (adjusted.flags & (F_DISPATCH | F_SYNTHETIC)) != 0 ||
        adjusted.integer != (if ranged { T_MINUS } else { T_PLUS }) ||
        !perf_binding(p, adjusted.left, counter) ||
        adjusted.right < 0 { return false; }
    let delta = p.nodes[adjusted.right];
    if delta.kind != N_INTEGER ||
        (delta.flags & F_SYNTHETIC) != 0 ||
        delta.type_id != TYPE_I64 ||
        delta.integer <= 0 ||
        delta.integer > 2147483647 ||
        delta.token < 0 ||
        p.tokens[delta.token].kind != T_INTLIT { return false; }
    let base = p.nodes[if ranged { seq.left } else { seq.right }];
    if perf_limited(p, ty) {
        // A successful transfer needs i >= delta even for a signed
        // variable start. A literal range can tighten this further.
        // Capacity bounds the work above. It never proves a read safe.
        let first = if ranged && base.kind == N_INTEGER { base.integer } else { delta.integer };
        // Short byte moves lost time in the limited-array sweep.
        // This cutoff is a reporting policy, independent of safety.
        let minimum = if p.types[t.element].size == 1 { 16 } else { 2 };
        if first > t.count - minimum { return false; }
    }
    let fact = PerfEvidence {
        token: delta.token,
        fact: "forward copy to lower indices",
        receiver: dst.left,
        element_bytes: p.types[t.element].size
    };
    if ranged &&
        base.kind == N_BINARY &&
        base.integer == T_PLUS &&
        (base.flags & (F_DISPATCH | F_SYNTHETIC)) == 0 &&
        base.type_id == TYPE_I64 &&
        base.left >= 0 &&
        base.right >= 0 &&
        p.nodes[base.left].kind == N_NAME &&
        p.nodes[base.left].type_id == TYPE_I64 &&
        perf_scalar(p, base.left) &&
        perf_number(p, base.right, delta.integer) {
        // A variable start can be negative, or the addition may overflow.
        // Leave the first test and scalar copy on the original lines. Only
        // their success establishes the bounds for a move of the remainder.
        let at = p.nodes[base.left];
        if delta.integer == 1 &&
            at.symbol >= 0 &&
            p.symbols[at.symbol].flags == S_PARAMETER &&
            at.token == n.token + 3 &&
            base.token == n.token + 4 &&
            p.nodes[base.right].token == n.token + 5 &&
            n.token + 6 < p.tokens.len &&
            p.tokens[at.token].kind == T_IDENT &&
            p.tokens[base.token].kind == T_PLUS &&
            p.tokens[n.token + 5].kind == T_INTLIT &&
            p.tokens[n.token + 6].kind == T_DOTDOT &&
            !token_is(p, n.token + 1, token_text(p, at.token)) &&
            perf_shift_editable(
                p,
                n,
                dst,
                src,
                true
            ) {
            perf_note(
                p,
                rows,
                n.token,
                "shift-left",
                "The first checked assignment proves both indices valid. Keep it and the original start test, then move the remaining overlapping suffix once. Short tails can cost more.",
                false,
                body.token,
                src.token + 4,
                id
            );
            rows[rows.len - 1].evidence = fact;
            rows[rows.len - 1].evidence.input = base.left;
            rows[rows.len - 1].evidence.fact = "first copy proves the suffix bounds";
            return true;
        }
        if !advice { return false; }
        perf_note(
            p,
            rows,
            n.token,
            "offset-shift",
            "This loop shifts a suffix one element at a time. The slice checks in move_from can cost more for short tails. Measure the suffix lengths and check addition, bounds, zero trips and failures."
        );
    } else {
        if base.kind != N_INTEGER ||
            (base.flags & F_SYNTHETIC) != 0 ||
            base.type_id != TYPE_I64 ||
            base.integer < delta.integer ||
            base.integer > 2147483647 ||
            (!ranged && base.integer != delta.integer) ||
            base.token < 0 ||
            p.tokens[base.token].kind != T_INTLIT ||
            !perf_shift_editable(
                p,
                n,
                dst,
                src,
                ranged
            ) { return false; }
        let end = src.token + (if ranged { 4 } else { 6 });
        perf_note(
            p,
            rows,
            n.token,
            "shift-left",
            "Each iteration copies one integer to a lower index in the same buffer. One guarded move_from copies equal-length slices, preserving overlap and the untouched tail. Short tails can cost more.",
            false,
            body.token,
            end,
            id
        );
    }
    rows[rows.len - 1].evidence = fact;
    return true;
}

fn perf_shift_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    let n = p.nodes[row.expression];
    let seq = p.nodes[n.left];
    let assign = p.nodes[p.nodes[n.right].first];
    let dst = p.nodes[assign.left];
    let src = p.nodes[assign.right];
    let ranged = seq.kind == N_RANGE;
    let start = p.nodes[if ranged { seq.left } else { seq.right }].integer;
    let adjusted = p.nodes[if ranged { dst.right } else { src.right }];
    let amount = p.nodes[adjusted.right].integer;
    let open = row.reuse;
    let end = src.token + (if ranged { 4 } else { 6 });
    let path = p.text[p.tokens[open + 1].start..p.tokens[dst.token - 1].end];
    let leading = p.text[p.tokens[open].end..p.tokens[open + 1].start];
    let trailing = p.text[p.tokens[end - 1].end..p.tokens[end].start];
    if ranged && p.nodes[seq.left].kind == N_BINARY {
        let i = token_text(p, n.token + 1);
        let first = p.text[p.tokens[n.token + 3].start..p.tokens[n.token + 5].end];
        let copy = p.text[p.tokens[open + 1].start..p.tokens[end - 1].end];
        format(
            out,
            "if ",
            first,
            " < ",
            path,
            ".len {",
            leading,
            "let ",
            i,
            " = ",
            first,
            "; "
        );
        out.append(copy);
        format(
            out,
            " ",
            path,
            "[",
            i,
            "..",
            path,
            ".len - 1].move_from(",
            path,
            "[",
            i,
            " + 1..]);",
            trailing,
            "}"
        );
        return;
    }
    format(
        out,
        "if ",
        path,
        ".len > ",
        start,
        " {",
        leading,
        path,
        "["
    );
    if start > amount {
        format(out, start - amount);
    }
    format(
        out,
        "..",
        path,
        ".len - ",
        amount,
        "].move_from(",
        path,
        "[",
        start,
        "..]);",
        trailing,
        "}"
    );
}

// Even when a shift makes zero trips it preserves length. Pass an
// earlier successful indexed read or length test through exactly one
// shift. Reuse the full shift proof, including its exclusions for calls,
// aliasing, effects and assignment targets. Never bypass an arbitrary for.
fn perf_after_shift(p: const Program&, step: PerfStep) -> PerfStep {
    if step.prior < 0 ||
        step.previous < 0 ||
        p.nodes[step.previous].kind != N_FOR ||
        !perf_builtin(p, step.id, 28) { return step; }
    var scratch: LintRow[>..] = [];
    if !perf_shift(
        p,
        step.previous,
        false,
        scratch
    ) { return step; }
    var result = step;
    result.previous = step.prior;
    result.prior = -1;
    return result;
}
