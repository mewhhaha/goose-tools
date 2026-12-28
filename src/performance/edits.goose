// Render only replacements whose preconditions the checked passes established.
// Reuse and negate a scalar, splice original tokens or print a proven bulk operation.
import performance.bounded;
import performance.invariants;
import performance.shifts;
import performance.right;
import performance.words;
import performance.counted;

fn perf_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    if row.rule == "counted-pop" {
        perf_counted_replacement(p, row, out);
        return;
    }
    if row.rule == "wide-byte-load" {
        perf_word_replacement(p, row, out);
        return;
    }
    if row.rule == "shift-right" {
        perf_right_replacement(p, row, out);
        return;
    }
    if row.rule == "shift-left" {
        perf_shift_replacement(p, row, out);
        return;
    }
    if row.rule == "invariant-value" || row.rule == "invariant-guard" {
        perf_invariant_replacement(p, row, out);
        return;
    }
    if row.rule == "bounded-fill" || row.rule == "bounded-append" {
        perf_bulk_replacement(p, row, out);
        return;
    }
    let name = token_text(p, row.reuse);
    if row.rule == "remove-loop" {
        let start = p.tokens[row.reuse].end;
        let call = p.tokens[row.reuse + 1].start;
        format(
            out,
            "loop {",
            p.text[start..call],
            "if !",
            p.text[call..p.tokens[row.expression].start],
            " { break; }"
        );
        return;
    }
    if row.rule == "remove-once" {
        out.append(p.text[p.tokens[row.reuse].start..p.tokens[row.expression].end]);
        return;
    }
    if row.rule == "repeat-trim" {
        out.append(p.text[p.tokens[row.reuse].start..p.tokens[row.reuse + 3].end]);
        return;
    }
    if row.rule == "guarded-pop" || row.rule == "resize-zero" {
        if row.rule == "guarded-pop" {
            format(out, "pop_n(", row.expression, ");");
        } else {
            let start = row.d.start + p.sources[row.d.source].text_start;
            out.append(p.text[start..p.tokens[row.expression].end]);
        }
        // Preserve CRLF, LF and all observable line numbers even when
        // several statements collapse to one. Gaps are whitespace only.
        for c in p.text[row.d.start + p.sources[row.d.source].text_start..p.tokens[row.reuse].end] {
            if c == '\n' || c == '\r' { out.push(c); }
        }
        return;
    }
    if row.rule == "bounded-truncate" {
        let loop_node = p.nodes[row.expression];
        let limit = p.nodes[p.nodes[loop_node.left].right].token;
        let open = p.tokens[row.reuse + 1].end;
        format(
            out,
            "if",
            p.text[p.tokens[loop_node.token].end..p.tokens[row.reuse].start],
            "resize",
            p.text[p.tokens[row.reuse].end..open],
            token_text(p, limit),
            p.text[open..p.tokens[row.reuse + 4].end]
        );
        return;
    }
    if row.rule == "drain-loop" {
        let start = p.tokens[p.nodes[row.expression].token].end;
        let end = p.tokens[row.reuse].start;
        format(
            out,
            "if",
            p.text[start..end],
            "clear",
            p.text[p.tokens[row.reuse].end..p.tokens[row.reuse + 4].end]
        );
        return;
    }
    if row.rule == "prefix-test" {
        let test = p.nodes[row.expression];
        let first = p.nodes[p.nodes[test.left].first];
        let sub = token_text(p, p.nodes[first.next].token);
        let positive = test.integer == T_EQ;
        format(
            out,
            sub,
            if positive { ".len == 0 || (" } else { ".len != 0 && (" },
            sub,
            if positive { ".len <= " } else { ".len > " },
            name,
            if positive { ".len && " } else { ".len || " },
            name,
            if positive { "[0] == " } else { "[0] != " },
            sub,
            if positive { "[0] && " } else { "[0] || " },
            name,
            "[..",
            sub,
            if positive { ".len] == " } else { ".len] != " },
            sub,
            ")"
        );
        return;
    }
    if row.rule == "first-byte-test" {
        let test = p.nodes[row.expression];
        let first = p.nodes[p.nodes[test.left].first];
        let byte = token_text(p, p.nodes[first.next].token);
        if test.integer == T_EQ {
            format(
                out,
                name,
                ".len > 0 && ",
                name,
                "[0] == ",
                byte
            );
        } else {
            format(
                out,
                name,
                ".len == 0 || ",
                name,
                "[0] != ",
                byte
            );
        }
        return;
    }
    if row.rule == "reuse-prefix-test" && row.expression >= 0 {
        // Preserve the separator, comments, line endings and second
        // binding verbatim. For != 0 negate the predicate and then
        // negate that binding to recover the positive boundary test.
        let first = p.nodes[row.evidence.query].token;
        let check = p.nodes[row.expression].token;
        if row.negate { out.push('!'); }
        out.append(p.text[p.tokens[check].start..p.tokens[check + 5].end]);
        out.append(p.text[p.tokens[first + 7].end..p.tokens[check].start]);
    }
    if row.negate {
        out.push('!');
    }
    if row.rule == "reverse-comparison" {
        out.push('-');
    }
    out.append(name);
    if row.rule == "reuse-membership" {
        out.append(" >= 0");
    } else if row.rule == "reuse-prefix" {
        out.append(" == 0");
    } else if row.rule == "reuse-suffix" {
        let s = p.nodes[row.expression].first;
        let t = p.nodes[s].next;
        // For a successful rfind, 0 <= last <= s.len - t.len. Addition
        // cannot overflow. The -1 sentinel short circuits the length test.
        format(
            out,
            " >= 0 && ",
            name,
            " + ",
            token_text(p, p.nodes[t].token),
            ".len == ",
            token_text(p, p.nodes[s].token),
            ".len"
        );
    }
}
