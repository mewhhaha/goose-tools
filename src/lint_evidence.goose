// Shared by the terminal, JSON and SARIF emitters.
import std;
import fmt;
import lsp.text;
import lsp.lookup;
import performance.evidence;
import performance.views;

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

// Unlike the primary proof, a veto may be in a different file. Its
// position must be computed with that file's line table and encoding.
fn lint_blocker(p: const Program&, row: LintRow) -> i64 {
    let e = row.evidence;
    let id = e.blocker;
    if e.skipped.len == 0 || id < 0 || id >= p.tokens.len || id == e.token { return -1; }
    let t = p.tokens[id];
    if t.source >= p.sources.len || t.start >= t.end { return -1; }
    let s = p.sources[t.source];
    if t.start < s.text_start || t.end > s.text_start + s.text_len { return -1; }
    return id;
}

fn lint_veto_location(
    p: const Program&,
    row: LintRow,
    machine: bool,
    out: u8[>..]&
) {
    let id = lint_blocker(p, row);
    if id < 0 { return; }
    let t = p.tokens[id];
    let path = source_path(p, t.source);
    let base = p.sources[t.source].text_start;
    var where = LineCursor { text: source_text(p, t.source) };
    if machine {
        out.append(",\"blocker\":{\"path\":");
        put_string(out, path);
        out.append(",\"range\":");
        put_range(out, where, t.start - base, t.end - base);
        out.push('}');
    } else {
        let column = seek_column(where, t.start - base);
        format(out, "  blocked at ", path, ":", where.line + 1, ":", column + 1, "\n");
    }
}

fn lint_store_term(out: u8[>..]&, t: PerfOffsets, machine: bool, name: const u8[:]) {
    let limit = t.upper / t.stride;
    if machine {
        format(out, "{\"stride\":", t.stride, ",\"maxIndex\":", limit);
        if t.mask >= 0 {
            format(out, ",\"mask\":", t.mask);
        }
        out.push('}');
    } else {
        format(out, " + ", t.stride, " * ", name, " (0..", limit, " inclusive");
        if t.mask >= 0 {
            format(out, ", ", name, " & ", t.mask, " == ", name);
        }
        out.push(')');
    }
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
    if e.setup_max >= 0 {
        format(out, ",\"setupInsertionsMax\":", e.setup_max);
    }
    if e.operations >= 0 {
        format(out, ",\"operations\":", e.operations);
    }
    if e.appended_bytes >= 0 {
        format(out, ",\"appendedBytes\":", e.appended_bytes);
        format(out, ",\"chunkBytesMin\":", e.chunk_min, ",\"chunkBytesMax\":", e.chunk_max);
    }
    if e.element_bytes > 0 {
        format(out, ",\"elementBytes\":", e.element_bytes);
    }
    if e.needle_min >= 0 {
        format(out, ",\"needleBytesMin\":", e.needle_min, ",\"needleBytesMax\":", e.needle_max);
    }
    if e.disjoint > 0 {
        format(out, ",\"disjointStores\":", e.disjoint);
        if e.store_calls > 0 {
            format(out, ",\"storeCalls\":", e.store_calls);
        }
    }
    if e.read_start >= 0 {
        format(out, ",\"readBytes\":{\"start\":", e.read_start, ",\"end\":", e.read_end, "}");
        format(out, ",\"storeBounds\":{\"start\":", e.store_start, ",\"end\":", e.store_end, "}");
        if e.store_term >= 0 {
            let term = perf_index_offsets(p, e.store_term);
            if e.store_other < 0 {
                format(out, ",\"storeStride\":", term.stride);
                if term.mask >= 0 {
                    format(out, ",\"storeMask\":", term.mask);
                }
            } else {
                out.append(",\"storeTerms\":[");
                lint_store_term(out, term, true, "");
                out.push(',');
                lint_store_term(out, perf_index_offsets(p, e.store_other), true, "");
                out.push(']');
            }
        }
        if e.back_edge {
            out.append(",\"backEdge\":true");
        }
    }
    if e.ownership.len > 0 {
        out.append(",\"ownership\":");
        put_string(out, e.ownership);
    }
    if e.paths > 0 {
        format(out, ",\"checkedPaths\":", e.paths);
    }
    if e.skipped.len > 0 {
        out.append(",\"skipped\":");
        put_string(out, e.skipped);
    }
    if e.metric.len > 0 {
        out.append(",\"metric\":");
        put_string(out, e.metric);
        if e.minimum >= 0 {
            format(out, ",\"minimum\":", e.minimum);
        }
        if e.maximum >= 0 {
            format(out, ",\"maximum\":", e.maximum);
        }
        if e.threshold >= 0 {
            format(out, ",\"threshold\":", e.threshold);
        }
        if e.ceiling >= 0 {
            format(out, ",\"ceiling\":", e.ceiling);
        }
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
        lint_veto_location(p, row, true, out);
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
        if e.appended_bytes >= 0 {
            format(out, ", ", e.appended_bytes, " bytes appended if completed");
            if e.chunk_min != e.chunk_max {
                format(out, ", chunks of ", e.chunk_min, "..", e.chunk_max, " bytes");
            }
        }
        if e.needle_min >= 0 {
            format(out, ", needle ", e.needle_min, "..", e.needle_max, " bytes");
        }
        if e.disjoint > 0 {
            format(out, ", disjoint stores ", e.disjoint);
            if e.store_calls > 0 {
                format(out, ", checked store calls ", e.store_calls);
            }
        }
        if e.read_start >= 0 {
            format(out, ", reads bytes [", e.read_start, ", ", e.read_end, ")");
            format(out, ", store within [", e.store_start, ", ", e.store_end, ")");
            if e.store_term >= 0 {
                let term = perf_index_offsets(p, e.store_term);
                format(out, " at ", e.store_start);
                if e.store_other < 0 {
                    format(out, " + ", term.stride, " * k");
                    if term.mask >= 0 {
                        format(out, " where k & ", term.mask, " == k");
                    }
                } else {
                    lint_store_term(out, term, false, "i");
                    lint_store_term(out, perf_index_offsets(p, e.store_other), false, "j");
                }
            }
        }
        if e.ownership.len > 0 {
            format(out, ", ", e.ownership);
        }
        if e.paths > 0 {
            format(out, ", checked storage paths ", e.paths);
        }
        if e.setup_max >= 0 {
            format(out, ", preceding inserts at most ", e.setup_max);
        }
        if e.metric.len > 0 {
            if e.maximum >= 0 && e.maximum == e.minimum {
                format(out, ", ", e.maximum, " ", e.metric);
            } else if e.maximum >= 0 {
                format(out, ", between ", e.minimum, " and ", e.maximum, " ", e.metric);
            } else if e.ceiling >= 0 {
                format(out, ", unknown upper bound on ", e.metric);
            } else if e.minimum >= 0 {
                format(out, ", at least ", e.minimum, " ", e.metric);
            } else {
                format(out, ", unknown lower bound on ", e.metric);
            }
            if e.threshold >= 0 {
                format(out, " (threshold ", e.threshold, ")");
            }
            if e.ceiling >= 0 {
                format(out, " (ceiling ", e.ceiling, ")");
            }
        }
        if e.skipped.len > 0 {
            format(out, ", skipped (", e.skipped, ")");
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
        lint_veto_location(p, row, false, out);
    }
}
