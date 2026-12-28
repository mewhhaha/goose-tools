// Scalar facts and replacements for the pinned byte queries. No expression
// is moved across a branch or evaluated earlier than it was in the input.
import performance.queries;
import performance.heads;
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

struct PerfQuery {
    call: i64 = -1,
    binding: i64 = -1,
    name: const u8[:] = "",
    test: i64 = 0,
    last: i64 = -1,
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
    b: Node,
    returns: bool
) -> bool {
    var x = a.first;
    var y = b.first;
    while x >= 0 && y >= 0 {
        if !perf_same_input(p, x, y, returns) { return false; }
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

// When find(...) == 0 comes first, reusing that result can keep
// the expensive search and drop the cheap test. Keep the actual
// boundary call instead. Both inferred lets must be adjacent in the
// same live block, with the very same symbols in both argument slots.
// The first binding is the only name introduced between the calls.
fn perf_keep_boundary(
    p: const Program&,
    first: PerfQuery,
    second: PerfQuery,
    rows: LintRow[>..]&
) -> bool {
    if first.name != "find" ||
        second.name != "starts_with" ||
        second.binding != first.last + 3 ||
        first.last != first.binding + 9 ||
        token_is(p, first.binding, "starts_with") ||
        rows.len == 0 { return false; }
    var pair = rows[rows.len - 1];
    if pair.rule != "prefix-test" || pair.evidence.query != first.call {
        return false;
    }
    let a = p.nodes[first.call];
    let b = p.nodes[second.call];
    if !token_is(p, b.token, "starts_with") ||
        p.tokens[a.token].source != p.tokens[b.token].source ||
        p.tokens[first.last].end > p.tokens[b.token].start ||
        p.nodes[a.first].symbol != p.nodes[b.first].symbol ||
        p.nodes[p.nodes[a.first].next].symbol != p.nodes[p.nodes[b.first].next].symbol {
        return false;
    }
    // Own the entire pair with one replacement. Never offer an edit to
    // either initializer separately within this range.
    pair.rule = "reuse-prefix-test";
    pair.detail = "Only offset zero matters. The next binding already tests that exact prefix. Keep one starts_with call and reuse its boolean instead of scanning for an index.";
    pair.d.end = p.tokens[second.last].end;
    pair.reuse = first.binding;
    pair.expression = second.call;
    pair.negate = first.test < 0;
    rows[rows.len - 1] = pair;
    return true;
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
        if perf_keep_boundary(p, first, second, rows) { return true; }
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
        !perf_same_input(p, a.first, b.first) &&
        perf_same_input(p, a.first, p.nodes[b.first].next) &&
        perf_same_input(p, b.first, p.nodes[a.first].next);
    if !reversed && !perf_same_inputs(p, a, b, same && name == "hash") { return false; }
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
            why = "The second byte comparison reads the same bytes in reverse. The pinned comparator returns only -1, 0 or 1. Negate the earlier result.";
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
    var detail: const u8[:] = "Immutable bindings run the same byte search on unchanged input twice. Reuse the earlier i64 result.";
    if name == "contains" {
        rule = "duplicate-membership";
        detail = "Immutable bindings search for the same byte in the same range twice. Reuse the earlier boolean.";
    } else if name == "starts_with" || name == "ends_with" {
        rule = "duplicate-boundary";
        detail = "Immutable bindings compare the same byte boundary twice with unchanged inputs. Reuse the earlier boolean.";
    } else if name == "sum" || name == "min" || name == "max" {
        rule = "duplicate-reduction";
        detail = "Immutable bindings repeat the same full byte reduction on an unchanged range. Reuse the earlier u8 result.";
    } else if name == "hash" {
        rule = "duplicate-hash";
        detail = "Immutable bindings compute the same byte hash twice on an unchanged range. Reuse the earlier u64 result.";
    } else if name == "compare" {
        rule = "duplicate-comparison";
        detail = "Immutable bindings repeat the same lexicographic byte comparison on unchanged ranges. Reuse the earlier i64 result.";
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

// Only long duplicate hashes have cost data for keeping a result live
// across forwarding calls or projections of saved return values.
// Retain all binding names for shadowing.
fn perf_keep_hashes(past: PerfQuery[>..]&) {
    for &earlier in past {
        if earlier.name != "hash" { earlier.name = ""; }
    }
}

fn perf_store_window(
    p: const Program&,
    id: i64,
    owner: i64,
    past: PerfQuery[>..]&
) -> bool {
    if perf_plain_store(p, id) { return true; }
    if !perf_call(p, id) { return false; }
    var path = PerfPath {};
    if perf_store_helper(p, id, owner, path) < 0 { return false; }
    if path.count > 1 { perf_keep_hashes(past); }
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
        let current = at;
        at = n.next;
        if past.len > 0 &&
            n.token >= 0 &&
            seen[n.token] == 1 &&
            perf_store_window(p, current, owner, past) {
            if past.len < 8 {
                past.push(PerfQuery {});
            } else {
                past[pos] = PerfQuery {};
            }
            pos = (pos + 1) % 8;
            continue;
        }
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
                owner,
                true
            );
            if q.test != 0 &&
                q.name != "position" &&
                q.name != "find" &&
                q.name != "rfind" {
                q.name = "";
            }
        }
        if q.name.len == 0 && !perf_quiet(p, n.right) {
            let view = perf_view(p, n.right, owner, true);
            if view.root < 0 {
                past.clear();
                pos = 0;
                continue;
            }
            if view.returned >= 0 { perf_keep_hashes(past); }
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
                var via_view = false;
                for call in [prev.call, q.call] {
                    var arg = p.nodes[call].first;
                    while arg >= 0 {
                        if p.symbols[p.nodes[arg].symbol].flags != S_PARAMETER { via_view = true; }
                        arg = p.nodes[arg].next;
                    }
                }
                let combined = rows[rows.len - 1].rule == "reuse-prefix-test" &&
                    rows[rows.len - 1].expression >= 0;
                rows[rows.len - 1].evidence = PerfEvidence {
                    token: prev.binding,
                    fact: if combined {
                        "same prefix predicate in consecutive bindings"
                    } else { "earlier result" },
                    input: p.nodes[prev.call].first,
                    search_direction: if combined || prev.name == q.name { 0 }
                    else if prev.name == "find" { 1 }
                    else if prev.name == "rfind" { -1 }
                    else { 0 },
                    ownership: if via_view { "identical checked byte ranges" } else { "" },
                    query: prev.call,
                    also: q.call,
                    extremum: prev.name == "min" || prev.name == "max"
                };
                break;
            }
        }
        if q.test != 0 && q.name.len > 0 {
            if rows.len == count && (q.test == PERF_HEAD || q.test == -PERF_HEAD) {
                perf_head_note(
                    p,
                    q.name,
                    n.right,
                    rows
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
