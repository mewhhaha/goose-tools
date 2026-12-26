// A closed set of byte queries in the pinned standard library. The
// checker's effect summaries are a veto only. They are not a purity oracle.
import performance.facts;

// The only callback allowed in a rewrite is the pinned contains
// predicate. It compares one byte with its own immutable byte needle.
fn perf_membership(
    p: const Program&,
    lib: i64,
    id: i64
) -> bool {
    let f = p.nodes[id];
    if f.first < 0 ||
        f.right < 0 ||
        f.symbol < 0 ||
        p.nodes[f.first].next >= 0 { return false; }
    let owner = p.symbols[f.symbol].owner;
    if owner < 0 { return false; }
    let outer = p.nodes[owner];
    if outer.token < 0 || p.tokens[outer.token].source != lib || !token_is(
        p,
        outer.token,
        "contains"
    ) || outer.first < 0 { return false; }
    let needle = p.nodes[outer.first].next;
    let capture = node_captures(p, id);
    if capture < 0 ||
        needle < 0 ||
        p.nodes[capture].next >= 0 ||
        p.nodes[capture].symbol != p.nodes[needle].symbol { return false; }
    let body = p.nodes[f.right];
    if body.first < 0 || body.right >= 0 { return false; }
    let ret = p.nodes[body.first];
    if ret.kind != N_RETURN ||
        ret.first < 0 ||
        ret.next >= 0 ||
        ret.symbol != f.symbol { return false; }
    let cmp = p.nodes[ret.first];
    if cmp.kind != N_BINARY ||
        cmp.integer != T_EQ ||
        cmp.next >= 0 ||
        cmp.left < 0 ||
        cmp.right < 0 ||
        (cmp.flags & F_DISPATCH) != 0 ||
        p.nodes[cmp.left].type_id != TYPE_U8 ||
        p.nodes[cmp.right].type_id != TYPE_U8 { return false; }
    let arg = perf_unwrap(p, cmp.left);
    return arg >= 0 &&
        p.nodes[arg].kind == N_NAME &&
        p.nodes[arg].symbol == p.nodes[f.first].symbol &&
        p.nodes[cmp.right].kind == N_NAME &&
        p.nodes[cmp.right].symbol == p.nodes[needle].symbol;
}

// Check the actual helper graph too. For instance compare calls min and a
// long hash calls hash_lanes. A user overload anywhere in that chain, an
// indirect call, or an unexpected intrinsic invalidates the contract.
recursive fn perf_contract_body(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    id: i64,
    fuel: i64&
) -> bool {
    if id < 0 { return true; }
    if fuel <= 0 { return false; }
    fuel--;
    let n = p.nodes[id];
    if (n.flags & (F_LINEAR_MOVE | F_DISPATCH | F_NONLOCAL)) != 0 { return false; }
    if n.kind == N_NAME {
        return n.symbol >= 0 && (p.symbols[n.symbol].flags & S_GLOBAL) == 0;
    }
    if n.kind == N_FUNCTION ||
        n.kind == N_FUNCTION_VALUE ||
        n.kind == N_DEFER ||
        n.kind == N_YIELD { return false; }
    if n.kind == N_CALL {
        if n.symbol < 0 || n.third >= 0 { return false; }
        let s = p.symbols[n.symbol];
        if (s.flags & S_BUILTIN) != 0 {
            if s.index != 3 && s.index != 14 && s.index != 21 { return false; }
        } else {
            if s.node < 0 || s.node >= scopes.effects.len || scopes.effects[s.node] {
                return false;
            }
            let f = p.nodes[s.node];
            if f.kind == N_FUNCTION_VALUE {
                return perf_membership(p, lib, s.node);
            }
            if f.token < 0 ||
                f.kind != N_FUNCTION ||
                (f.flags & (F_THREAD | F_CORO | F_CAPTURE | F_NONLOCAL)) != 0 {
                return false;
            }
            if (s.flags & S_EXTERN) != 0 {
                // In the pinned direct backend gs_rotl64 is i64.rotl.
                if p.tokens[f.token].source != lib || !token_is(p, f.token, "rotl64") {
                    return false;
                }
            } else {
                // Goosew generates a byte equality helper for slice comparisons.
                let equality = (f.flags & F_SYNTHETIC) != 0 &&
                    n.token >= 0 &&
                    p.tokens[n.token].kind == T_EQ;
                if !equality && p.tokens[f.token].source != lib { return false; }
                if f.right < 0 || !perf_contract_body(
                    p,
                    scopes,
                    lib,
                    f.right,
                    fuel
                ) { return false; }
            }
        }
    }
    var a = n.first;
    while a >= 0 {
        if !perf_contract_body(
            p,
            scopes,
            lib,
            a,
            fuel
        ) { return false; }
        a = p.nodes[a].next;
    }
    if n.kind == N_CALL { return true; }
    if n.kind != N_VARIABLE &&
        n.kind != N_PARAM &&
        n.kind != N_RECORD &&
        !perf_contract_body(
            p,
            scopes,
            lib,
            n.left,
            fuel
        ) { return false; }
    if n.kind != N_CAST && !perf_contract_body(
        p,
        scopes,
        lib,
        n.right,
        fuel
    ) { return false; }
    return perf_contract_body(
        p,
        scopes,
        lib,
        n.third,
        fuel
    );
}

fn perf_query(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    id: i64,
    owner: i64
) -> const u8[:] {
    let name = perf_std(p, lib, id);
    let search = name == "find" || name == "rfind" || name == "position";
    let reduction = name == "sum" || name == "min" || name == "max";
    let boundary = name == "starts_with" || name == "ends_with";
    if !search &&
        !reduction &&
        !boundary &&
        name != "hash" &&
        name != "compare" &&
        name != "contains" { return ""; }
    let n = p.nodes[id];
    let callee = p.symbols[n.symbol].node;
    if callee >= scopes.effects.len || scopes.effects[callee] { return ""; }
    let function = p.nodes[callee];
    if function.right < 0 ||
        (function.flags & (F_CAPTURE | F_NONLOCAL | F_CORO | F_THREAD | F_DIVERGES)) != 0 {
        return "";
    }
    if name == "min" || name == "max" {
        // Exclude the two-argument and user-comparator overloads.
        let origin = node_origin(p, callee);
        if origin < 0 ||
            p.nodes[origin].third < 0 ||
            p.nodes[p.nodes[origin].third].next >= 0 { return ""; }
    }
    let result = if reduction { TYPE_U8 } else if boundary || name == "contains" {
        TYPE_BOOL
    } else if name == "hash" {
        TYPE_U64
    } else { TYPE_I64 };
    if n.type_id != result { return ""; }
    let arity = if reduction || name == "hash" { 1 } else { 2 };
    var arg = n.first;
    for i in arity {
        if arg < 0 { return ""; }
        let a = p.nodes[arg];
        if a.kind != N_NAME || a.symbol < 0 || a.type_id < 0 { return ""; }
        let s = p.symbols[a.symbol];
        if s.owner != owner || s.flags != S_PARAMETER || s.type_id != a.type_id {
            return "";
        }
        let t = p.types[a.type_id];
        if i == 1 && (name == "position" || name == "contains") {
            if a.type_id != TYPE_U8 { return ""; }
        } else if t.kind != TY_SLICE ||
            t.element != TYPE_U8 ||
            t.storage != 0 ||
            t.holds_linear ||
            t.flags != TF_CONST { return ""; }
        arg = a.next;
    }
    if arg >= 0 { return ""; }
    var fuel = 1024;
    if !perf_contract_body(
        p,
        scopes,
        lib,
        function.right,
        fuel
    ) { return ""; }
    return name;
}

// Exact, single-line source only. The optional second argument is two
// tokens. In particular, never drop comments or change later line numbers.
fn perf_plain_let(p: const Program&, n: Node) -> bool {
    if n.kind != N_VARIABLE ||
        n.right < 0 ||
        n.symbol < 0 ||
        n.left >= 0 ||
        n.first >= 0 ||
        n.type_id != p.nodes[n.right].type_id ||
        p.symbols[n.symbol].flags != 0 ||
        (n.flags & (F_VAR | F_CONST | F_SYNTHETIC | F_REFERENCE | F_REUSABLE | F_MULTI)) != 0 {
        return false;
    }
    let k = n.token;
    let call = p.nodes[n.right];
    if k <= 0 ||
        call.token != k + 2 ||
        call.first < 0 ||
        token_is(p, k, "_") { return false; }
    let a = p.nodes[call.first];
    let size = if a.next < 0 { 8 } else { 10 };
    if k + size - 2 >= p.tokens.len ||
        a.token != k + 4 ||
        a.next >= 0 &&
        p.nodes[a.next].token != k + 6 { return false; }
    let kinds = [
        T_LET,
        T_IDENT,
        T_ASSIGN,
        T_IDENT,
        T_LPAREN,
        T_IDENT,
        T_COMMA,
        T_IDENT,
        T_RPAREN,
        T_SEMI
    ];
    for j in size {
        let t = p.tokens[k - 1 + j];
        let index = if size == 8 && j >= 6 { j + 2 } else { j };
        if t.kind != kinds[index] || t.source != p.tokens[k].source { return false; }
        if j > 0 {
            let prev = p.tokens[k - 2 + j];
            if prev.end > t.start { return false; }
            for c in p.text[prev.end..t.start] {
                if c != ' ' && c != '\t' { return false; }
            }
        }
    }
    return true;
}

fn perf_pair(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    owner: i64,
    first: Node,
    rows: LintRow[>..]&
) {
    if first.next < 0 || !perf_call(p, first.right) || !perf_plain_let(p, first) {
        return;
    }
    let second = p.nodes[first.next];
    if second.kind != N_VARIABLE || !perf_call(p, second.right) || !perf_plain_let(
        p,
        second
    ) { return; }
    let a = p.nodes[first.right];
    let b = p.nodes[second.right];
    let size = if p.nodes[a.first].next < 0 { 8 } else { 10 };
    if first.token + size != second.token { return; }
    // Ordinary reuse needs the identical specialization. The only other
    // candidates derive a boolean from a preceding signed byte position.
    let same = a.symbol == b.symbol && a.type_id == b.type_id;
    if !same && (a.type_id != TYPE_I64 || b.type_id != TYPE_BOOL) { return; }
    let name = perf_query(
        p,
        scopes,
        lib,
        first.right,
        owner
    );
    if name.len == 0 { return; }
    let next_name = perf_query(
        p,
        scopes,
        lib,
        second.right,
        owner
    );
    if next_name.len == 0 { return; }
    var x = a.first;
    var y = b.first;
    let reversed = same &&
        name == "compare" &&
        p.nodes[x].symbol != p.nodes[y].symbol &&
        p.nodes[x].symbol == p.nodes[p.nodes[y].next].symbol &&
        p.nodes[y].symbol == p.nodes[p.nodes[x].next].symbol;
    if !reversed {
        while x >= 0 && y >= 0 {
            if p.nodes[x].symbol != p.nodes[y].symbol { return; }
            x = p.nodes[x].next;
            y = p.nodes[y].next;
        }
        if x >= 0 || y >= 0 { return; }
    }
    if !same || reversed {
        var related: const u8[:] = "";
        var why: const u8[:] = "";
        if reversed {
            related = "reverse-comparison";
            why = "The second byte comparison reads the same parameters in reverse. The pinned comparator returns only -1, 0 or 1. Negate the preceding result.";
        } else if name == "find" && next_name == "starts_with" {
            related = "reuse-prefix";
            why = "The prefix check compares the same bytes just searched by find. Test the preceding index for zero, including the empty needle.";
        } else if name == "rfind" && next_name == "ends_with" {
            related = "reuse-suffix";
            why = "The suffix check compares the same bytes just searched by rfind. Test whether a successful match ends at the input length.";
        } else if name == "position" && next_name == "contains" {
            related = "reuse-membership";
            why = "The membership test searches again for the same byte as position. Test the preceding index for a nonnegative result.";
        } else { return; }
        perf_note(
            p,
            rows,
            b.token,
            related,
            why,
            false,
            first.token,
            b.token + size - 5,
            second.right
        );
        return;
    }
    var rule: const u8[:] = "duplicate-scan";
    var detail: const u8[:] = "Adjacent immutable bindings run the same byte search on the same parameters twice. Reuse the preceding i64 result.";
    if name == "contains" {
        rule = "duplicate-membership";
        detail = "Adjacent immutable bindings search for the same byte in the same parameter twice. Reuse the preceding boolean.";
    } else if name == "starts_with" || name == "ends_with" {
        rule = "duplicate-boundary";
        detail = "Adjacent immutable bindings compare the same byte boundary twice with unchanged parameters. Reuse the preceding boolean.";
    } else if name == "sum" || name == "min" || name == "max" {
        rule = "duplicate-reduction";
        detail = "Adjacent immutable bindings repeat the same full byte reduction on an unchanged parameter. Reuse the preceding u8 result.";
    } else if name == "hash" {
        rule = "duplicate-hash";
        detail = "Adjacent immutable bindings compute the same byte hash twice on an unchanged parameter. Reuse the preceding u64 result.";
    } else if name == "compare" {
        rule = "duplicate-comparison";
        detail = "Adjacent immutable bindings repeat the same lexicographic byte comparison on unchanged parameters. Reuse the preceding i64 result.";
    }
    perf_note(
        p,
        rows,
        b.token,
        rule,
        detail,
        false,
        first.token,
        b.token + size - 5
    );
}

// The only allowed store targets the fresh scalar immediately preceding
// the loop. Never infer stability of an unknown callback or an array write.
fn perf_update(
    p: const Program&,
    decl: Node,
    add: Node
) -> bool {
    return add.next < 0 &&
        add.kind == N_ASSIGN &&
        add.left >= 0 &&
        add.right >= 0 &&
        (add.integer == T_PLUSEQ ||
                add.integer == T_XOREQ) &&
        (add.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_DIVERGES)) == (F_CHECKED | F_REACHABLE) &&
        perf_binding(p, add.left, decl.symbol) && p.nodes[add.right].type_id == decl.type_id;
}

fn perf_guarded_update(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    owner: i64,
    decl: Node,
    branch: Node,
    counter: i64,
    rows: LintRow[>..]&
) {
    if branch.next >= 0 ||
        branch.third >= 0 ||
        branch.right < 0 ||
        branch.left < 0 { return; }
    let body = p.nodes[branch.right];
    if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { return; }
    let add = p.nodes[body.first];
    if !perf_update(p, decl, add) || (!perf_binding(p, add.right, counter) && !perf_scalar(
        p,
        add.right
    )) { return; }
    let name = perf_query(
        p,
        scopes,
        lib,
        branch.left,
        owner
    );
    let at = p.nodes[branch.left].token;
    if name == "contains" {
        perf_note(
            p,
            rows,
            at,
            "loop-membership",
            "Every iteration searches the same byte parameter for the same needle. Only a fresh scalar can change. Consider caching the presence test on first use, preserving zero trips and the updates."
        );
    } else if name == "starts_with" || name == "ends_with" {
        perf_note(
            p,
            rows,
            at,
            "loop-boundary",
            "Every iteration tests the same byte boundary on unchanged parameters. Only a fresh scalar can change. Consider caching the test on first use, preserving zero trips and the updates."
        );
    }
}

// Preserve zero trips, trapping searches, and update order. This family
// deliberately never rewrites an entire loop.
fn perf_accumulate(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    owner: i64,
    decl: Node,
    rows: LintRow[>..]&
) {
    if decl.next < 0 ||
        decl.symbol < 0 ||
        decl.right < 0 ||
        p.nodes[decl.right].kind != N_INTEGER ||
        p.symbols[decl.symbol].flags != S_MUTABLE ||
        (decl.flags & (F_REFERENCE | F_REUSABLE)) != 0 { return; }
    let n = p.nodes[decl.next];
    if n.kind != N_FOR ||
        n.first < 0 ||
        n.left < 0 ||
        n.right < 0 ||
        (n.flags & (F_REFERENCE | F_CHECKED | F_REACHABLE | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) {
        return;
    }
    let seq = p.nodes[n.left];
    let by_parameter = seq.kind == N_NAME &&
        seq.symbol >= 0 &&
        p.symbols[seq.symbol].flags == S_PARAMETER;
    let by_literal = seq.kind == N_INTEGER && seq.integer >= 2;
    if seq.type_id != TYPE_I64 || !by_parameter && !by_literal { return; }
    let counter = p.nodes[n.first].symbol;
    let body = p.nodes[n.right];
    if body.kind != N_BLOCK ||
        body.first < 0 ||
        body.right >= 0 ||
        (body.flags & F_DIVERGES) != 0 { return; }
    let first = p.nodes[body.first];
    if first.kind == N_IF {
        perf_guarded_update(
            p,
            scopes,
            lib,
            owner,
            decl,
            first,
            counter,
            rows
        );
        return;
    }
    let saved = first.kind == N_VARIABLE;
    if saved &&
        (first.next < 0 ||
                first.symbol < 0 ||
                first.first >= 0 ||
                first.left >= 0 ||
                first.right < 0 ||
                p.symbols[first.symbol].flags != 0 ||
                (first.flags & (F_VAR | F_CONST | F_REFERENCE | F_SYNTHETIC | F_REUSABLE)) != 0) {
        return;
    }
    let add = if saved { p.nodes[first.next] } else { first };
    if !perf_update(p, decl, add) { return; }
    var part = add.right;
    let expression = p.nodes[part];
    if expression.kind == N_BINARY &&
        (expression.integer == T_PLUS ||
                expression.integer == T_MINUS ||
                expression.integer == T_XOR) &&
        (expression.flags & (F_DISPATCH | F_SYNTHETIC)) == 0 {
        if perf_binding(p, expression.left, counter) {
            part = expression.right;
        }
        else if perf_binding(p, expression.right, counter) {
            part = expression.left;
        }
        else { return; }
    }
    if saved {
        if !perf_binding(p, part, first.symbol) { return; }
        part = first.right;
    }
    if part < 0 || p.nodes[part].type_id != decl.type_id { return; }
    let name = perf_query(
        p,
        scopes,
        lib,
        part,
        owner
    );
    let at = p.nodes[part].token;
    if name == "hash" {
        perf_note(
            p,
            rows,
            at,
            "loop-hash",
            "The only loop write updates a fresh scalar with the hash of an unchanged byte parameter. Consider caching on the first iteration, preserving zero trips and update order."
        );
    } else if name == "sum" || name == "min" || name == "max" {
        perf_note(
            p,
            rows,
            at,
            "loop-reduction",
            "The only loop write updates a fresh scalar with the same full byte reduction. Consider caching on the first iteration, preserving empty-input traps and the updates."
        );
    } else if name == "find" ||
        name == "rfind" ||
        name == "position" ||
        name == "compare" {
        perf_note(
            p,
            rows,
            at,
            "loop-scan",
            "Each iteration scans the same byte parameters. The only write updates a fresh i64 local. Consider caching on the first iteration, preserving zero trips and the updates."
        );
    }
}

fn perf_prefix(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    owner: i64,
    n: Node,
    rows: LintRow[>..]&
) {
    if n.kind != N_BINARY ||
        (n.integer != T_EQ &&
                n.integer != T_NEQ) ||
        n.right < 0 ||
        p.nodes[n.right].kind != N_INTEGER ||
        p.nodes[n.right].integer != 0 { return; }
    let name = perf_query(
        p,
        scopes,
        lib,
        n.left,
        owner
    );
    if name == "find" {
        perf_note(
            p,
            rows,
            p.nodes[n.left].token,
            "prefix-search",
            "find can search beyond offset zero but the comparison only tests zero. Consider starts_with (negated for !=) after checking overloads and input limits."
        );
    } else if name == "position" {
        perf_note(
            p,
            rows,
            p.nodes[n.left].token,
            "first-byte-search",
            "position can scan the whole byte input but the comparison only tests offset zero. Consider a nonempty check and first-byte comparison, negating the whole test for !=."
        );
    }
}

// The complete RHS is a plain checked call, so these replacements cannot
// bind to a surrounding operator. Names come from checked source tokens.
fn perf_replacement(
    p: const Program&,
    row: LintRow,
    out: u8[>..]&
) {
    let name = token_text(p, row.reuse);
    if row.rule == "reverse-comparison" {
        out.push('-');
    }
    out.append(name);
    if row.rule == "reuse-membership" {
        out.append(" >= 0");
    } else if row.rule == "reuse-prefix" {
        out.append(" == 0");
    } else if row.rule == "reuse-suffix" {
        let s = p.nodes[row.call].first;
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
