import std;
import os;
import types.error;
import decode.module;
import runtime.store;
import goose_host.schedule_trace;
import display;

const PARALLEL_HELP: const u8[:] = """
    threads / thread N list workers / select the last mapped frame of worker N
    break 9 if $tid == 2  break only when worker T2 reaches line 9
    tstep / tback       next / previous statement in the selected worker
    shared              slot values and mutex owners before this statement
    schedule / events   recorded turns and ready sets / worker host operations
    races               unordered conflicting accesses, with source locations
    race N [last]       go to the first / second access in conflict N
    duplicate [first]   go to the repeated / original dispatch of the same job
    deadlock / wait N   final wait graph / go to the blocked statement of worker N
    step / back         move across workers in global execution order

    """;

fn worker_summary(out: u8[>..]&, p: const wdebug::Schedule&) {
    format(
        out,
        "workers=",
        p.count - 1,
        " turns=",
        p.turns.len,
        " dispatches=",
        p.dispatches,
        " races=",
        p.conflict_count,
        " deadlock=",
        p.deadlocked
    );
    if p.failed >= 0 {
        format(out, " trapped=T", p.failed);
    }
    if p.duplicate >= 0 {
        let a = p.actions[p.original];
        let b = p.actions[p.duplicate];
        format(
            out,
            " duplicate job=",
            b.value,
            " T",
            a.tid,
            " #",
            a.stop,
            " and T",
            b.tid,
            " #",
            b.stop
        );
    }
    out.push(10);
}

fn worker_banner(p: const wdebug::Schedule&) {
    var out: u8[>..] = [];
    format(
        out,
        "schedule=",
        p.choices,
        " observations=",
        if p.synthetic { "virtual" } else { "captured" },
        " "
    );
    worker_summary(out, p);
    if p.duplicate >= 0 {
        out.append("Use duplicate to inspect the second dispatch.\n");
    }
    if p.deadlocked {
        out.append("Use deadlock to inspect the final wait graph.\n");
    }
    if p.conflict_count > 0 {
        out.append("Use races for the conflicting source locations.\n");
    }
    write_stdout(out);
}

fn worker_events(p: const wdebug::Schedule&) {
    var out: u8[>..] = [];
    for a, i in p.actions {
        out.clear();
        format(
            out,
            "event ",
            i,
            " T",
            a.tid,
            " #",
            a.stop,
            " ",
            wdebug::action_name(a.op)
        );
        if a.op == wdebug::Op.Store ||
            wdebug::is_atomic(a.op) ||
            a.op == wdebug::Op.Load {
            format(
                out,
                " slot=",
                a.key,
                " value=",
                a.value
            );
            if a.op == wdebug::Op.Store || a.op == wdebug::Op.Cas {
                format(out, " -> ", a.extra);
            }
            if a.op == wdebug::Op.Cas {
                format(
                    out,
                    " expected=",
                    a.expected,
                    " requested=",
                    a.requested,
                    " success=",
                    a.value == a.expected
                );
            }
        } else if a.op == wdebug::Op.Dispatch ||
            a.op == wdebug::Op.Input ||
            a.op == wdebug::Op.Clock ||
            a.op == wdebug::Op.Hardware {
            format(out, "=", a.value);
        }
        else if a.op == wdebug::Op.Random {
            format(out, "=", a.value as! u64);
        }
        else if a.op == wdebug::Op.Join ||
            a.op == wdebug::Op.WaitJoin ||
            a.op == wdebug::Op.Spawn {
            format(out, " T", a.key);
        } else if a.op == wdebug::Op.Receive ||
            a.op == wdebug::Op.Poll ||
            a.op == wdebug::Op.Send ||
            a.op == wdebug::Op.WaitReceive {
            format(out, " queue=", a.key);
            if a.op == wdebug::Op.Send {
                format(
                    out,
                    " bytes=",
                    a.extra,
                    " bits=",
                    a.value as! u64
                );
            }
            if a.op == wdebug::Op.Receive || a.op == wdebug::Op.Poll {
                if a.value < 0 {
                    out.append(" empty");
                }
                else {
                    format(out, " from=T", a.value);
                }
            }
        } else if a.op == wdebug::Op.Lock ||
            a.op == wdebug::Op.Unlock ||
            a.op == wdebug::Op.WaitLock {
            format(out, " mutex=", a.key);
        }
        out.push(10);
        write_stdout(out);
    }
}

fn worker_turns(p: const wdebug::Schedule&) {
    var out: u8[>..] = [];
    format(
        out,
        "schedule=",
        p.choices,
        " (digits select workers at contested turns only)\n"
    );
    var choice = 0;
    for t, i in p.turns {
        format(
            out,
            "turn ",
            i,
            " T",
            t.tid,
            " ready="
        );
        for j in p.count {
            if (t.ready & (1 << (j as u32))) != 0 {
                format(out, j);
            }
        }
        if (t.ready & (t.ready - 1)) == 0 {
            out.append(" forced");
        }
        else {
            format(
                out,
                " choice[",
                choice,
                "]"
            );
            choice++;
        }
        format(
            out,
            " event=",
            t.event,
            "\n"
        );
    }
    write_stdout(out);
}

fn last_seen(
    d: const wdebug::Session&,
    pos: i64,
    tid: i64
) -> i64 {
    var i = min(pos, d.stops.len - 1);
    while i >= 0 {
        if d.stops[i].tid == tid { return i; }
        i--;
    }
    return -1;
}

fn worker_step(
    d: const wdebug::Session&,
    pos: i64,
    anchor: i64,
    reverse: bool
) -> i64 {
    if anchor >= d.stops.len {
        write_stdout("select a worker with thread N\n");
        return -1;
    }
    let id = d.stops[anchor].tid;
    if reverse {
        let prior = last_seen(d, anchor - 1, id);
        if prior >= 0 { return prior; }
    } else {
        for i in pos + 1..d.stops.len {
            if d.stops[i].tid == id { return i; }
        }
    }
    write_stdout("no further statement in this worker in that direction\n");
    return -1;
}

fn event_limit(
    d: const wdebug::Session&,
    p: const wdebug::Schedule&,
    pos: i64
) -> i64 {
    if pos >= d.stops.len {
        return p.actions.len;
    }
    return d.stops[pos].event_count;
}

// Reconstruct the visible prefix, never expose a future write or worker
// through the cursor's shared state and thread list.
fn worker_state(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    p: const wdebug::Schedule&,
    pos: i64,
    anchor: i64,
    shared: bool
) {
    var count = 1;
    var state: wdebug::Wait[5] = [wdebug::Wait {}; 5];
    var locks: i64[16] = [-1; 16];
    var cells: i64[16] = [0; 16];
    var seen: bool[16] = [false; 16];
    var pending = 0;
    for i in event_limit(d, p, pos) {
        let a = p.actions[i];
        if a.op == wdebug::Op.Spawn {
            count++;
        }
        if a.op == wdebug::Op.Send {
            pending++;
        }
        if a.op == wdebug::Op.Receive ||
            (a.op == wdebug::Op.Poll && a.value >= 0) {
            pending--;
        }
        if a.op == wdebug::Op.Lock {
            locks[a.key] = a.tid;
        }
        if a.op == wdebug::Op.Unlock {
            locks[a.key] = -1;
        }
        if a.op == wdebug::Op.Load ||
            a.op == wdebug::Op.Store ||
            wdebug::is_atomic(a.op) {
            cells[a.key] = a.extra;
            seen[a.key] = true;
        }
        state[a.tid] = wdebug::Wait {
            op: a.op,
            key: a.key,
            ..
        };
    }
    var out: u8[>..] = [];
    if shared {
        format(
            out,
            "pending messages=",
            pending,
            " (unseen slots start at zero)\n"
        );
        for i in cells.len {
            if seen[i] {
                format(
                    out,
                    "slot[",
                    i,
                    "]=",
                    cells[i],
                    "\n"
                );
            }
            if locks[i] >= 0 {
                format(
                    out,
                    "mutex[",
                    i,
                    "] held by T",
                    locks[i],
                    "\n"
                );
            }
        }
        write_stdout(out);
        return;
    }
    write_stdout("Workers at cursor (last mapped statement)\n");
    for i in count {
        let at = last_seen(d, pos, i);
        let a = state[i];
        out.clear();
        format(out, if anchor == at { "* T" } else { "  T" }, i);
        if pos < d.stops.len && d.stops[pos].tid == i {
            out.append(" current");
        }
        else if a.op == wdebug::Op.Done || a.op == wdebug::Op.Failed {
            format(out, " ", wdebug::action_name(a.op));
        }
        else if a.op == wdebug::Op.WaitLock && locks[a.key] >= 0 {
            format(out, " waiting on mutex ", a.key);
        }
        else if a.op == wdebug::Op.WaitJoin &&
            state[a.key].op != wdebug::Op.Done {
            format(out, " joining T", a.key);
        }
        else if a.op == wdebug::Op.WaitReceive {
            format(out, " awaiting receive ", a.key);
        }
        else {
            out.append(" ready");
        }
        if at >= 0 {
            format(
                out,
                " #",
                at,
                " "
            );
            location(out, eng, d.points[d.stops[at].point]);
        } else {
            out.append(" (no mapped stop yet)");
        }
        out.push(10);
        write_stdout(out);
    }
}

fn worker_races(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    p: const wdebug::Schedule&
) {
    if p.conflict_count == 0 {
        write_stdout("no unordered shared-slot conflicts recorded\n");
        return;
    }
    var out: u8[>..] = [];
    format(
        out,
        "Showing ",
        p.conflicts.len,
        " of ",
        p.conflict_count,
        " unordered conflicts\n"
    );
    for pair, i in p.conflicts {
        format(
            out,
            "race ",
            i + 1,
            " slot=",
            p.actions[pair.later].key,
            "\n"
        );
        for n in [pair.earlier, pair.later] {
            let a = p.actions[n];
            format(
                out,
                "  T",
                a.tid,
                " ",
                wdebug::action_name(a.op),
                " #",
                a.stop,
                " "
            );
            if a.stop >= 0 {
                location(out, eng, d.points[d.stops[a.stop].point]);
            }
            else {
                out.append("before first mapped statement");
            }
            format(out, " value=", a.value);
            if a.op == wdebug::Op.Store || a.op == wdebug::Op.Cas {
                format(out, " -> ", a.extra);
            }
            out.push(10);
        }
    }
    write_stdout(out);
}

fn worker_deadlock(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    p: const wdebug::Schedule&
) {
    if !p.deadlocked {
        write_stdout("no terminal deadlock\n");
        return;
    }
    write_stdout("Deadlock at end of recording. No worker can run.\n");
    var out: u8[>..] = [];
    for i in p.count {
        let w = p.blocked[i];
        if w.op == wdebug::Op.Done { continue; }
        format(
            out,
            "  T",
            i,
            " waits for "
        );
        if w.op == wdebug::Op.WaitJoin {
            format(out, "join T", w.key);
        }
        if w.op == wdebug::Op.WaitReceive {
            format(
                out,
                "queue ",
                w.key,
                " (empty)"
            );
        }
        if w.op == wdebug::Op.WaitLock {
            format(
                out,
                "mutex ",
                w.key,
                " held by T",
                w.owner
            );
        }
        if w.stop >= 0 {
            format(
                out,
                " #",
                w.stop,
                " "
            );
            location(out, eng, d.points[d.stops[w.stop].point]);
        }
        var owner = w.owner;
        for j in p.count {
            if owner < 0 { break; }
            if owner == i {
                out.append(" [cycle]");
                break;
            }
            owner = p.blocked[owner].owner;
        }
        out.push(10);
    }
    write_stdout(out);
}

fn worker_jump(p: const wdebug::Schedule&, cmd: u8[:]) -> i64 {
    if cmd == "duplicate" || cmd == "duplicate first" {
        if p.duplicate < 0 {
            write_stdout("no duplicate dispatch\n");
            return -1;
        }
        return p.actions[if cmd == "duplicate" { p.duplicate } else { p.original }].stop;
    }
    if starts_with(cmd, "wait ") {
        let n, ok = parse_int(trim(cmd[5..]));
        if ok &&
            p.deadlocked &&
            n >= 0 &&
            n < p.count &&
            p.blocked[n].op != wdebug::Op.Done {
            return p.blocked[n].stop;
        }
        write_stdout("no such blocked worker (try deadlock)\n");
        return -1;
    }
    let parts = words(cmd);
    if parts.len == 2 || (parts.len == 3 && parts[2] == "last") {
        let n, ok = parse_int(parts[1]);
        if ok && n >= 1 && n <= p.conflicts.len {
            let pair = p.conflicts[n - 1];
            return p.actions[if parts.len == 2 { pair.earlier } else { pair.later }].stop;
        }
    }
    write_stdout("expected race N [last] from races\n");
    return -1;
}

fn parallel_comparison(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    original: const wdebug::Schedule&,
    patch: const u8[:],
    report: u8[>..]&,
    focus: i64&
) -> wtype::Error {
    var pool = wdec::Module {};
    var other = wrt::Engine {
        pool: pool,
        ..
    };
    var next = wdebug::Session {};
    var p = wdebug::Schedule {};
    let init = wdebug::prepare(
        other,
        next,
        patch,
        true
    );
    if !wtype::err_is_ok(init) { return init; }
    let compared = wdebug::compare_schedule(
        other,
        next,
        p,
        original
    );
    if !wtype::err_is_ok(compared) { return compared; }
    format(
        report,
        "Same schedule verified (",
        p.turns.len,
        " turns, ",
        p.reads.len,
        if p.reads.len == 1 { " recorded read).\n" } else {
            " recorded reads).\n"
        }
    );
    report.append("before  ");
    worker_summary(report, original);
    report.append("after   ");
    worker_summary(report, p);
    // Compare the effects of corresponding turns, even if a plain access
    // became atomic. Never line up locals from unrelated invocations.
    for t, i in original.turns {
        let start = p.turns[i].event;
        let old_end = if i + 1 == p.turns.len { original.actions.len } else {
            original.turns[i + 1].event
        };
        let new_end = if i + 1 == p.turns.len { p.actions.len } else {
            p.turns[i + 1].event
        };
        for j in min(old_end - t.event, new_end - start) {
            let a = original.actions[t.event + j];
            let b = p.actions[start + j];
            let access = (a.op == wdebug::Op.Store ||
                a.op == wdebug::Op.Load ||
                wdebug::is_atomic(a.op)) &&
                (b.op == wdebug::Op.Store ||
                    b.op == wdebug::Op.Load ||
                    wdebug::is_atomic(b.op));
            if a.key == b.key &&
                a.value == b.value &&
                a.extra == b.extra &&
                (access || a.op == b.op) { continue; }
            format(
                report,
                "First differing effect in turn ",
                i,
                " T",
                t.tid,
                "\n  before  "
            );
            if a.stop >= 0 {
                location(report, eng, d.points[d.stops[a.stop].point]);
            }
            format(
                report,
                " ",
                wdebug::action_name(a.op),
                " value=",
                a.value
            );
            if access {
                format(report, " -> ", a.extra);
            }
            report.append("\n  after   ");
            if b.stop >= 0 {
                location(report, other, next.points[next.stops[b.stop].point]);
            }
            format(
                report,
                " ",
                wdebug::action_name(b.op),
                " value=",
                b.value
            );
            if access {
                format(report, " -> ", b.extra);
            }
            if b.op == wdebug::Op.Cas {
                format(
                    report,
                    " expected=",
                    b.expected,
                    " requested=",
                    b.requested,
                    " success=",
                    b.value == b.expected
                );
            }
            report.push(10);
            focus = a.stop;
            return wtype::err_ok();
        }
        if old_end - t.event != new_end - start {
            format(
                report,
                "Host action counts first differ in turn ",
                i,
                " T",
                t.tid,
                "\n"
            );
            focus = original.actions[old_end - 1].stop;
            return wtype::err_ok();
        }
    }
    report.append("No changed slot values or outputs observed on this schedule.\n");
    return wtype::err_ok();
}

fn worker_flags(out: u8[>..]&, p: const wdebug::Schedule&) {
    for flag in [
        p.duplicate >= 0,
        p.deadlocked,
        p.failed >= 0,
        p.conflict_count > 0
    ] {
        out.push(if flag { '1' } else { '0' });
    }
}
