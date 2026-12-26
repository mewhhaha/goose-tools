// Check one entry and its imports with the same front end as the editor.
import std;
import os;
import fmt;
import performance;
import lsp.analysis;
import lsp.lookup;
import lsp.text;

const LINT_USAGE: const u8[:] = """
    usage: goose-tools lint [--json] [--advice] [--stdlib dir] entry.goose

    Check an entry file and its imports without writing files.
    Text positions are one-based. JSON uses zero-based LSP positions.
    Columns count UTF-8 bytes and ranges exclude the end.

      --json         Print an array of diagnostics, even when clean.
      --advice       Include conditional performance suggestions (no exit penalty).
      --stdlib dir   Override the bundled standard library.

    Exit 0 if clean, 1 for warnings, 2 for errors or bad arguments.

    """;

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

fn print_lint(
    p: const Program&,
    found: LintRow[:],
    machine: bool
) {
    sort(found) { a, b =>
        lint_less(p, a, b)
    };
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
        }
        write_stdout(out);
    }
    if machine {
        write_stdout("]\n");
    }
}

fn lint_program(
    p: Program&,
    entry: const u8[:],
    machine: bool,
    advice: bool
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
        if !p.sources[d.source].library {
            found.push(LintRow { d: d });
        }
    }
    if p.diagnostics.len == 0 {
        performance_checks(
            p,
            scopes,
            advice,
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
    print_lint(p, found, machine);
    if p.diagnostics.len > 0 { return 2; }
    return if warnings { 1 } else { 0 };
}
