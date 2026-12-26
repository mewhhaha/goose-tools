// Check one entry and its imports with the same front end as the editor.
import std;
import os;
import fmt;
import patch;
import lsp.documents;
import performance;
import performance.edits;
import lsp.analysis;
import lsp.lookup;
import lsp.text;

const LINT_USAGE: const u8[:] = """
    usage: goose-tools lint [[--json] [--no-fixes] | --diff] [--advice] [--performance-only] [--stdlib dir] entry.goose

           goose-tools lint [--json] (--list-rules | --explain RULE)

    Check an entry file and its imports without writing files.
    Text positions are one-based. JSON uses zero-based LSP positions.
    Columns count UTF-8 bytes and ranges exclude the end.

      --json         Print an array of diagnostics, even when clean.
      --diff         Preview rechecked edits on stdout. Diagnostics go to stderr.
      --no-fixes     Report diagnostics without constructing or checking replacements.
      --performance-only
                     Omit compiler warnings. Errors still fail the check.
      --advice       Include conditional performance suggestions (no exit penalty).
      --list-rules   List stable IDs, severity and category without opening a project.
      --explain RULE Describe a rule, its action and when it runs.
      --stdlib dir   Override the bundled standard library.

    Exit 0 if clean, 1 for warnings, 2 for errors or bad arguments.

    """;

struct LintOptions {
    json: bool = false,
    diff: bool = false,
    no_fixes: bool = false,
    advice: bool = false,
    performance_only: bool = false,
}

fn lint_rule(message: const u8[:], warning: bool) -> const u8[:] {
    if !warning {
        return "goose-error";
    }
    if is_redundant_cast(message) {
        return "redundant-cast";
    }
    if is_redundant_reference(message) {
        return "redundant-reference";
    }
    if starts_with(message, "comparison is always ") {
        return "constant-comparison";
    }
    return "goose-warning";
}

fn lint_message(p: const Program&, d: Diagnostic) -> const u8[:] {
    return p.messages[d.message_start..d.message_start + d.message_len];
}

fn lint_less(
    p: const Program&,
    x: LintRow,
    y: LintRow
) -> bool {
    let a = x.d;
    let b = y.d;
    if a.source != b.source {
        return path_less(source_path(p, a.source), source_path(p, b.source));
    }
    if a.start != b.start {
        return a.start < b.start;
    }
    if a.end != b.end {
        return a.end < b.end;
    }
    if a.severity != b.severity {
        return a.severity > b.severity;
    }
    if x.advice != y.advice { return !x.advice; }
    if x.rule != y.rule {
        return path_less(x.rule, y.rule);
    }
    return path_less(x.detail, y.detail);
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
    let e = row.evidence;
    if e.token < 0 || e.token >= p.tokens.len { return; }
    let t = p.tokens[e.token];
    let s = p.sources[row.d.source];
    if t.source != row.d.source ||
        t.start < s.text_start ||
        t.end <= t.start ||
        t.end > s.text_start + s.text_len { return; }
    let receiver = perf_label(p, e.receiver, row.d.source);
    let input = perf_label(p, e.input, row.d.source);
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
        out.push('}');
    } else {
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

fn print_lint(
    p: const Program&,
    found: const LintRow[:],
    options: LintOptions
) {
    let machine = options.json;
    utf8_columns = true;
    if machine {
        write_stdout("[");
    }
    var out: u8[>..] = [];
    var source = -1;
    var c = LineCursor { text: "" };
    for row, i in found {
        let d = row.d;
        if d.source != source {
            source = d.source;
            c = LineCursor { text: source_text(p, source) };
        }
        let path = source_path(p, source);
        let message = row.detail;
        let severity = if row.advice { "advice" } else if d.severity == 0 { "warning" } else {
            "error"
        };
        let rule = row.rule;
        out.clear();
        if machine {
            if i > 0 {
                out.push(',');
            }
            out.append("{\"path\":");
            put_string(out, path);
            format(
                out,
                ",\"rule\":\"",
                rule,
                "\",\"severity\":\"",
                severity,
                "\",\"range\":"
            );
            put_range(
                out,
                c,
                d.start,
                d.end
            );
            out.append(",\"message\":");
            put_string(out, message);
            lint_evidence(
                p,
                row,
                machine,
                c,
                out
            );
            if row.reuse >= 0 {
                out.append(",\"fix\":{\"range\":");
                put_range(
                    out,
                    c,
                    d.start,
                    d.end
                );
                out.append(",\"newText\":");
                var replacement: u8[>..] = [];
                perf_replacement(p, row, replacement);
                put_string(out, replacement);
                out.push('}');
            }
            out.push('}');
        } else {
            let start = seek_column(c, d.start);
            format(
                out,
                path,
                ":",
                c.line + 1,
                ":",
                start + 1,
                "-"
            );
            let end = seek_column(c, d.end);
            format(
                out,
                c.line + 1,
                ":",
                end + 1,
                ": ",
                severity,
                "[",
                rule,
                "]: ",
                message,
                "\n"
            );
            lint_evidence(
                p,
                row,
                machine,
                c,
                out
            );
        }
        if !machine && row.reuse >= 0 {
            out.append("  replace with: ");
            perf_replacement(p, row, out);
            out.push('\n');
        }
        if options.diff {
            write_stderr(out);
        } else {
            write_stdout(out);
        }
    }
    if machine {
        write_stdout("]\n");
    }
}

// Plan a complete patch against the same source snapshots used by the
// diagnostics. Do not release even a partial patch until the edited entry
// and its imports pass the compiler's type and lifetime checks together.
fn lint_preview(
    p: const Program&,
    trial: Program&,
    entry: const u8[:],
    rows: const LintRow[:],
    diff: bool,
    out: u8[>..]&
) -> bool {
    var i = 0;
    var candidate: u8[>..] = [];
    var changes = LinePatch {};
    while i < rows.len {
        let source = rows[i].d.source;
        let path = source_path(p, source);
        let text = source_text(p, source);
        var at = 0;
        candidate.clear();
        while i < rows.len && rows[i].d.source == source {
            let row = rows[i];
            i++;
            if row.reuse < 0 { continue; }
            let d = row.d;
            if d.start < at || d.start >= d.end || d.end > text.len { return false; }
            candidate.append(text[at..d.start]);
            perf_replacement(p, row, candidate);
            at = d.end;
        }
        if at == 0 { continue; }
        candidate.append(text[at..]);
        if find_document(path) >= 0 { return false; }
        set_document(
            path,
            "",
            candidate,
            1
        );
        if diff {
            // Approved replacements keep all original line boundaries.
            patch_open(changes, text, candidate);
            if changes.old.len != changes.new.len { return false; }
            for line in 0..changes.old.len - 1 {
                patch_interval(
                    changes,
                    text,
                    candidate,
                    LineChange {
                        a: line,
                        b: line + 1,
                        x: line,
                        y: line + 1
                    }
                );
            }
            patch_write(
                out,
                path,
                text,
                candidate,
                changes
            );
        }
    }
    if documents.len == 0 { return true; }
    var scopes = Scopes {};
    if !analyze(trial, entry, scopes) { return false; }
    analyze_lifetimes(trial, scopes);
    if trial.diagnostics.len > 0 { return false; }
    // An override that did not bind, or a disk change in another input,
    // makes the trial unrepresentative. Do not publish those edits.
    if trial.sources.len != p.sources.len { return false; }
    for s, i in p.sources {
        let path = source_path(p, i);
        if source_path(trial, i) != path { return false; }
        let open = find_document(path);
        let expected = if open >= 0 { document_text(open) } else { source_text(p, i) };
        if source_text(trial, i) != expected { return false; }
    }
    return true;
}

fn lint_program(
    p: Program&,
    trial: Program&,
    entry: const u8[:],
    options: LintOptions
) -> i64 {
    if is_dir(entry) || !file_exists(entry) {
        fmt_error("goose-tools lint: cannot open file: ", entry);
        return 2;
    }
    var scopes = Scopes {};
    if analyze(
        p,
        entry,
        scopes,
        true
    ) {
        analyze_lifetimes(p, scopes);
    }
    if p.sources.len == 0 {
        fmt_error("goose-tools lint: cannot read ", entry);
        return 2;
    }

    // source_main_thread_only keeps a malformed companion build file as
    // the first source, with text but no path. Name it before sorting.
    if p.sources[0].path_len == 0 && ends_with(entry, ".goose") {
        p.sources[0].path_start = p.text.len;
        p.text.append(entry[..entry.len - 6]);
        p.text.append(".build");
        p.sources[0].path_len = p.text.len - p.sources[0].path_start;
    }

    // Ignore library warnings like the editor, but never hide a failed check.
    var found: LintRow[>..] = [];
    for d in p.diagnostics {
        found.push(LintRow { d: d });
    }
    for d in p.warnings {
        if !options.performance_only && !p.sources[d.source].library {
            found.push(LintRow { d: d });
        }
    }
    if p.diagnostics.len == 0 {
        performance_checks(
            p,
            scopes,
            options.advice,
            found
        );
    }
    var warnings = false;
    for i in found.len {
        if !found[i].advice {
            warnings = true;
        }
        let d = found[i].d;
        if found[i].rule.len == 0 {
            let message = lint_message(p, d);
            found[i].detail = message;
            found[i].rule = lint_rule(message, d.severity == 0);
        }
        let start, end = diagnostic_span(
            source_text(p, d.source),
            p.sources[d.source].text_start,
            d
        );
        found[i].d.start = start;
        found[i].d.end = end;
    }
    sort(found) { a, b =>
        lint_less(p, a, b)
    };
    var preview: u8[>..] = [];
    // Keep diagnostic filtering (including embedded sources) identical.
    // CI can opt out of generating edits and of checking a second program.
    let valid = options.no_fixes ||
        lint_preview(
            p,
            trial,
            entry,
            found,
            options.diff,
            preview
        );
    if options.no_fixes || !valid {
        for i in found.len {
            found[i].reuse = -1;
        }
    }
    print_lint(p, found, options);
    if !valid && options.diff {
        fmt_error(
            "goose-tools lint: the combined edits failed rechecking, no patch was emitted"
        );
        return 2;
    }
    if options.diff {
        write_stdout(preview);
    }
    if p.diagnostics.len > 0 { return 2; }
    return if warnings { 1 } else { 0 };
}
