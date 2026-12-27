// A load can save instructions without saving elapsed time on the
// critical path of an integer divide. Follow local scalar dependencies,
// direct returns and by-value arguments. Never estimate machine cycles.
import performance.fields;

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

// The same slot analysis applies when a value controls a store and
// when it supplies the stored value. Carry the exact call path. Only
// later reads can witness demand. Also queue earlier reads for vetoes.
fn perf_written_uses(
    p: const Program&,
    x: const PerfContext&,
    v: PerfUse,
    write: i64,
    pending: PerfUse[>..]&,
    fuel: i64&
) -> bool {
    var slot = perf_written_slot(p, write);
    slot.path = v.path;
    let before = pending.len;
    if !perf_slot_reads(p, x, slot, -1, 12, pending, fuel) { return false; }
    if !v.witness {
        for i in before..pending.len { pending[i].witness = false; }
    }
    return true;
}

struct PerfChoice {
    known: bool = false,
    visible: bool = false,
}

// A condition can select a stored or returned scalar without using
// the if as an expression. A nonempty arm alone does not establish
// demand. Follow each simple arm, including compound assignments,
// through the storage or return edge to its downstream consumers.
fn perf_control_uses(
    p: const Program&,
    x: const PerfContext&,
    v: PerfUse,
    n: Node,
    pending: PerfUse[>..]&,
    fuel: i64&
) -> PerfChoice {
    var choice = PerfChoice { known: true };
    var first = -1;
    let start = pending.len;
    for side in 2 {
        let arm_id = if side == 0 { n.right } else { n.third };
        if arm_id < 0 { continue; }
        let arm = p.nodes[arm_id];
        if arm.kind != N_BLOCK || arm.right >= 0 { return PerfChoice {}; }
        if arm.first < 0 { continue; }
        let id = arm.first;
        let s = p.nodes[id];
        if s.next >= 0 || (s.flags & (F_DISPATCH | F_LINEAR_MOVE | F_RETURN_MOVE)) != 0 {
            return PerfChoice {};
        }
        if s.kind == N_ASSIGN {
            if first >= 0 {
                let other = p.nodes[first];
                if other.kind == N_ASSIGN &&
                    s.integer == other.integer &&
                    perf_same_place(p, s.left, other.left) &&
                    (s.right < 0 && other.right < 0 || perf_equal_value(p, s.right, other.right)) {
                    pending.pop_n(pending.len - start);
                    return PerfChoice { known: true };
                }
            }
            if !perf_written_uses(p, x, v, id, pending, fuel) { return PerfChoice {}; }
        } else if s.kind == N_RETURN {
            if s.first < 0 || p.nodes[s.first].next >= 0 { return PerfChoice {}; }
            let other = if first >= 0 { first } else if n.third < 0 { n.next } else { -1 };
            if other >= 0 &&
                p.nodes[other].kind == N_RETURN &&
                perf_equal_value(p, s.first, p.nodes[other].first) {
                pending.pop_n(pending.len - start);
                return PerfChoice { known: true };
            }
            pending.push(perf_use(v, s.first));
        } else if s.kind != N_VARIABLE && s.kind != N_EMPTY {
            let call = if s.kind == N_EXPR_STMT { s.left } else { id };
            if call < 0 ||
                choice.visible ||
                (!perf_builtin(p, call, 0) && !perf_builtin(p, call, 3)) {
                return PerfChoice {};
            }
            choice.visible = true;
        }
        first = id;
    }
    return choice;
}

// A slice carries both a length and a base address. A load that chose
// either can still affect an expensive consumer through a copy of the
// descriptor. Follow by-value immutable bindings only. This does not
// assert that the backing data is immutable or disjoint.
fn perf_view_consumer(p: const Program&, symbol: i64, query: bool = false) -> bool {
    let s = p.symbols[symbol];
    if s.type_id < 0 || s.node < 0 || (s.flags & ~S_PARAMETER) != 0 { return false; }
    let ty = p.types[s.type_id];
    if ty.kind != TY_SLICE ||
        ty.element < TYPE_I8 ||
        ty.element > TYPE_U64 ||
        ty.storage != 0 ||
        ty.length_storage >= 0 ||
        (ty.flags & ~TF_CONST) != 0 { return false; }
    let d = p.nodes[s.node];
    if d.symbol != symbol ||
        (d.flags & (F_VAR | F_MULTI | F_SYNTHETIC | F_REUSABLE | F_REFERENCE | F_LINEAR_MOVE)) != 0 {
        return false;
    }
    if s.flags == S_PARAMETER {
        return d.kind == N_PARAM && ty.flags == TF_CONST;
    }
    if d.kind != N_VARIABLE || d.first >= 0 || d.right < 0 { return false; }
    let init = p.nodes[d.right];
    return init.next < 0 &&
        (init.kind == N_SLICE || init.kind == N_NAME || query && init.kind == N_CALL);
}

// Each pending node is a value whose next use matters. Stop at an
// observation. Follow simple stores until their uses too, including
// loop-carried dependencies. Unknown memory edges veto the suggestion.
fn perf_consumer_cost(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    value: i64,
    blocker: i64&,
    witnessed: bool = false
) -> const u8[:] {
    var pending: PerfUse[>..] = [PerfUse { id: value }];
    var seen: PerfUse[>..] = [];
    var observed = false;
    var fuel = 4096;
    let unknown = "unknown-consumer";
    while pending.len > 0 && fuel > 0 {
        fuel--;
        var v = pending.pop();
        let at = v.id;
        // Mutually dependent accumulators can form a cycle. Every
        // new value must still reach a real observation.
        var duplicate = false;
        for previous in seen {
            fuel--;
            if fuel <= 0 { return "analysis-limit"; }
            if perf_same_use(previous, v) {
                duplicate = true;
                break;
            }
        }
        if duplicate { continue; }
        seen.push(v);
        let up = x.links[at].parent;
        if up < 0 { return unknown; }
        let n = p.nodes[up];
        let k = n.kind;
        if (n.flags & (F_LINEAR_MOVE | F_DISPATCH)) != 0 { return unknown; }
        if k == N_BINARY || k == N_ASSIGN {
            if perf_divides(p, n) {
                blocker = n.token;
                return "division-chain";
            }
            if k == N_ASSIGN {
                if n.left == at { continue; }
                let before = pending.len;
                if !perf_written_uses(p, x, v, up, pending, fuel) { return unknown; }
                if pending.len == before { return "unused-result"; }
                continue;
            }
            pending.push(perf_use(v, up));
            continue;
        }
        // Choosing a cell is a dependency too. Inspect the result of
        // the lookup, including nested lookups and checked field reads.
        // An address used for a store alone cannot prove a live result.
        if k == N_INDEX || k == N_MEMBER {
            if k == N_MEMBER && (n.symbol < 0 || p.nodes[n.symbol].kind != N_FIELD) {
                return unknown;
            }
            if (n.flags & F_REFERENCE) != 0 { return unknown; }
            pending.push(perf_use(v, up));
            continue;
        }
        // A selected scalar and a slice created at a computed offset
        // can both feed a later divide. A materialized view with unknown
        // uses gets the same veto as other unsupported local types.
        if k == N_CAST ||
            k == N_UNARY ||
            k == N_SLICE ||
            k == N_RANGE ||
            perf_builtin(p, up, 21) ||
            perf_builtin(p, up, 22) ||
            (k == N_BLOCK && (n.right == at || (p.nodes[at].flags & F_TAIL) != 0)) ||
            (k == N_IF && (n.left != at || n.type_id != TYPE_VOID)) {
            pending.push(perf_use(v, up));
            continue;
        }
        if k == N_RETURN {
            let owner = perf_owner(p, scopes, up);
            if v.path.count > 0 {
                v.path.count--;
                let call = v.path.calls[v.path.count];
                if owner < 0 || p.symbols[p.nodes[call].symbol].node != owner { return unknown; }
                pending.push(perf_use(v, call, x.links[call].live));
                continue;
            }
            var edge = perf_incoming(p, x, owner);
            if edge < 0 { return unknown; }
            while edge >= 0 && fuel > 0 {
                fuel--;
                let call = x.callers[edge].id;
                if !perf_dead_arm(p, x, call) {
                    pending.push(perf_use(v, call, x.links[call].live));
                }
                edge = x.callers[edge].next;
            }
            continue;
        }
        if k == N_IF {
            let before = pending.len;
            let choice = perf_control_uses(p, x, v, n, pending, fuel);
            if !choice.known { return unknown; }
            if choice.visible && v.witness { observed = true; }
            if !choice.visible && pending.len == before { return "unused-result"; }
            continue;
        }
        if k == N_WHILE ||
            k == N_FOR ||
            perf_builtin(p, up, 0) ||
            perf_builtin(p, up, 3) {
            if v.witness { observed = true; }
            continue;
        }
        var symbol = -1;
        if k == N_CALL {
            if v.path.count >= v.path.calls.len { return unknown; }
            symbol = perf_value_formal(p, up, at, fuel);
            v.path.calls[v.path.count] = up;
            v.path.count++;
        } else if k == N_VARIABLE && n.first < 0 {
            symbol = n.symbol;
        }
        if symbol < 0 { return unknown; }
        let s = p.symbols[symbol];
        let direct = s.type_id >= TYPE_BOOL &&
            s.type_id <= TYPE_U64 &&
            (s.flags & ~(S_MUTABLE | S_PARAMETER)) == 0;
        if x.changed[symbol] || !direct && !perf_view_consumer(p, symbol) { return unknown; }
        var edge = x.first_read[symbol];
        var read = false;
        while edge >= 0 && fuel > 0 {
            fuel--;
            let use = x.reads[edge].id;
            if !perf_dead_arm(p, x, use) {
                pending.push(perf_use(v, use, x.links[use].live));
                if x.links[use].live { read = true; }
            }
            edge = x.reads[edge].next;
        }
        // A live scalar can also reach ignored arguments or dead lets.
        // A separate demand proof for the value lets us continue past
        // those edges. Still walk all other uses for expensive consumers.
        if !read && !witnessed { return "unused-result"; }
    }
    if fuel <= 0 { return "analysis-limit"; }
    return if observed { "" } else { "unused-result" };
}

fn perf_load_cost(
    p: const Program&,
    scopes: const Scopes&,
    x: const PerfContext&,
    row: LintRow&
) -> bool {
    if !perf_read_cost(p, x, row) { return false; }
    let skip = perf_consumer_cost(p, scopes, x, row.expression, row.evidence.blocker);
    if skip.len == 0 { return true; }
    row.evidence.skipped = skip;
    row.detail = if skip == "division-chain" {
        "No edit. The loaded word can feed a divide or remainder. Fewer loads do not establish lower cost along this path."
    } else {
        "No edit. The analysis could not establish how the assembled word reaches a live scalar use."
    };
    return false;
}
