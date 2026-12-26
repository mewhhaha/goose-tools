// Shared by the terminal, JSON and SARIF emitters.
import std;
import fmt;
import lsp.text;
import performance.evidence;

fn lint_support(p: const Program&, row: LintRow) -> i64 {
    let e = row.evidence;
    if e.fact.len == 0 || e.token < 0 || e.token >= p.tokens.len { return -1; }
    let t = p.tokens[e.token];
    let s = p.sources[row.d.source];
    if t.source != row.d.source ||
        t.start < s.text_start ||
        t.end <= t.start ||
        t.end > s.text_start + s.text_len { return -1; }
    return e.token;
}

fn lint_json_facts(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    let e = row.evidence;
    let receiver = perf_label(p, e.receiver, row.d.source);
    let input = perf_label(p, e.input, row.d.source);
    if receiver.len > 0 {
        out.append(",\"receiver\":");
        put_string(out, receiver);
    }
    if input.len > 0 {
        out.append(",\"input\":");
        put_string(out, input);
    }
    if e.iterations >= 0 {
        format(out, ",\"iterations\":", e.iterations);
    }
    if e.operations >= 0 {
        format(out, ",\"operations\":", e.operations);
    }
    if e.element_bytes > 0 {
        format(out, ",\"elementBytes\":", e.element_bytes);
    }
    if e.room >= 0 {
        format(out, ",\"spaceFor\":", e.room);
    }
}

// Related source positions follow exactly the same byte conventions as
// the finding. The text view is deliberately compact for terminal use.
fn lint_evidence(
    p: const Program&,
    row: LintRow,
    machine: bool,
    c: LineCursor&,
    out: u8[>..]&
) {
    let proof = lint_support(p, row);
    if proof < 0 { return; }
    let e = row.evidence;
    let t = p.tokens[proof];
    let s = p.sources[row.d.source];
    if machine {
        out.append(",\"evidence\":{\"fact\":");
        put_string(out, e.fact);
        out.append(",\"range\":");
        put_range(
            out,
            c,
            t.start - s.text_start,
            t.end - s.text_start
        );
        lint_json_facts(p, row, out);
        out.push('}');
    } else {
        let receiver = perf_label(p, e.receiver, row.d.source);
        let input = perf_label(p, e.input, row.d.source);
        let column = seek_column(c, t.start - s.text_start);
        format(
            out,
            "  ",
            e.fact,
            " at ",
            c.line + 1,
            ":",
            column + 1
        );
        if receiver.len > 0 {
            format(out, ", receiver ", receiver);
        }
        if input.len > 0 {
            format(out, ", input ", input);
        }
        if e.iterations >= 0 {
            format(
                out,
                ", ",
                e.iterations,
                " iterations if completed"
            );
        }
        if e.operations >= 0 {
            format(
                out,
                ", ",
                e.operations,
                " operations"
            );
        }
        if e.room >= 0 {
            format(
                out,
                ", space for ",
                e.room,
                " elements"
            );
        }
        if e.element_bytes > 0 {
            format(
                out,
                ", ",
                e.element_bytes,
                if e.element_bytes == 1 { " byte" } else { " bytes" },
                " per element"
            );
        }
        out.push('\n');
    }
}
