// Emit rule descriptions from the same tables that reviewers read.
// Both files are embedded at build time. Normal linting never parses them.
import std;
import os;
import fmt;
import lsp.text;

const LINT_GUIDE: const u8[:] = embed_file("../PERFORMANCE.md");
const LINT_README: const u8[:] = embed_file("../README.md");

struct LintRule {
    id: const u8[:],
    category: const u8[:],
    severity: const u8[:],
    description: const u8[:],
    change: const u8[:],
    cost: const u8[:],
}

fn lint_table(
    text: const u8[:],
    compiler: bool,
    rules: LintRule[>..]&
) -> bool {
    var start = 0;
    var active = false;
    var advice = false;
    for c, i in text {
        if c != '\n' { continue; }
        let line = text[start..i];
        start = i + 1;
        if starts_with(line, "## ") {
            advice = !compiler && line == "## Opt-in suggestions";
            active = if compiler { line == "## Linter" } else {
                line == "## Default warnings" || advice
            };
            continue;
        }
        if !active || !starts_with(line, "| `") { continue; }
        if line.len < 10 || !ends_with(line, " |") { return false; }
        let id, rest, named = split_once(line[3..line.len - 2], "` | ");
        if !named || id.len == 0 || rest.len == 0 { return false; }
        let detail, extra, split_here = split_once(rest, " | ");
        if split_here != (!compiler && !advice) { return false; }
        let action, cost, has_cost = split_once(extra, " | ");
        if has_cost != split_here ||
            has_cost &&
            (action.len == 0 || cost.len == 0 || find(cost, " | ") >= 0) {
            return false;
        }
        rules.push(LintRule {
            id: id,
            category: if compiler { "compiler" } else { "performance" },
            severity: if advice { "advice" } else if id == "goose-error" { "error" } else {
                "warning"
            },
            description: if split_here { detail } else { rest },
            change: if split_here { action } else { "" },
            cost: if has_cost { cost } else { "" }
        });
    }
    return true;
}

fn lint_rules(rules: LintRule[>..]&) -> bool {
    if !lint_table(LINT_README, true, rules) ||
        !lint_table(LINT_GUIDE, false, rules) ||
        rules.len == 0 { return false; }
    sort(rules) { a, b =>
        compare(a.id, b.id) < 0
    };
    for i in 1..rules.len {
        if rules[i - 1].id == rules[i].id { return false; }
    }
    return true;
}

fn lint_describe(
    out: u8[>..]&,
    rule: LintRule,
    json: bool,
    one: bool
) {
    if json {
        out.append("{\"rule\":");
        put_string(out, rule.id);
        format(
            out,
            ",\"category\":\"",
            rule.category,
            "\",\"severity\":\"",
            rule.severity,
            "\",\"enabledByDefault\":",
            rule.severity != "advice",
            ",\"canFix\":",
            rule.change.len > 0,
            ",\"description\":"
        );
        put_string(out, rule.description);
        if rule.change.len > 0 {
            out.append(",\"suggestion\":");
            put_string(out, rule.change);
            out.append(",\"costGuard\":");
            put_string(out, rule.cost);
        }
        out.push('}');
    } else {
        format(
            out,
            rule.id,
            "  ",
            rule.severity,
            "  ",
            rule.category,
            "\n"
        );
        if !one { return; }
        format(out, rule.description, "\n");
        if rule.change.len > 0 {
            format(
                out,
                rule.change,
                "\n",
                rule.cost,
                "\nEdits require a successful combined type and lifetime recheck. Preview with --diff.\n",
                "Use --explain-skipped for local evidence. To measure a trusted benchmark, run goose-tools verify-gain.\n"
            );
        } else if rule.severity == "advice" {
            out.append(
                "Opt in with --advice. Measure on your own input. This rule never offers an edit or fails a check.\n"
            );
        } else {
            out.append(
                "Reported by the Goose front end. The lint command does not offer a replacement.\n"
            );
        }
    }
}

fn lint_catalogue(json: bool, name: const u8[:]) -> i64 {
    var rules: LintRule[>..] = [];
    if !lint_rules(rules) {
        fmt_error("goose-tools lint: invalid embedded rule table");
        return 2;
    }
    var out: u8[>..] = [];
    let one = name.len > 0;
    if json && !one {
        out.push('[');
    }
    for rule, i in rules {
        if one && rule.id != name { continue; }
        if json && !one && i > 0 {
            out.push(',');
        }
        lint_describe(
            out,
            rule,
            json,
            one
        );
    }
    if one && out.len == 0 {
        fmt_error("goose-tools lint: unknown rule ", name, ". See --list-rules.");
        return 2;
    }
    if json && !one {
        out.push(']');
    }
    if json {
        out.push('\n');
    }
    write_stdout(out);
    return 0;
}
