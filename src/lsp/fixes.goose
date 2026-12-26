// Quick fixes: the edits that a diagnostic's message asks for.
import std;
import lsp.analysis;
import lsp.describe;
import lsp.lookup;
import lsp.modules;
import lsp.text;
import syntax.parser;

struct Edit {
    start: i64,
    end: i64,
    text: PathSpan
}

root struct Fix {
    text: u8[>..] = [],
    edits: Edit[>..] = [],
    title: u8[>..] = []
}

fn clear_fix(f: Fix&) {
    f.text.clear();
    f.edits.clear();
    f.title.clear();
}

fn add_edit(
    f: Fix&,
    start: i64,
    end: i64,
    text: const u8[:]
) {
    let at = f.text.len;
    f.text.append(text);
    f.edits.push(Edit {
        start: start,
        end: end,
        text: PathSpan {
            start: at,
            end: f.text.len
        }
    });
}

fn token_from(l: const syn::Lexed&, offset: i64) -> i64 {
    var lo = 0;
    var hi = l.toks.len - 1;
    while lo < hi {
        let mid = (lo + hi) / 2;
        if l.toks[mid].start < offset {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

// The part of `message` between the first two backquotes after `mark`.
fn quoted(message: const u8[:], mark: const u8[:]) -> const u8[:] {
    let at = find(message, mark);
    if at < 0 { return ""; }
    var from = at + mark.len;
    while from < message.len && message[from] != '`' {
        from++;
    }
    var to = from + 1;
    while to < message.len && message[to] != '`' {
        to++;
    }
    return if to < message.len {
        message[from + 1..to]
    } else { "" };
}

fn closes(k: i64) -> bool {
    return k == syn::T_RPAREN || k == syn::T_RBRACKET || k == syn::T_RCURLY;
}

fn opens(k: i64) -> bool {
    return k == syn::T_LPAREN || k == syn::T_LBRACKET || k == syn::T_LCURLY;
}

// Takes away the cast whose `as` is at `start`, and brackets around it that
// then hold a single operand.
fn drop_cast(
    text: const u8[:],
    l: const syn::Lexed&,
    start: i64,
    f: Fix&
) -> bool {
    let at = token_from(l, start);
    if at == 0 || l.toks[at].kind != syn::T_AS || l.toks[at].start != start {
        return false;
    }
    var to = at + 1;
    if l.toks[to].kind == syn::T_NOT {
        to++;
    }
    if l.toks[to].kind < syn::T_BOOL || l.toks[to].kind > syn::T_F64 { return false; }
    var open = at - 1;
    if l.toks[to + 1].kind == syn::T_RPAREN {
        // Back over names, members, calls and indexes.
        var depth = 0;
        while open > 0 {
            let k = l.toks[open].kind;
            if closes(k) {
                depth++;
            }
            else if opens(k) {
                if depth == 0 { break; }
                depth--;
            }
            else if depth == 0 &&
                k != syn::T_IDENT &&
                k != syn::T_DOT &&
                k != syn::T_COLONCOLON &&
                k != syn::T_INT &&
                k != syn::T_SELF { break; }
            open--;
        }
        let before = if open > 0 {
            l.toks[open - 1].kind as i64
        } else { syn::T_EOF };
        let called = before == syn::T_IDENT ||
            closes(before) ||
            before == syn::T_GT ||
            before == syn::T_DOT ||
            before == syn::T_SELF ||
            (before >= syn::T_IMPORT &&
                l.toks[open - 1].end == l.toks[open].start);
        if l.toks[open].kind == syn::T_LPAREN && !called {
            add_edit(
                f,
                l.toks[open].start,
                l.toks[open].end,
                ""
            );
        } else {
            open = -1;
        }
    } else {
        open = -1;
    }
    add_edit(
        f,
        l.toks[at - 1].end,
        if open >= 0 { l.toks[to + 1].end } else { l.toks[to].end },
        ""
    );
    return true;
}

// Adds the arms that the match at token `at` lacks, by what `message` says.
fn add_arms(
    text: const u8[:],
    l: const syn::Lexed&,
    at: i64,
    message: const u8[:],
    f: Fix&
) -> bool {
    if l.toks[at].kind != syn::T_MATCH { return false; }
    var names: u8[>..] = [];
    var count = 0;
    let mark = "missing variant(s): ";
    let from = find(message, mark);
    if from >= 0 && find(message, ", ... (") < 0 {
        var inside = false;
        for c in message[from + mark.len..] {
            if c == '\n' { break; }
            if c == '`' {
                inside = !inside;
                if !inside {
                    names.push('\n');
                    count++;
                }
            }
            else if inside {
                names.push(c);
            }
        }
    } else {
        names.append("_\n");
        count = 1;
    }
    // The braces of the arms are the first outside the matched value's.
    var open = at + 1;
    var depth = 0;
    while l.toks[open].kind != syn::T_EOF &&
        !(depth == 0 &&
            l.toks[open].kind == syn::T_LCURLY) {
        if opens(l.toks[open].kind) {
            depth++;
        } else if closes(l.toks[open].kind) {
            depth--;
        }
        open++;
    }
    var close = open + 1;
    depth = 0;
    while l.toks[close].kind != syn::T_EOF &&
        !(depth == 0 &&
            l.toks[close].kind == syn::T_RCURLY) {
        if opens(l.toks[close].kind) {
            depth++;
        } else if closes(l.toks[close].kind) {
            depth--;
        }
        close++;
    }
    if l.toks[close].kind == syn::T_EOF { return false; }
    let lines = syn::line_of(l, l.toks[open].start) != syn::line_of(
        l,
        l.toks[close].start
    ) ||
        close == open + 1;
    let last = l.toks[close - 1];
    let comma = last.kind != syn::T_COMMA && close > open + 1;
    var arms: u8[>..] = [];
    // After a bare `return` or `break` a comma would go on with its values.
    if comma {
        var first = close - 1;
        depth = 0;
        while first > open &&
            !(depth == 0 &&
                l.toks[first].kind == syn::T_FATARROW) {
            if closes(l.toks[first].kind) {
                depth++;
            } else if opens(l.toks[first].kind) {
                depth--;
            }
            first--;
        }
        let k = l.toks[first + 1].kind;
        if first > open && (k == syn::T_RETURN || k == syn::T_BREAK) {
            add_edit(
                f,
                l.toks[first + 1].start,
                l.toks[first + 1].start,
                "{ "
            );
            if lines {
                add_edit(
                    f,
                    last.end,
                    last.end,
                    "; }"
                );
            } else {
                arms.append("; }");
            }
        }
    }
    if comma {
        if lines {
            add_edit(
                f,
                last.end,
                last.end,
                ","
            );
        } else {
            arms.push(',');
        }
    }
    var indent = l.lines[syn::line_of(l, l.toks[at].start)] as i64;
    let line = indent;
    while text[indent] == ' ' || text[indent] == '\t' {
        indent++;
    }
    var start = 0;
    for c, i in names {
        if c != '\n' { continue; }
        if lines {
            arms.append(text[line..indent]);
            arms.append("    ");
        } else if start > 0 || close > open + 1 {
            arms.push(' ');
        }
        format(arms, names[start..i], " => {}");
        if lines {
            arms.append(",\n");
        } else if i + 1 < names.len {
            arms.push(',');
        }
        start = i + 1;
    }
    if lines && close == open + 1 {
        add_edit(
            f,
            l.toks[open].end,
            l.toks[close].start,
            str("\n", arms, text[line..indent])
        );
    } else if lines {
        // On lines of their own before the closing brace's, or before the
        // brace where an arm ends on its line.
        let brace = l.lines[syn::line_of(l, l.toks[close].start)] as i64;
        if last.end <= brace {
            add_edit(
                f,
                brace,
                brace,
                arms
            );
        }
        else {
            var from = l.toks[close].start as i64;
            while text[from - 1] == ' ' || text[from - 1] == '\t' {
                from--;
            }
            add_edit(
                f,
                from,
                l.toks[close].start,
                str("\n", arms, text[line..indent])
            );
        }
    } else {
        add_edit(
            f,
            last.end,
            last.end,
            arms
        );
    }
    format(
        f.title,
        if count == 1 {
            "Add the missing arm"
        } else {
            "Add the missing arms"
        }
    );
    return true;
}

// Fills `f` with what puts right the diagnostic at start..end of `source`,
// whose text is `text`. False if its message suggests nothing.
fn suggest_fix(
    p: const Program&,
    source: i64,
    text: const u8[:],
    l: const syn::Lexed&,
    start: i64,
    end: i64,
    message: const u8[:],
    f: Fix&
) -> bool {
    clear_fix(f);
    let at = token_from(l, start);
    let word = text[l.toks[at].start..l.toks[at].end];
    if is_redundant_cast(message) {
        f.title.append("Remove the redundant cast");
        return drop_cast(
            text,
            l,
            start,
            f
        );
    }
    if is_redundant_reference(message) {
        var amp = at;
        if l.toks[amp].kind != syn::T_BITAND && amp > 0 {
            amp--;
        }
        if l.toks[amp].kind != syn::T_BITAND { return false; }
        f.title.append("Remove the redundant &");
        add_edit(
            f,
            l.toks[amp].start,
            l.toks[amp].end,
            ""
        );
        return true;
    }
    if starts_with(message, "match does not cover every possible value") {
        return add_arms(
            text,
            l,
            at,
            message,
            f
        );
    }
    if starts_with(message, "let binding cannot be assigned again") {
        let token = token_at(p, source, start);
        let target = if token >= 0 {
            resolve_token(p, token)
        } else { NO_TARGET };
        if target.token < 0 ||
            target.source != source ||
            token_kind(
                p,
                target.token - 1
            ) != T_LET { return false; }
        let let_token = p.tokens[target.token - 1];
        let base = p.sources[source].text_start;
        format(
            f.title,
            "Declare `",
            word,
            "` with var"
        );
        add_edit(
            f,
            let_token.start - base,
            let_token.end - base,
            "var"
        );
        return true;
    }
    let name = quoted(message, "did you mean ");
    if name.len > 0 && l.toks[at].kind == syn::T_IDENT {
        format(
            f.title,
            "Change to `",
            name,
            "`"
        );
        add_edit(
            f,
            l.toks[at].start,
            l.toks[at].end,
            name
        );
        return true;
    }
    return false;
}

// Whether the diagnostic is of a name that nothing in the program declares.
fn lacks_name(message: const u8[:]) -> bool {
    return starts_with(message, "unknown name `") ||
        starts_with(
            message,
            "unknown type: "
        ) ||
        find(message, "note: no function named `") >= 0;
}

// Every redundant cast in `starts`, but one a statement: each is redundant
// only as long as the others beside it stand.
fn drop_casts(
    text: const u8[:],
    l: const syn::Lexed&,
    starts: const i64[:],
    f: Fix&
) -> i64 {
    clear_fix(f);
    var count = 0;
    var last = -1;
    for s in starts {
        if s <= last { continue; }
        var end = token_from(l, s);
        if !drop_cast(
            text,
            l,
            s,
            f
        ) { continue; }
        count++;
        while l.toks[end].kind != syn::T_EOF &&
            l.toks[end].kind != syn::T_SEMI &&
            l.toks[end].kind != syn::T_LCURLY &&
            l.toks[end].kind != syn::T_RCURLY {
            end++;
        }
        last = l.toks[end].start;
    }
    return count;
}
