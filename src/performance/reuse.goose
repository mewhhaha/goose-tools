// Scalar facts and replacements for the pinned byte queries. No expression
// is moved across a branch or evaluated earlier than it was in the input.
import performance.queries;
import performance.flow;

// Only accept checked, inferred single-name declarations. Neither a type
// conversion nor a discarded or shadowed binding is a usable fact.
fn perf_let(p: const Program&, n: Node) -> bool {
    return n.kind == N_VARIABLE &&
        n.token > 0 &&
        n.right >= 0 &&
        n.symbol >= 0 &&
        n.left < 0 &&
        n.first < 0 &&
        p.nodes[n.right].next < 0 &&
        n.type_id == p.nodes[n.right].type_id &&
        p.symbols[n.symbol].flags == 0 &&
        (n.flags & (F_CHECKED | F_VAR | F_CONST | F_SYNTHETIC | F_REFERENCE | F_REUSABLE | F_MULTI | F_LINEAR_MOVE | F_DISPATCH)) == F_CHECKED &&
        !token_is(p, n.token, "_");
}

// A fact belongs to one contiguous stretch of the same block. The test
// codes distinguish an index, a membership predicate and an offset-zero
// predicate. Negative predicates invert their corresponding result.
let PERF_HIT: i64 = 1;
let PERF_HEAD: i64 = 2;

struct PerfQuery {
    call: i64 = -1,
    binding: i64 = -1,
    name: const u8[:] = "",
    test: i64 = 0,
    last: i64 = -1,
}

fn perf_index_test(p: const Program&, n: Node) -> i64 {
    if n.kind != N_BINARY ||
        n.type_id != TYPE_BOOL ||
        n.left < 0 ||
        p.nodes[n.left].type_id != TYPE_I64 ||
        n.right < 0 ||
        p.nodes[n.right].type_id != TYPE_I64 ||
        (n.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != (F_CHECKED | F_REACHABLE) {
        return 0;
    }
    let rhs = p.nodes[n.right];
    if rhs.kind == N_INTEGER && rhs.integer == 0 {
        if n.integer == T_GTEQ { return PERF_HIT; }
        if n.integer == T_LT { return -PERF_HIT; }
        if n.integer == T_EQ { return PERF_HEAD; }
        if n.integer == T_NEQ { return -PERF_HEAD; }
    }
    if rhs.kind == N_UNARY &&
        rhs.integer == T_MINUS &&
        rhs.left >= 0 &&
        p.nodes[rhs.left].kind == N_INTEGER &&
        p.nodes[rhs.left].integer == 1 {
        if n.integer == T_NEQ || n.integer == T_GT { return PERF_HIT; }
        if n.integer == T_EQ || n.integer == T_LTEQ { return -PERF_HIT; }
    }
    return 0;
}

// Verify the exact span against checker tokens, including both arguments
// and any comparison. A comment or a newline inside the span vetoes it.
fn perf_plain_let(p: const Program&, n: Node) -> PerfQuery {
    let none = PerfQuery {};
    if !perf_let(p, n) { return none; }
    let k = n.token;
    let rhs = p.nodes[n.right];
    let test = perf_index_test(p, rhs);
    let id = if test == 0 { n.right } else { rhs.left };
    if !perf_call(p, id) { return none; }
    let call = p.nodes[id];
    let a = p.nodes[call.first];
    let two = a.next >= 0;
    if call.token != k + 2 ||
        a.token != k + 4 ||
        two &&
        p.nodes[a.next].token != k + 6 { return none; }
    let close = if two { k + 7 } else { k + 5 };
    var end = close;
    if test != 0 {
        if !two ||
            rhs.token != close + 1 ||
            p.nodes[rhs.right].token != close + 2 { return none; }
        end += if p.nodes[rhs.right].kind == N_UNARY { 3 } else { 2 };
    }
    if end + 1 >= p.tokens.len ||
        p.tokens[close].kind != T_RPAREN ||
        p.tokens[end + 1].kind != T_SEMI { return none; }
    let kinds = [
        T_LET,
        T_IDENT,
        T_ASSIGN,
        T_IDENT,
        T_LPAREN,
        T_IDENT,
        T_COMMA,
        T_IDENT
    ];
    for i in k - 1..end + 2 {
        let t = p.tokens[i];
        if t.source != p.tokens[k].source ||
            i < close &&
            t.kind != kinds[i - k + 1] { return none; }
        if i > k - 1 {
            let prev = p.tokens[i - 1];
            if prev.end > t.start { return none; }
            for c in p.text[prev.end..t.start] {
                if c != ' ' && c != '\t' { return none; }
            }
        }
    }
    if test != 0 &&
        (p.tokens[close + 1].kind != rhs.integer ||
            p.tokens[end].kind != T_INTLIT ||
            end == close + 3 &&
            p.tokens[close + 2].kind != T_MINUS) { return none; }
    return PerfQuery {
        call: id,
        binding: k,
        test: test,
        last: end
    };
}

// Values on either side of one of these statements still see identical
// inputs. Arithmetic, calls, conversion, mutable reads and dispatch stop
// the search. Even the accepted statements stay in their original order.
fn perf_quiet(p: const Program&, id: i64) -> bool {
    let n = p.nodes[id];
    if (n.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != (F_CHECKED | F_REACHABLE) {
        return false;
    }
    if perf_scalar(p, id) { return true; }
    return n.kind == N_BINARY &&
        n.type_id == TYPE_BOOL &&
        n.integer >= T_EQ &&
        n.integer <= T_GTEQ &&
        perf_scalar(p, n.left) &&
        perf_scalar(p, n.right);
}

fn perf_same_inputs(
    p: const Program&,
    a: Node,
    b: Node
) -> bool {
    var x = a.first;
    var y = b.first;
    while x >= 0 && y >= 0 {
        if p.nodes[x].symbol != p.nodes[y].symbol { return false; }
        x = p.nodes[x].next;
        y = p.nodes[y].next;
    }
    return x < 0 && y < 0;
}

// Classify a boolean by the fact it observes. This intentionally has
// no entry for rfind(...) == 0, which need not mean a prefix match.
fn perf_question(q: PerfQuery) -> const u8[:] {
    if q.name == "contains" { return "membership"; }
    if q.name == "starts_with" { return "prefix"; }
    if q.test == PERF_HIT || q.test == -PERF_HIT {
        return if q.name == "position" { "membership" } else { "occurrence" };
    }
    if q.test == PERF_HEAD || q.test == -PERF_HEAD {
        if q.name == "find" { return "prefix"; }
        if q.name == "position" { return "first-byte"; }
    }
    return "";
}

fn perf_boolean_pair(
    p: const Program&,
    first: PerfQuery,
    second: PerfQuery,
    rows: LintRow[>..]&
) -> bool {
    let kind = perf_question(first);
    if kind.len == 0 || kind != perf_question(second) { return false; }
    var rule: const u8[:] = "reuse-byte-test";
    var why: const u8[:] = "The search repeats a byte membership check on unchanged inputs. Reuse its boolean, inverted if the tests have opposite polarity.";
    if kind == "prefix" {
        rule = "reuse-prefix-test";
        why = "The second query retests the same prefix. A first match at offset zero means starts_with, even for an empty needle. Reuse the earlier boolean.";
    } else if kind == "occurrence" {
        rule = "reuse-search-hit";
        why = "A repeated subsequence search tests only for a match. Both directions return -1 exactly on a miss. Reuse the earlier boolean.";
    } else if kind == "first-byte" {
        why = "Two position scans test only the same first byte. Reuse the earlier boolean, inverted if the tests have opposite polarity.";
    }
    perf_note(
        p,
        rows,
        p.nodes[second.call].token,
        rule,
        why,
        false,
        first.binding,
        second.last,
        -1,
        (first.test < 0) != (second.test < 0)
    );
    return true;
}

// Return just one result per binding. Prefer the nearest valid fact.
// For integer -> integer reuse replace only the call. A different search
// direction is equivalent only under a hit test, never as an index.
fn perf_pair(
    p: const Program&,
    first: PerfQuery,
    second: PerfQuery,
    rows: LintRow[>..]&
) -> bool {
    let name = first.name;
    let next_name = second.name;
    let a = p.nodes[first.call];
    let b = p.nodes[second.call];
    let same = a.symbol == b.symbol && a.type_id == b.type_id;
    let reversed = same &&
        name == "compare" &&
        p.nodes[a.first].symbol != p.nodes[b.first].symbol &&
        p.nodes[a.first].symbol == p.nodes[p.nodes[b.first].next].symbol &&
        p.nodes[b.first].symbol == p.nodes[p.nodes[a.first].next].symbol;
    if !reversed && !perf_same_inputs(p, a, b) { return false; }
    if first.test != 0 || second.test != 0 && a.type_id == TYPE_BOOL {
        return perf_boolean_pair(
            p,
            first,
            second,
            rows
        );
    }
    if second.test != 0 && !same {
        let hit = second.test == PERF_HIT || second.test == -PERF_HIT;
        if !hit ||
            !(name == "find" &&
                next_name == "rfind" ||
                name == "rfind" &&
                next_name == "find") { return false; }
        perf_note(
            p,
            rows,
            b.token,
            "reuse-search-hit",
            "The opposite-direction byte search repeats a scan solely to test for a match. Both directions return -1 exactly on a miss. Test the earlier index.",
            false,
            first.binding,
            b.token + 5
        );
        return true;
    }
    if !same || reversed {
        var related: const u8[:] = "";
        var why: const u8[:] = "";
        if reversed {
            related = "reverse-comparison";
            why = "The second byte comparison reads the same parameters in reverse. The pinned comparator returns only -1, 0 or 1. Negate the earlier result.";
        } else if name == "find" && next_name == "starts_with" {
            related = "reuse-prefix";
            why = "The prefix check compares the same bytes just searched by find. Test the earlier index for zero, including the empty needle.";
        } else if name == "rfind" && next_name == "ends_with" {
            related = "reuse-suffix";
            why = "The suffix check compares the same bytes just searched by rfind. Test whether a successful match ends at the input length.";
        } else if name == "position" && next_name == "contains" {
            related = "reuse-membership";
            why = "The membership test searches again for the same byte as position. Test the earlier index for a nonnegative result.";
        } else { return false; }
        perf_note(
            p,
            rows,
            b.token,
            related,
            why,
            false,
            first.binding,
            second.last,
            second.call
        );
        return true;
    }
    var rule: const u8[:] = "duplicate-scan";
    var detail: const u8[:] = "Immutable bindings run the same byte search on the same parameters twice. Reuse the earlier i64 result.";
    if name == "contains" {
        rule = "duplicate-membership";
        detail = "Immutable bindings search for the same byte in the same parameter twice. Reuse the earlier boolean.";
    } else if name == "starts_with" || name == "ends_with" {
        rule = "duplicate-boundary";
        detail = "Immutable bindings compare the same byte boundary twice with unchanged parameters. Reuse the earlier boolean.";
    } else if name == "sum" || name == "min" || name == "max" {
        rule = "duplicate-reduction";
        detail = "Immutable bindings repeat the same full byte reduction on an unchanged parameter. Reuse the earlier u8 result.";
    } else if name == "hash" {
        rule = "duplicate-hash";
        detail = "Immutable bindings compute the same byte hash twice on an unchanged parameter. Reuse the earlier u64 result.";
    } else if name == "compare" {
        rule = "duplicate-comparison";
        detail = "Immutable bindings repeat the same lexicographic byte comparison on unchanged parameters. Reuse the earlier i64 result.";
    }
    perf_note(
        p,
        rows,
        b.token,
        rule,
        detail,
        false,
        first.binding,
        if second.test == 0 { second.last } else { b.token + 5 }
    );
    return true;
}

// Scan a bounded window, always within the same live list of statements.
// A barrier clears all facts. Keep the nearest eight declarations only,
// including harmless scalar gaps, so a long straight-line block is linear.
fn perf_bindings(
    p: Program&,
    scopes: const Scopes&,
    lib: i64,
    owner: i64,
    body: Node,
    c: Checker&,
    seen: u8[:],
    past: PerfQuery[>..]&,
    rows: LintRow[>..]&
) {
    past.clear();
    var at = body.first;
    var pos = 0;
    while at >= 0 {
        let n = p.nodes[at];
        if perf_stops(p, c, at) { return; }
        at = n.next;
        if !perf_let(p, n) ||
            seen[n.token] != 1 ||
            n.scope < 0 ||
            n.scope >= scopes.functions.len ||
            scopes.functions[n.scope] != owner {
            past.clear();
            pos = 0;
            continue;
        }
        var q = perf_plain_let(p, n);
        if q.call >= 0 &&
            seen[p.nodes[q.call].token] == 1 &&
            seen[p.nodes[n.right].token] == 1 {
            q.name = perf_query(
                p,
                scopes,
                lib,
                q.call,
                owner
            );
            if q.test != 0 &&
                q.name != "position" &&
                q.name != "find" &&
                q.name != "rfind" {
                q.name = "";
            }
        }
        if q.name.len == 0 && !perf_quiet(p, n.right) {
            past.clear();
            pos = 0;
            continue;
        }
        // A later let may hide a previous result even when the new
        // declaration is itself eligible for a different replacement.
        for prev in past {
            if prev.binding >= 0 &&
                token_text(p, prev.binding) == token_text(
                    p,
                    n.token
                ) {
                past.clear();
                pos = 0;
                break;
            }
        }
        let count = rows.len;
        for offset in past.len {
            let prev = past[(pos + past.len - 1 - offset) % past.len];
            if q.name.len > 0 && prev.name.len > 0 && perf_pair(
                p,
                prev,
                q,
                rows
            ) {
                rows[rows.len - 1].evidence = PerfEvidence {
                    token: prev.binding,
                    fact: "earlier result",
                    input: p.nodes[prev.call].first
                };
                break;
            }
        }
        if q.test != 0 && q.name.len > 0 {
            if rows.len == count &&
                q.name == "position" &&
                (q.test == PERF_HEAD ||
                    q.test == -PERF_HEAD) {
                let b = p.nodes[q.call];
                perf_note(
                    p,
                    rows,
                    b.token,
                    "first-byte-test",
                    "position can visit every byte even though only offset zero is tested. Check the length and compare just the first byte on a nonempty slice.",
                    false,
                    p.nodes[b.first].token,
                    q.last,
                    n.right
                );
            }
            if rows.len > count {
                // This comparison now has a stronger diagnosis. Don't also
                // offer the weaker prefix-search or first-byte-search hint.
                seen[p.nodes[n.right].token] = 3;
            }
        }
        if past.len < 8 {
            past.push(q);
        } else {
            past[pos] = q;
        }
        pos = (pos + 1) % 8;
    }
}

// Replace a complete initializer, or just its call with a checked scalar
// identifier. No operator can capture an expression outside the range.
fn perf_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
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
    if row.rule == "resize-zero" {
        out.append("clear()");
        return;
    }
    if row.rule == "guarded-pop" {
        format(
            out,
            "pop_n(",
            name,
            ")"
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
