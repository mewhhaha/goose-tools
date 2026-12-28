// The candidate walk follows live expression positions. A veto must see a
// larger set: all checked calls, including callers the walk could not follow.
// Build this index only when a rule asks for a storage or cost proof.
import performance.flow;
import frontend.checker_lifetimes;

struct PerfEdge {
    id: i32,
    next: i32,
}

struct PerfLink {
    parent: i32 = -1,
    previous: i32 = -1,
    query: bool = false,
    bounded_growth: bool = false,
    live: bool = false,
    exposed: bool = false,
    no_mutation: bool = false,
}

root struct PerfContext {
    links: PerfLink[>..] = [],
    callers: PerfEdge[>..] = [],
    heads: i32[>..] = [],
    holders: i32[>..] = [],
    views: PerfEdge[>..] = [],
    open: bool[>..] = [],
    changed: bool[>..] = [],
    reads: PerfEdge[>..] = [],
    first_read: i32[>..] = [],
}

fn perf_link(x: PerfContext&, id: i64, parent: i64, previous: i64 = -1) {
    if id < 0 { return; }
    // A shared subtree does not have a unique execution context.
    let old = x.links[id].parent;
    if old != -1 && old != parent {
        x.links[id].parent = -2;
        return;
    }
    x.links[id].parent = parent as i32;
    x.links[id].previous = previous as i32;
}

fn perf_link_list(p: const Program&, x: PerfContext&, id: i64, start: i64) {
    var at = start;
    var prev = -1;
    while at >= 0 {
        perf_link(x, at, id, prev);
        prev = at;
        at = p.nodes[at].next;
    }
}

// A type-checked but uncalled function may still contain calls with
// F_REACHABLE on their expressions. Use goosew's enclosing declaration
// reachability. Keep unknown scopes and every externally visible root.
fn perf_unused_owner(p: const Program&, scopes: const Scopes&, id: i64) -> bool {
    if p.entry < 0 { return false; }
    let owner = perf_owner(p, scopes, id);
    if owner < 0 || owner == p.entry { return false; }
    let f = p.nodes[owner];
    return f.kind == N_FUNCTION &&
        (f.flags & (F_CHECKED | F_REACHABLE | F_EXPORT | F_THREAD | F_CAPTURE | F_GENERIC | F_SYNTHETIC)) == F_CHECKED;
}

fn perf_context(p: const Program&, scopes: const Scopes&, walked: const bool[:], x: PerfContext&) {
    x.links.resize(p.nodes.len, PerfLink {});
    x.heads.resize(p.symbols.len, -1);
    x.open.resize(p.symbols.len, false);
    x.changed.resize(p.symbols.len, false);
    x.first_read.resize(p.symbols.len, -1);
    for &n, id in p.nodes {
        let k = n.kind;
        // For observations use the live expression walk. F_REACHABLE
        // alone can still include a name behind a constant-false guard.
        // Storage and effect vetoes below deliberately see more nodes.
        if k == N_NAME && n.symbol >= 0 {
            let s = p.symbols[n.symbol];
            x.links[id].live = walked[id] &&
                (n.flags & (F_CHECKED | F_REACHABLE | F_SYNTHETIC)) == (F_CHECKED | F_REACHABLE);
            // An unvisited use can still retain a loan or consume a
            // value. For example, the candidate walk skips assignment
            // targets, whose indices can contain a division. Keep those
            // uses as vetoes. They cannot establish a live observation.
            if s.type_id >= 0 && (s.flags & ~(S_MUTABLE | S_PARAMETER)) == 0 {
                let at = x.reads.len;
                x.reads.push(PerfEdge { id: id as i32, next: x.first_read[n.symbol] });
                x.first_read[n.symbol] = at as i32;
            }
        }
        if k == N_NAME &&
            n.symbol >= 0 &&
            n.type_id >= 0 &&
            (p.symbols[n.symbol].flags & S_FUNCTION) != 0 {
            // A function used as a value can have callers we cannot enumerate.
            if !perf_unused_owner(p, scopes, id) { x.open[n.symbol] = true; }
        }
        if k == N_CALL &&
            n.symbol >= 0 &&
            (p.symbols[n.symbol].flags & (S_FUNCTION | S_BUILTIN)) == S_FUNCTION {
            x.links[id].live = walked[id] &&
                (n.flags & (F_CHECKED | F_REACHABLE | F_SYNTHETIC)) == (F_CHECKED | F_REACHABLE);
            let sid = n.symbol;
            if (n.flags & F_CHECKED) != 0 && !perf_unused_owner(p, scopes, id) {
                let f = p.symbols[sid].node;
                let empty = n.first < 0 &&
                    f >= 0 &&
                    p.nodes[f].kind == N_FUNCTION &&
                    p.nodes[f].first < 0;
                if n.scope < 0 || !perf_direct_call(p, id) || n.first < 0 && !empty {
                    x.open[sid] = true;
                } else {
                    let head = x.heads[sid];
                    let index = x.callers.len;
                    x.callers.push(PerfEdge { id: id as i32, next: head });
                    x.heads[sid] = index as i32;
                }
            }
        }
        if k == N_FUNCTION || k == N_FUNCTION_VALUE {
            // A necessary filter for tracing a returned view. Still
            // inspect the exact checked body of each forwarding call.
            x.links[id].no_mutation = id < scopes.effects.len && !scopes.effects[id];
            // A capture can be read under a different symbol. A last
            // use or a constant inferred from the outer name is unsafe.
            var capture = node_captures(p, id);
            while capture >= 0 {
                let held = p.nodes[capture];
                if held.symbol >= 0 {
                    x.changed[held.symbol] = true;
                    let decl = p.symbols[held.symbol].node;
                    if decl >= 0 { x.links[decl].exposed = true; }
                }
                capture = held.next;
            }
            perf_link(x, n.right, id);
            continue;
        }
        if k == N_BINDING || k == N_DEFER {
            perf_link(x, n.right, id);
            continue;
        }
        if (n.flags & F_CHECKED) == 0 { continue; }
        if k == N_ASSIGN || k == N_MULTI_ASSIGN {
            var a = n.left;
            while a >= 0 {
                let target = p.nodes[a];
                if target.kind == N_NAME &&
                    target.symbol >= 0 &&
                    (target.type_id < 0 || p.types[target.type_id].kind != TY_REF || n.integer == T_DOTASSIGN) {
                    x.changed[target.symbol] = true;
                    let decl = p.symbols[target.symbol].node;
                    if k == N_MULTI_ASSIGN && decl >= 0 { x.links[decl].exposed = true; }
                }
                if k != N_MULTI_ASSIGN { break; }
                a = target.next;
            }
        }
        if k == N_UNARY && n.integer == T_BITAND && n.left >= 0 {
            let v = p.nodes[n.left];
            if v.kind == N_NAME && v.symbol >= 0 {
                x.changed[v.symbol] = true;
                let decl = p.symbols[v.symbol].node;
                if decl >= 0 { x.links[decl].exposed = true; }
            }
        }
        if k == N_BLOCK ||
            k == N_CALL ||
            k == N_RETURN ||
            k == N_RECORD ||
            k == N_TUPLE ||
            k == N_ARRAY ||
            k == N_FILL {
            perf_link_list(p, x, id, n.first);
            if k == N_BLOCK {
                perf_link(x, n.right, id, n.last);
            }
            if k == N_ARRAY || k == N_FILL {
                perf_link(x, n.right, id);
                perf_link(x, n.third, id);
            }
        } else if k == N_VARIABLE || k == N_MULTI_ASSIGN {
            perf_link_list(p, x, id, n.right);
        } else if k == N_FOR ||
            k == N_WHILE ||
            k == N_IF ||
            k == N_LOOP ||
            k == N_BINARY ||
            k == N_ASSIGN ||
            k == N_INDEX ||
            k == N_SLICE ||
            k == N_RANGE {
            perf_link(x, n.left, id);
            perf_link(x, n.right, id);
            if k == N_IF || k == N_SLICE { perf_link(x, n.third, id); }
            if k == N_FOR {
                perf_link_list(p, x, id, n.first);
            }
        } else if k == N_EXPR_STMT ||
            k == N_UNARY ||
            k == N_CAST ||
            k == N_MEMBER ||
            k == N_BREAK ||
            k == N_RESULT {
            perf_link(x, n.left, id);
        }
    }
}

fn perf_predecessor(p: const Program&, x: const PerfContext&, site: i64) -> i64 {
    let edge = x.links[site];
    if edge.parent < 0 { return -1; }
    let parent = p.nodes[edge.parent];
    if parent.kind == N_BLOCK { return edge.previous; }
    if parent.kind == N_RETURN && (parent.flags & F_IMPLICIT_RETURN) != 0 {
        return x.links[edge.parent].previous;
    }
    return -1;
}

fn perf_owner(p: const Program&, scopes: const Scopes&, id: i64) -> i64 {
    if id < 0 { return -1; }
    let scope = p.nodes[id].scope;
    if scope < 0 || scope >= scopes.functions.len { return -1; }
    return scopes.functions[scope];
}

fn perf_incoming(p: const Program&, x: const PerfContext&, owner: i64) -> i64 {
    if p.entry < 0 || owner < 0 || owner == p.entry { return -1; }
    let f = p.nodes[owner];
    if f.kind != N_FUNCTION ||
        f.symbol < 0 ||
        p.symbols[f.symbol].node != owner ||
        x.open[f.symbol] ||
        (f.flags & (F_EXPORT | F_THREAD | F_GENERIC | F_SYNTHETIC | F_TRUSTED |
            F_CHECKFREE | F_CORO | F_CAPTURE | F_RECURSIVE)) != 0 { return -1; }
    return x.heads[f.symbol];
}

// Only ordinary direct calls with the checker's full positional parameter
// list. check_parameter_default clones a parameter initializer, and
// the checked actual need not carry F_DEFAULT. Do not rely on that
// flag alone. Exclude default-bearing formals even if overridden.
fn perf_actual(p: const Program&, call: i64, symbol: i64) -> i64 {
    if call < 0 || symbol < 0 || !perf_call(p, call) { return -1; }
    let s = p.symbols[symbol];
    let n = p.nodes[call];
    if (s.flags & S_PARAMETER) == 0 ||
        s.owner < 0 ||
        s.slot < 0 ||
        p.symbols[n.symbol].node != s.owner { return -1; }
    var a = n.first;
    var param = p.nodes[s.owner].first;
    var result = -1;
    var slot = 0;
    while a >= 0 && param >= 0 {
        let formal = p.nodes[param];
        if formal.kind != N_PARAM ||
            formal.right >= 0 ||
            formal.symbol < 0 ||
            p.symbols[formal.symbol].slot != slot ||
            (p.nodes[a].flags & (F_DEFAULT | F_DISPATCH | F_LINEAR_MOVE)) != 0 {
            return -1;
        }
        if slot == s.slot && formal.symbol == symbol { result = a; }
        a = p.nodes[a].next;
        param = formal.next;
        slot++;
    }
    if a >= 0 || param >= 0 { return -1; }
    return result;
}

// A static proof (-2) describes reachable contents, not uniqueness of
// the storage. In particular it says nothing about other views of an owner.
// A positive value names the chain exported by life_export_provenance.
fn perf_root_proof(p: const Program&, symbol: i64) -> i64 {
    if symbol < 0 { return -1; }
    let proof = p.symbols[symbol].provenance;
    if proof < 0 { return proof; }
    let entry = p.nodes[proof];
    if entry.kind != N_BINDING || entry.next != -2 || entry.symbol < 0 { return -1; }
    return entry.symbol;
}

fn perf_value_formal(p: const Program&, call: i64, arg: i64, fuel: i64&) -> i64 {
    if !perf_call(p, call) { return -1; }
    let n = p.nodes[call];
    let s = p.symbols[n.symbol];
    if (s.flags & (S_EXTERN | S_FUNCTION)) != S_FUNCTION || s.node < 0 { return -1; }
    let f = p.nodes[s.node];
    if f.kind != N_FUNCTION ||
        f.right < 0 ||
        (f.flags & (F_CHECKED | F_RECURSIVE | F_CORO | F_CAPTURE | F_GENERIC | F_TRUSTED | F_CHECKFREE)) != F_CHECKED {
        return -1;
    }
    var param = f.first;
    var at = n.first;
    while param >= 0 && at >= 0 && fuel > 0 {
        fuel--;
        let formal = p.nodes[param];
        if at == arg {
            if formal.symbol < 0 || perf_actual(p, call, formal.symbol) != arg { return -1; }
            return formal.symbol;
        }
        at = p.nodes[at].next;
        param = formal.next;
    }
    return -1;
}

// Only a checked literal condition can exclude an arm here. A
// function value has its own execution, separate from its creation.
fn perf_literal_arm(p: const Program&, n: Node) -> i64 {
    if n.kind != N_IF || n.left < 0 { return -1; }
    let test = p.nodes[n.left];
    if test.kind != N_BOOL || (test.flags & F_CHECKED) == 0 { return -1; }
    return if test.integer == 0 { 0 } else { 1 };
}

fn perf_dead_arm(p: const Program&, x: const PerfContext&, site: i64) -> bool {
    var at = site;
    for depth in 48 {
        let up = x.links[at].parent;
        if up < 0 { break; }
        let parent = p.nodes[up];
        if parent.kind == N_FUNCTION || parent.kind == N_FUNCTION_VALUE { break; }
        if parent.kind == N_IF {
            let arm = perf_literal_arm(p, parent);
            if arm == 0 && at == parent.right || arm == 1 && at == parent.third { return true; }
        }
        at = up;
    }
    return false;
}
