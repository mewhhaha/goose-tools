// A closed set of byte queries in the pinned standard library. The
// checker's effect summaries are a veto only. They are not a purity oracle.
import performance.facts;
import performance.invariants;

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
    if outer.token < 0 ||
        p.tokens[outer.token].source != lib ||
        !token_is(
            p,
            outer.token,
            "contains"
        ) ||
        outer.first < 0 { return false; }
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
    fuel: i64&,
    dict: i64 = -1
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
                // A checked integer dictionary probe also calls its pinned tag helper.
                if !equality &&
                    p.tokens[f.token].source != lib &&
                    (dict < 0 || perf_std(p, dict, id) != "dict_tag") { return false; }
                if f.right < 0 ||
                    !perf_contract_body(
                        p,
                        scopes,
                        lib,
                        f.right,
                        fuel,
                        dict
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
            fuel,
            dict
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
            fuel,
            dict
        ) { return false; }
    if n.kind != N_CAST &&
        !perf_contract_body(
            p,
            scopes,
            lib,
            n.right,
            fuel,
            dict
        ) { return false; }
    return perf_contract_body(
        p,
        scopes,
        lib,
        n.third,
        fuel,
        dict
    );
}

// Resolve the exact non-capturing specialization. The mutation list
// alone is not a purity guarantee. Walk the pinned callees as well.
fn perf_readonly(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    callee: i64,
    dict: i64 = -1
) -> bool {
    if callee < 0 || callee >= scopes.effects.len || scopes.effects[callee] {
        return false;
    }
    let f = p.nodes[callee];
    if f.kind != N_FUNCTION ||
        f.right < 0 ||
        (f.flags & (F_CAPTURE | F_NONLOCAL | F_CORO | F_THREAD | F_DIVERGES)) != 0 {
        return false;
    }
    var fuel = 1024;
    return perf_contract_body(
        p,
        scopes,
        lib,
        f.right,
        fuel,
        dict
    );
}

fn perf_query_name(name: const u8[:]) -> bool {
    return name == "find" ||
        name == "rfind" ||
        name == "position" ||
        name == "sum" ||
        name == "min" ||
        name == "max" ||
        name == "starts_with" ||
        name == "ends_with" ||
        name == "hash" ||
        name == "compare" ||
        name == "contains";
}

fn perf_query(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    id: i64,
    owner: i64
) -> const u8[:] {
    let name = perf_std(p, lib, id);
    if !perf_query_name(name) { return ""; }
    let reduction = name == "sum" || name == "min" || name == "max";
    let boundary = name == "starts_with" || name == "ends_with";
    let n = p.nodes[id];
    let callee = p.symbols[n.symbol].node;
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
    if !perf_readonly(
        p,
        scopes,
        lib,
        callee
    ) { return ""; }
    return name;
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
            add.integer == T_MINUSEQ ||
            add.integer == T_XOREQ) &&
        (add.flags & (F_CHECKED | F_REACHABLE | F_DISPATCH | F_SYNTHETIC | F_DIVERGES)) == (F_CHECKED | F_REACHABLE) &&
        perf_binding(p, add.left, decl.symbol) &&
        p.nodes[add.right].type_id == decl.type_id;
}

fn perf_guarded_update(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    owner: i64,
    decl: Node,
    branch: Node,
    counter: i64,
    fixed: bool,
    advice: bool,
    rows: LintRow[>..]&
) {
    if branch.next >= 0 ||
        branch.third >= 0 ||
        branch.right < 0 ||
        branch.left < 0 { return; }
    let body = p.nodes[branch.right];
    if body.kind != N_BLOCK || body.first < 0 || body.right >= 0 { return; }
    let add = p.nodes[body.first];
    if !perf_update(p, decl, add) ||
        (!perf_binding(p, add.right, counter) && !perf_scalar(
            p,
            add.right
        )) { return; }
    // The accumulator can change. Neither a query argument nor the
    // value it is compared against may depend on the loop or accumulator.
    let condition = p.nodes[branch.left];
    var call: i64 = branch.left;
    let compared = condition.kind == N_BINARY;
    if compared {
        if condition.integer < T_EQ ||
            condition.integer > T_GTEQ ||
            condition.left < 0 ||
            condition.right < 0 ||
            p.nodes[condition.left].type_id != p.nodes[condition.right].type_id ||
            (condition.flags & (F_DISPATCH | F_SYNTHETIC | F_LINEAR_MOVE)) != 0 {
            return;
        }
        if perf_scalar(p, condition.right) {
            call = condition.left;
        } else if perf_scalar(p, condition.left) {
            call = condition.right;
        } else { return; }
    } else if condition.kind == N_UNARY && condition.integer == T_NOT {
        call = condition.left;
    }
    let name = perf_query(
        p,
        scopes,
        lib,
        call,
        owner
    );
    if name.len == 0 { return; }
    // Keep a single diagnosis for an offset-zero test.
    if compared &&
        (name == "find" || name == "position") &&
        call == condition.left &&
        (condition.integer == T_EQ || condition.integer == T_NEQ) &&
        perf_number(p, condition.right, 0) { return; }
    let at = p.nodes[call].token;
    if fixed &&
        perf_invariant(
            p,
            perf_statement(p, decl.next),
            call,
            name,
            true,
            rows
        ) { return; }
    if !advice { return; }
    if compared {
        perf_note(
            p,
            rows,
            at,
            "loop-query-guard",
            "Every iteration compares the same checked byte query with an invariant scalar. Only the local accumulator changes. Consider caching the predicate at first use, preserving zero trips, traps and update order."
        );
        return;
    }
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

// Counted integer loops, a parameter-bounded range, or iteration by
// value over an immutable byte slice. Exclude user iterators and callbacks.
fn perf_query_loop(p: const Program&, n: Node) -> bool {
    if n.kind == N_INTEGER {
        return n.type_id == TYPE_I64 && n.integer >= 2;
    }
    if n.kind == N_RANGE {
        if n.type_id != TYPE_I64 ||
            n.left < 0 ||
            n.right < 0 ||
            (n.flags & F_INCLUSIVE) != 0 ||
            p.nodes[n.left].kind != N_INTEGER { return false; }
        let end = p.nodes[n.right];
        return end.kind == N_NAME &&
            end.symbol >= 0 &&
            p.symbols[end.symbol].flags == S_PARAMETER &&
            end.type_id == TYPE_I64;
    }
    if n.kind != N_NAME ||
        n.symbol < 0 ||
        n.type_id < 0 ||
        p.symbols[n.symbol].flags != S_PARAMETER { return false; }
    if n.type_id == TYPE_I64 { return true; }
    let t = p.types[n.type_id];
    return t.kind == TY_SLICE &&
        t.flags == TF_CONST &&
        t.element == TYPE_U8 &&
        !t.holds_linear &&
        t.storage == 0;
}

// Only literal positive loops with a single immutable query and one
// fresh accumulator can progress from advice to an invariant edit.
fn perf_accumulate(
    p: const Program&,
    scopes: const Scopes&,
    lib: i64,
    owner: i64,
    decl: Node,
    seen: const u8[:],
    advice: bool,
    rows: LintRow[>..]&
) {
    if decl.next < 0 ||
        decl.symbol < 0 ||
        decl.right < 0 ||
        p.nodes[decl.right].kind != N_INTEGER ||
        p.symbols[decl.symbol].flags != S_MUTABLE ||
        (decl.flags & (F_REFERENCE | F_REUSABLE)) != 0 { return; }
    let n = p.nodes[perf_statement(p, decl.next)];
    if n.kind != N_FOR ||
        n.first < 0 ||
        n.left < 0 ||
        n.right < 0 ||
        (n.flags & (F_REFERENCE | F_CHECKED | F_REACHABLE | F_SYNTHETIC)) != (F_CHECKED | F_REACHABLE) {
        return;
    }
    if !perf_query_loop(p, p.nodes[n.left]) { return; }
    let fixed = n.token >= 0 &&
        seen[n.token] == 1 &&
        perf_fixed_trip(p, decl.next);
    if !fixed && !advice { return; }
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
            fixed,
            advice,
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
    if fixed &&
        perf_invariant(
            p,
            perf_statement(p, decl.next),
            part,
            name,
            false,
            rows
        ) { return; }
    if !advice { return; }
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
