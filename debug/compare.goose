import std;
import types.error;
import decode.module;
import runtime.store;
import goose_host.trace;
import display;

fn outcome(
    out: u8[>..]&,
    d: const wdebug::Session&,
    run: const wdebug::Run&
) {
    if d.trap != wtype::TrapCode.None {
        format(
            out,
            "trap (",
            d.reason,
            ")"
        );
    }
    else if !run.dispatched {
        out.append("returned");
    }
    else {
        format(out, "worker=", run.worker);
    }
}

// Align by visit number while the mapped call path and statement locations
// agree. A shifted layout ends the common prefix. Never claim that two
// different control paths represent corresponding writes.
fn first_change(
    a: const wrt::Engine&,
    x: const wdebug::Session&,
    b: const wrt::Engine&,
    y: const wdebug::Session&,
    out: u8[>..]&
) -> i64 {
    let limit = min(x.stops.len, y.stops.len);
    for i in limit {
        let old = x.stops[i];
        let new = y.stops[i];
        let p = x.points[old.point];
        let q = y.points[new.point];
        if p.line != q.line ||
            old.depth != new.depth ||
            old.caller != new.caller ||
            wrt::eng_mod_slice(a, 0, p.name) != wrt::eng_mod_slice(b, 0, q.name) {
            format(
                out,
                "First path or layout difference at #",
                i,
                "  "
            );
            location(out, a, p);
            out.append(" -> ");
            location(out, b, q);
            out.push(10);
            return i;
        }
        for j in min(p.count, q.count) {
            let left = x.locals[p.first + j];
            let right = y.locals[q.first + j];
            let name = wrt::eng_mod_slice(a, 0, left.name);
            if name != wrt::eng_mod_slice(b, 0, right.name) ||
                left.scalar != right.scalar {
                format(
                    out,
                    "First binding difference at #",
                    i,
                    "\n"
                );
                return i;
            }
            let before = x.values[old.first + j];
            let after = y.values[new.first + j];
            if before == after { continue; }
            format(
                out,
                "First local difference at #",
                i,
                "  ",
                name,
                " "
            );
            value_text(out, left.scalar, before);
            out.append(" -> ");
            value_text(out, right.scalar, after);
            out.push(10);
            if old.previous >= 0 && new.previous >= 0 {
                let origin = x.points[x.stops[old.previous].point];
                let fix = y.points[y.stops[new.previous].point];
                out.append("  before  ");
                location(out, a, origin);
                format(
                    out,
                    " | ",
                    wrt::eng_mod_slice(a, 0, origin.source),
                    "\n  after   "
                );
                location(out, b, fix);
                format(
                    out,
                    " | ",
                    wrt::eng_mod_slice(b, 0, fix.source),
                    "\n"
                );
            }
            return i;
        }
        if p.count != q.count {
            format(
                out,
                "First scope difference at #",
                i,
                "\n"
            );
            return i;
        }
    }
    if x.stops.len != y.stops.len {
        format(
            out,
            "Common path ends after ",
            limit,
            " stops\n"
        );
        return min(limit, x.stops.len - 1);
    }
    out.append("Mapped stops and local values agree.\n");
    return -1;
}

fn compare_runs(
    a: const wrt::Engine&,
    x: const wdebug::Session&,
    original: const wdebug::Run&,
    raw: const u8[:],
    out: u8[>..]&,
    focus: i64&
) -> wtype::Error {
    var pool = wdec::Module {};
    var b = wrt::Engine {
        pool: pool,
        ..
    };
    var y = wdebug::Session {};
    let init = wdebug::prepare(b, y, raw);
    if !wtype::err_is_ok(init) { return init; }
    let freeze = wdebug::reuse_inputs(x, y);
    if !wtype::err_is_ok(freeze) { return freeze; }
    var candidate = wdebug::Run {
        mode: wdebug::Mode.Record,
        input: 0
    };
    let run = wdebug::execute(b, y, candidate);
    if !wtype::err_is_ok(run) { return run; }
    var verify = wdebug::Run {
        mode: wdebug::Mode.Replay,
        input: 0
    };
    let check = wdebug::execute(b, y, verify);
    if !wtype::err_is_ok(check) { return check; }
    format(
        out,
        "Reused ",
        y.reads.len,
        if y.reads.len == 1 { " recorded read." } else { " recorded reads." },
        " Both replays verified.\n"
    );
    focus = first_change(
        a,
        x,
        b,
        y,
        out
    );
    for i in max(x.events.len, y.events.len) {
        if i >= min(x.events.len, y.events.len) {
            format(out, "First host difference at event #", i);
            if i == x.events.len {
                format(
                    out,
                    "  added dispatch ",
                    y.events[i].value,
                    "\n"
                );
            }
            else {
                format(
                    out,
                    "  removed dispatch ",
                    x.events[i].value,
                    "\n"
                );
            }
            if focus < 0 {
                focus = x.stops.len - 1;
            }
            break;
        }
        let left = x.events[i];
        let right = y.events[i];
        if left.op != right.op || left.value != right.value {
            format(out, "First host difference at event #", i);
            if left.op == wdebug::Op.Dispatch && right.op == wdebug::Op.Dispatch {
                format(
                    out,
                    "  dispatch ",
                    left.value,
                    " -> ",
                    right.value
                );
            }
            out.push(10);
            if focus < 0 {
                focus = 0;
                while focus + 1 < x.stops.len && x.stops[focus + 1].event_count <= i {
                    focus++;
                }
            }
            break;
        }
    }
    format(
        out,
        "Dispatches ",
        original.dispatches,
        " -> ",
        candidate.dispatches,
        "   Outcome "
    );
    outcome(out, x, original);
    out.append(" -> ");
    outcome(out, y, candidate);
    out.push(10);
    return wtype::err_ok();
}
