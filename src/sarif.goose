// OASIS SARIF 2.1.0 for CI. Reuse the editor's UTF-16 conversion and URI
// escaping. Results and edit eligibility come from the normal lint pass.
import std;
import os;
import fmt;
import paths;
import version;
import catalogue;
import lsp.analysis;
import lsp.text;
import performance.edits;
import lint_evidence;

fn sarif_level(severity: const u8[:]) -> const u8[:] {
    return if severity == "advice" { "note" } else { severity };
}

fn sarif_rule(out: u8[>..]&, rule: LintRule) {
    out.append("{\"id\":");
    put_string(out, rule.id);
    out.append(",\"shortDescription\":{\"text\":");
    put_string(out, rule.description);
    format(
        out,
        "},\"defaultConfiguration\":{\"level\":\"",
        sarif_level(rule.severity),
        "\"},\"properties\":{\"tags\":[\"",
        rule.category,
        "\"]}"
    );
    if rule.change.len > 0 {
        out.append(",\"help\":{\"text\":");
        put_string(out, rule.change);
        out.push('}');
    }
    out.push('}');
}

fn sarif_region(
    out: u8[>..]&,
    c: LineCursor&,
    start: i64,
    end: i64
) {
    let a = seek_column(c, start);
    format(
        out,
        "{\"startLine\":",
        c.line + 1,
        ",\"startColumn\":",
        a + 1
    );
    let b = seek_column(c, end);
    format(
        out,
        ",\"endLine\":",
        c.line + 1,
        ",\"endColumn\":",
        b + 1,
        "}"
    );
}

fn sarif_artifact(
    p: const Program&,
    source: i64,
    prefix: const u8[:],
    out: u8[>..]&
) {
    var uri: u8[>..] = [];
    path_uri(source_path(p, source), uri);
    let start = if starts_with(uri, prefix) { prefix.len } else { 0 };
    out.append("{\"uri\":");
    put_string(out, uri[start..]);
    out.push('}');
}

fn sarif_result(
    p: const Program&,
    out: u8[>..]&,
    row: LintRow,
    artifact: const u8[:],
    prefix: const u8[:],
    c: LineCursor&
) {
    let d = row.d;
    let level = if row.advice { "note" } else if d.severity == 0 { "warning" } else {
        "error"
    };
    var region: u8[>..] = [];
    sarif_region(
        region,
        c,
        d.start,
        d.end
    );
    out.append("{\"ruleId\":");
    put_string(out, row.rule);
    format(
        out,
        ",\"level\":\"",
        level,
        "\",\"message\":{\"text\":"
    );
    put_string(out, row.detail);
    format(
        out,
        "},\"locations\":[{\"physicalLocation\":{\"artifactLocation\":",
        artifact,
        ",\"region\":",
        region,
        "}}]"
    );
    let proof = lint_support(p, row);
    if proof >= 0 {
        let t = p.tokens[proof];
        let base = p.sources[d.source].text_start;
        out.append(",\"relatedLocations\":[{\"id\":1,\"message\":{\"text\":");
        put_string(out, row.evidence.fact);
        format(
            out,
            "},\"physicalLocation\":{\"artifactLocation\":",
            artifact,
            ",\"region\":"
        );
        sarif_region(
            out,
            c,
            t.start - base,
            t.end - base
        );
        let blocker = lint_blocker(p, row);
        if blocker >= 0 {
            let at = p.tokens[blocker];
            let offset = p.sources[at.source].text_start;
            var cursor = LineCursor { text: source_text(p, at.source) };
            out.append("}},{\"id\":2,\"message\":{\"text\":");
            put_string(out, row.evidence.skipped);
            out.append("},\"physicalLocation\":{\"artifactLocation\":");
            sarif_artifact(p, at.source, prefix, out);
            out.append(",\"region\":");
            sarif_region(out, cursor, at.start - offset, at.end - offset);
        }
        out.append("}}],\"properties\":{\"evidence\":{\"fact\":");
        put_string(out, row.evidence.fact);
        lint_json_facts(p, row, out);
        out.append("}}");
    }
    if row.reuse >= 0 {
        var replacement: u8[>..] = [];
        perf_replacement(p, row, replacement);
        format(
            out,
            ",\"fixes\":[{\"description\":{\"text\":\"Apply ",
            row.rule,
            "\"},\"artifactChanges\":[{\"artifactLocation\":",
            artifact,
            ",\"replacements\":[{\"deletedRegion\":",
            region,
            ",\"insertedContent\":{\"text\":"
        );
        put_string(out, replacement);
        out.append("}}]}]}]");
    }
    out.push('}');
}

fn print_sarif(p: const Program&, rows: const LintRow[:]) -> bool {
    var rules: LintRule[>..] = [];
    if !lint_rules(rules) {
        fmt_error("goose-tools lint: invalid embedded rule table");
        return false;
    }
    utf8_columns = false;
    var out: u8[>..] = [];
    out.append(
        "{\"$schema\":\"https://json.schemastore.org/sarif-2.1.0.json\",\"version\":\"2.1.0\",\"runs\":[{\"columnKind\":\"utf16CodeUnits\",\"tool\":{\"driver\":{\"name\":\"goose-tools\",\"version\":"
    );
    put_string(out, VERSION);
    out.append(",\"rules\":[");
    for rule, i in rules {
        if i > 0 {
            out.push(',');
        }
        sarif_rule(out, rule);
    }
    out.append("]}},\"results\":[");
    write_stdout(out);
    var root: u8[>..] = [];
    var prefix: u8[>..] = [];
    if absolute_path(".", root) {
        path_uri(root, prefix);
        if prefix[prefix.len - 1] != '/' {
            prefix.push('/');
        }
    }
    var artifact: u8[>..] = [];
    var source = -1;
    var c = LineCursor { text: "" };
    for row, i in rows {
        if row.d.source != source {
            source = row.d.source;
            c = LineCursor { text: source_text(p, source) };
            artifact.clear();
            sarif_artifact(p, source, prefix, artifact);
        }
        out.clear();
        if i > 0 {
            out.push(',');
        }
        sarif_result(
            p,
            out,
            row,
            artifact,
            prefix,
            c
        );
        write_stdout(out);
    }
    write_stdout("]}]}\n");
    return true;
}
