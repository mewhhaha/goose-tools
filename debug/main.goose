import std;
import os;
import types.error;
import decode.module;
import runtime.store;
import goose_host.trace;
import goose_host.schedule_trace;
import parallel;
import display;
import compare;
import navigation;

fn fail(msg: const u8[:]) {
    write_stderr("goose-tools debug: ");
    write_stderr(msg);
    write_stderr("\n");
    exit(2);
}

fn check(err: wtype::Error) {
    if !wtype::err_is_ok(err) {
        var msg: u8[>..] = [];
        wtype::format_error(msg, err);
        fail(msg);
    }
}

fn number(text: u8[:], maximum: i64) -> i64 {
    let n, ok = parse_int(text);
    if !ok || n < 0 || n > maximum {
        fail("number out of range");
    }
    return n;
}

fn breakpoint(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    spec: const u8[:]
) -> i64 {
    for i in pos + 1..d.stops.len {
        let row = d.points[d.stops[i].point];
        var location: u8[>..] = [];
        format(
            location,
            wrt::eng_mod_slice(eng, 0, row.file),
            ":",
            row.line
        );
        if location[..] == spec { return i; }
    }
    fail("no matching source stop ahead");
    return -1;
}

fn benchmark(
    eng: wrt::Engine&,
    d: wdebug::Session&,
    input: i64,
    n: i64,
    plain: bool
) {
    if n == 0 {
        fail("expected 1..1000 iterations");
    }
    var normal: i64 = 0;
    var recording: i64 = 0;
    var replay: i64 = 0;
    for i in 0..n + 1 {
        var live = wdebug::Run {
            mode: wdebug::Mode.Normal,
            input: input
        };
        let begin = clock_ns();
        check(wdebug::execute(eng, d, live));
        let end = clock_ns();
        if i > 0 {
            normal += end - begin;
        }
        if plain { continue; }
        var record = wdebug::Run {
            mode: wdebug::Mode.Record,
            input: input
        };
        var verify = wdebug::Run {
            mode: wdebug::Mode.Replay,
            input: 0
        };
        let start = clock_ns();
        check(wdebug::execute(eng, d, record));
        let split = clock_ns();
        check(wdebug::execute(eng, d, verify));
        let done = clock_ns();
        if i > 0 {
            recording += split - start;
            replay += done - split;
        }
    }
    var msg: u8[>..] = [];
    format(
        msg,
        "iterations=",
        n,
        " normal_ns=",
        normal / n
    );
    if !plain {
        format(
            msg,
            " record_ns=",
            recording / n,
            " replay_ns=",
            replay / n
        );
    }
    msg.push(10);
    write_stdout(msg);
}

fn seek(
    eng: wrt::Engine&,
    d: wdebug::Session&,
    p: wdebug::Schedule&,
    pos: i64,
    prompt: bool
) -> i64 {
    var run = wdebug::Run {
        mode: wdebug::Mode.Replay,
        input: 0,
        until: pos
    };
    if p.active {
        check(wdebug::run_workers(
            eng,
            d,
            p,
            "",
            wdebug::Execution.Replay,
            pos
        ));
    }
    else {
        check(wdebug::execute(eng, d, run));
    }
    show(
        eng,
        d,
        pos,
        false
    );
    if prompt {
        source(
            eng,
            d,
            pos,
            false
        );
    }
    return run.restored;
}

fn verify_all(
    eng: wrt::Engine&,
    d: wdebug::Session&,
    p: wdebug::Schedule&,
    report: bool
) {
    if p.active {
        check(wdebug::run_workers(
            eng,
            d,
            p,
            "",
            wdebug::Execution.Replay
        ));
        if report {
            var out: u8[>..] = [];
            format(
                out,
                "replay matched schedule=",
                p.choices,
                " stops=",
                d.stops.len,
                " memory_bytes=",
                d.memory_bytes,
                " "
            );
            worker_summary(out, p);
            write_stdout(out);
        }
        return;
    }
    var verify = wdebug::Run {
        mode: wdebug::Mode.Replay,
        input: 0
    };
    check(wdebug::execute(eng, d, verify));
    if report {
        var msg: u8[>..] = [];
        msg.append("replay matched ");
        outcome(msg, d, verify);
        format(
            msg,
            " memory_bytes=",
            d.memory_bytes,
            "\n"
        );
        write_stdout(msg);
    }
}

const HELP: const u8[:] = """
    break [FILE:]LINE  mark every recorded visit to a statement
    break 13 if i == 1  filter visits by integer value or another local
    breakpoints        show active breakpoints
    clear [FILE:LINE]  remove a breakpoint or clear all
    continue / rc      run forward / backward to the next breakpoint
    step / back        move forward / backward one statement
    next / finish      step over a call / return to the caller
    rnext / rfinish    step back over a call / rewind to the caller
    watch NAME         find the next observed change in this invocation
    rwatch NAME        jump back to the statement before a value changed
    locals / print X   inspect mapped values / show a value and its type
    bt / frame N       show the call stack / inspect a frame (0 is innermost)
    up / down          inspect the caller / callee at this stop
    source / list      nearby mapped lines / recorded stops near the cursor
    goto N / restart   seek by stop number / return to the first stop
    events / stats     captured host values / recording and checkpoint counts
    diff               revisit the first difference from --compare
    replay             verify execution from the beginning, including a trap
    help / quit        show commands / leave the debugger

    """;

// Bound input even on a pipe. Drain a long command without parsing a prefix.
fn command(line: u8[>..]&) -> bool {
    line.clear();
    var byte: u8[>..] = [];
    loop {
        byte.clear();
        if !read_stdin(byte, 1) { return line.len > 0; }
        if byte[0] == 10 { return true; }
        if line.len <= 1024 {
            line.push(byte[0]);
        }
    }
}

fn interactive(
    eng: wrt::Engine&,
    d: wdebug::Session&,
    p: wdebug::Schedule&,
    report: const u8[:],
    focus: i64
) {
    var marked: bool[>..] = [];
    marked.resize(d.stops.len, false);
    var pos = max(0, focus);
    if focus < 0 && d.trap != wtype::TrapCode.None {
        pos = if p.active {
            max(0, p.blocked[p.failed].stop)
        } else { d.stops.len - 1 };
    }
    var anchor = pos;
    var selected = pos;
    write_stdout("Recorded execution. Type help for commands.\n");
    var restored = seek(
        eng,
        d,
        p,
        pos,
        true
    );
    var line: u8[>..] = [];
    loop {
        write_stdout("(goose) ");
        flush_stdout();
        if !command(line) {
            write_stdout("\n");
            break;
        }
        if line.len > 1024 {
            write_stdout("command exceeds 1024 bytes\n");
            continue;
        }
        let cmd = trim(line);
        if cmd.len == 0 { continue; }
        if cmd == "quit" || cmd == "q" { break; }
        if cmd == "help" || cmd == "?" {
            write_stdout(HELP);
            if p.active {
                write_stdout(PARALLEL_HELP);
            }
            continue;
        }
        if p.active {
            if cmd == "threads" || cmd == "shared" {
                worker_state(
                    eng,
                    d,
                    p,
                    pos,
                    anchor,
                    cmd == "shared"
                );
                continue;
            }
            if cmd == "races" {
                worker_races(eng, d, p);
                continue;
            }
            if cmd == "deadlock" {
                worker_deadlock(eng, d, p);
                continue;
            }
            if cmd == "schedule" {
                worker_turns(p);
                continue;
            }
            if starts_with(cmd, "thread ") {
                let id, ok = parse_int(trim(cmd[7..]));
                let at = if ok && id >= 0 && id < p.count {
                    last_seen(d, pos, id)
                } else { -1 };
                if at < 0 {
                    write_stdout("no mapped stop for that worker at this cursor\n");
                    continue;
                }
                selected = at;
                anchor = at;
                write_stdout(
                    "Selected last mapped statement. Global cursor unchanged.\n"
                );
                show(
                    eng,
                    d,
                    at,
                    false
                );
                source(
                    eng,
                    d,
                    at,
                    false
                );
                continue;
            }
        }
        if cmd == "stats" {
            var out: u8[>..] = [];
            format(
                out,
                "stops=",
                d.stops.len,
                " events=",
                if p.active { p.actions.len } else { d.events.len },
                " checkpoints=",
                d.checkpoints.len,
                " checkpoint_bytes=",
                d.checkpoint_bytes,
                " resumed_at=",
                restored,
                "\n"
            );
            write_stdout(out);
            continue;
        }
        if cmd == "events" {
            if p.active {
                worker_events(p);
            } else {
                events(d);
            }
            continue;
        }
        if cmd == "list" || cmd == "list all" || cmd == "breakpoints" {
            let from = if cmd == "list" { max(0, pos - 10) } else { 0 };
            let to = if cmd == "list" {
                min(pos + 11, d.stops.len)
            } else { d.stops.len };
            var any = false;
            for i in from..to {
                if cmd == "breakpoints" && !marked[i] { continue; }
                write_stdout(if i == pos { "> " } else { "  " });
                write_stdout(if marked[i] { "* " } else { "  " });
                show(
                    eng,
                    d,
                    i,
                    false
                );
                any = true;
            }
            if !any {
                write_stdout("no breakpoints\n");
            }
            if to - from < d.stops.len {
                write_stdout("use list all for the full recording\n");
            }
            continue;
        }
        if cmd == "clear" {
            for i in marked.len {
                marked[i] = false;
            }
            write_stdout("all breakpoints cleared\n");
            continue;
        }
        if cmd.len > 6 &&
            (cmd[..6] == "break " || cmd[..6] == "break=" || cmd[..6] == "clear ") {
            mark(
                eng,
                d,
                selected,
                marked,
                trim(cmd[6..]),
                cmd[..6] != "clear "
            );
            continue;
        }
        if cmd == "locals" ||
            cmd == "l" ||
            cmd == "bt" ||
            cmd == "source" ||
            cmd == "up" ||
            cmd == "down" ||
            starts_with(cmd, "frame ") ||
            starts_with(cmd, "print ") ||
            starts_with(cmd, "p ") {
            if selected == d.stops.len {
                write_stdout("at end, use back or restart\n");
                continue;
            }
            if cmd == "locals" || cmd == "l" {
                show(
                    eng,
                    d,
                    selected,
                    true
                );
                if d.points[d.stops[selected].point].count == 0 {
                    write_stdout("no mapped locals\n");
                }
            } else if cmd == "source" {
                source(
                    eng,
                    d,
                    selected,
                    true
                );
            }
            else if cmd == "bt" {
                stack_trace(
                    eng,
                    d,
                    anchor,
                    selected
                );
            }
            else if starts_with(cmd, "p ") || starts_with(cmd, "print ") {
                let start = if cmd[1] == 32 { 2 } else { 6 };
                inspect_local(
                    eng,
                    d,
                    selected,
                    trim(cmd[start..])
                );
            } else {
                let frame = select_frame(
                    d,
                    anchor,
                    selected,
                    cmd
                );
                if frame < 0 {
                    write_stdout("no such frame\n");
                    continue;
                }
                selected = frame;
                show(
                    eng,
                    d,
                    selected,
                    false
                );
                source(
                    eng,
                    d,
                    selected,
                    false
                );
            }
            continue;
        }
        var next = pos;
        if p.active && (cmd == "tstep" || cmd == "tback") {
            next = worker_step(
                d,
                pos,
                anchor,
                cmd == "tback"
            );
            if next < 0 { continue; }
        } else if p.active &&
            (starts_with(cmd, "race ") ||
                starts_with(cmd, "wait ") ||
                cmd == "duplicate" ||
                cmd == "duplicate first") {
            next = worker_jump(p, cmd);
            if next < 0 { continue; }
        } else if cmd == "step" || cmd == "s" {
            next++;
        }
        else if cmd == "back" || cmd == "b" {
            next--;
        }
        else if cmd == "restart" {
            next = 0;
        }
        else if cmd == "replay" {
            next = d.stops.len;
        }
        else if cmd == "next" || cmd == "n" || cmd == "finish" {
            next = step_past(d, anchor, cmd == "finish");
        } else if cmd == "rnext" ||
            cmd == "reverse-next" ||
            cmd == "rfinish" ||
            cmd == "reverse-finish" {
            let finish = cmd == "rfinish" || cmd == "reverse-finish";
            if anchor == d.stops.len {
                if finish {
                    write_stdout("at end, use back or restart\n");
                    continue;
                }
                next--;
            } else {
                let stop = d.stops[anchor];
                next = if finish || stop.previous < 0 { stop.caller } else {
                    stop.previous
                };
                if next < 0 && finish {
                    write_stdout("no mapped caller\n");
                    continue;
                }
            }
        } else if cmd == "diff" {
            if report.len == 0 {
                write_stdout("open with --compare PATCH.wasm to compare a fix\n");
                continue;
            }
            write_stdout(report);
            if focus < 0 { continue; }
            next = focus;
        } else if starts_with(cmd, "goto ") {
            let n, ok = parse_int(trim(cmd[5..]));
            if !ok || n < 0 || n >= d.stops.len {
                write_stdout("invalid stop number\n");
                continue;
            }
            next = n;
        } else if starts_with(cmd, "rwatch ") || starts_with(cmd, "watch ") {
            if selected == d.stops.len {
                write_stdout("at end, use back or restart\n");
                continue;
            }
            let reverse = cmd[0] == 'r';
            let start = if reverse { 7 } else { 6 };
            next = changed(
                eng,
                d,
                selected,
                trim(cmd[start..]),
                reverse
            );
            if next < 0 { continue; }
        } else if cmd == "continue" || cmd == "c" {
            next++;
            while next < marked.len && !marked[next] {
                next++;
            }
        } else if cmd == "reverse-continue" || cmd == "rc" {
            next--;
            while next >= 0 && !marked[next] {
                next--;
            }
            if next < 0 {
                write_stdout("no earlier breakpoint\n");
                continue;
            }
        } else {
            write_stdout("unknown command (try help)\n");
            continue;
        }
        if next < 0 {
            write_stdout("already at first stop\n");
            continue;
        }
        if next > d.stops.len {
            write_stdout("at end, use back or restart\n");
            continue;
        }
        if next == d.stops.len {
            verify_all(
                eng,
                d,
                p,
                true
            );
            restored = 0;
        }
        else {
            restored = seek(
                eng,
                d,
                p,
                next,
                true
            );
        }
        pos = next;
        anchor = next;
        selected = next;
    }
    flush_stdout();
}

fn read_exact(out: u8[>..]&, size: i64) {
    while out.len < size {
        if !read_stdin(out, min(4096, size - out.len)) {
            fail("truncated debugger input");
        }
    }
}

// An explorer process decodes one bounded module once. The only request
// is a choice prefix. All guest Stores are recreated for every leaf.
fn walk(
    eng: wrt::Engine&,
    d: wdebug::Session&,
    p: wdebug::Schedule&
) {
    p.synthetic = true;
    var line: u8[>..] = [];
    var out: u8[>..] = [];
    while command(line) {
        let prefix = if line[..] == "-" { "" } else { line[..] };
        check(wdebug::run_workers(
            eng,
            d,
            p,
            prefix,
            wdebug::Execution.Scan
        ));
        out.clear();
        out.append(p.choices);
        out.push(' ');
        for mask in p.masks {
            out.push(mask + 64);
        }
        out.push(' ');
        worker_flags(out, p);
        format(out, " ", p.dispatches);
        out.push(10);
        write_stdout(out);
        flush_stdout();
    }
}

fn benchmark_workers(
    eng: wrt::Engine&,
    d: wdebug::Session&,
    p: wdebug::Schedule&,
    prefix: const u8[:],
    n: i64,
    plain: bool
) {
    if n == 0 {
        fail("expected 1..1000 iterations");
    }
    p.synthetic = true;
    var normal: i64 = 0;
    var recording: i64 = 0;
    var replay: i64 = 0;
    for i in n + 1 {
        let start = clock_ns();
        check(wdebug::run_workers(
            eng,
            d,
            p,
            prefix,
            wdebug::Execution.Normal
        ));
        let end = clock_ns();
        if i > 0 {
            normal += end - start;
        }
        if plain { continue; }
        let count = p.dispatches;
        let deadlock = p.deadlocked;
        let failed = p.failed;
        let before = clock_ns();
        check(wdebug::run_workers(
            eng,
            d,
            p,
            prefix
        ));
        let mid = clock_ns();
        check(wdebug::run_workers(
            eng,
            d,
            p,
            "",
            wdebug::Execution.Replay
        ));
        let done = clock_ns();
        if count != p.dispatches ||
            deadlock != p.deadlocked ||
            failed != p.failed {
            fail("baseline outcome changed");
        }
        if i > 0 {
            recording += mid - before;
            replay += done - mid;
        }
    }
    var out: u8[>..] = [];
    format(
        out,
        "iterations=",
        n,
        " normal_ns=",
        normal / n
    );
    if !plain {
        format(
            out,
            " record_ns=",
            recording / n,
            " replay_ns=",
            replay / n
        );
    }
    format(
        out,
        " dispatches=",
        p.dispatches,
        "\n"
    );
    write_stdout(out);
}

fn main() {
    let a = args();
    if a.len < 5 {
        fail("use goose-tools debug --help");
        return;
    }
    let trace = a[1] == "--trace";
    let scheduled = a[1] == "--parallel" || a[1] == "--parallel-export";
    let start = if scheduled { 7 } else { 5 };
    if a.len < start ||
        (!scheduled &&
            !trace &&
            a[1] != "--module" &&
            a[1] != "--export" &&
            a[1] != "--walk") {
        fail("use goose-tools debug --help");
        return;
    }
    let size = number(
        a[2],
        if trace {
            wdebug::SCHEDULE_LIMIT
        } else { 1048576 }
    );
    let other = number(a[4], 1048576);
    // Drain both bounded file payloads before validating the run. Otherwise
    // an early error leaves the launcher writing to a closed pipe.
    var raw: u8[>..] = [];
    var patch: u8[>..] = [];
    read_exact(raw, size);
    read_exact(patch, other);
    let input = number(a[3], 1000000);
    var pool = wdec::Module {};
    var eng = wrt::Engine {
        pool: pool,
        ..
    };
    var d = wdebug::Session {};
    var p = wdebug::Schedule {
        input: input,
        ..
    };
    var record = wdebug::Run {
        mode: wdebug::Mode.Record,
        input: input
    };
    if trace {
        if raw.len >= 8 && raw[..8] == wdebug::SCHEDULE_MAGIC {
            check(wdebug::open_schedule(
                eng,
                d,
                p,
                raw
            ));
        }
        else {
            check(wdebug::open_trace(
                eng,
                d,
                raw,
                record
            ));
        }
        write_stdout("Recording reopened and state verified.\n");
    } else {
        check(wdebug::prepare(
            eng,
            d,
            raw,
            scheduled || a[1] == "--walk"
        ));
        if a[1] == "--walk" {
            walk(eng, d, p);
            return;
        }
        let prefix = if scheduled && a[5] != "-" { a[5] } else { "" };
        if a.len == start + 2 &&
            other == 0 &&
            (a[start] == "--bench" || a[start] == "--normal") {
            let n = number(a[start + 1], 1000);
            let plain = a[start] == "--normal";
            if scheduled {
                benchmark_workers(
                    eng,
                    d,
                    p,
                    prefix,
                    n,
                    plain
                );
            }
            else {
                benchmark(
                    eng,
                    d,
                    input,
                    n,
                    plain
                );
            }
            return;
        }
        if scheduled {
            p.synthetic = a[6] != "live";
            let mode = if p.synthetic {
                wdebug::Execution.Exact
            } else {
                wdebug::Execution.Record
            };
            check(wdebug::run_workers(
                eng,
                d,
                p,
                prefix,
                mode
            ));
            if p.synthetic {
                var flags: u8[>..] = [];
                worker_flags(flags, p);
                if flags[..] != a[6] {
                    fail("explored result changed during recording");
                }
                verify_all(
                    eng,
                    d,
                    p,
                    false
                );
            }
        } else {
            check(wdebug::execute(eng, d, record));
        }
        if a[1] == "--export" || a[1] == "--parallel-export" {
            if !p.verified {
                verify_all(
                    eng,
                    d,
                    p,
                    false
                );
            }
            var bytes: u8[>..] = [];
            if p.active {
                check(wdebug::save_schedule(
                    raw,
                    d,
                    p,
                    bytes
                ));
            }
            else {
                check(wdebug::save_trace(raw, d, bytes));
            }
            write_stdout(bytes);
            flush_stdout();
            return;
        }
    }
    if p.active {
        worker_banner(p);
    }
    if d.trap != wtype::TrapCode.None {
        write_stdout("Guest trapped after ");
        let at = if p.active {
            p.blocked[p.failed].stop
        } else { d.stops.len - 1 };
        show(
            eng,
            d,
            at,
            false
        );
        write_stdout(d.reason);
        write_stdout("\n");
    }
    var report: u8[>..] = [];
    var focus = -1;
    if other > 0 {
        if !p.verified {
            verify_all(
                eng,
                d,
                p,
                false
            );
        }
        if p.active {
            check(parallel_comparison(
                eng,
                d,
                p,
                patch,
                report,
                focus
            ));
        }
        else {
            check(compare_runs(
                eng,
                d,
                record,
                patch,
                report,
                focus
            ));
        }
        write_stdout(report);
    }
    if a.len == start {
        interactive(
            eng,
            d,
            p,
            report,
            focus
        );
        return;
    }
    if !p.active {
        var summary: u8[>..] = [];
        format(
            summary,
            "recorded stops=",
            d.stops.len,
            " events=",
            d.events.len,
            " "
        );
        outcome(summary, d, record);
        summary.push(10);
        write_stdout(summary);
    }
    var pos: i64 = -1;
    for cmd in a[start..] {
        if cmd == "replay" {
            verify_all(
                eng,
                d,
                p,
                true
            );
            pos = d.stops.len;
            continue;
        }
        if cmd == "events" {
            if p.active {
                worker_events(p);
            } else {
                events(d);
            }
            continue;
        }
        if p.active {
            if cmd == "threads" || cmd == "shared" {
                worker_state(
                    eng,
                    d,
                    p,
                    max(0, pos),
                    max(0, pos),
                    cmd == "shared"
                );
                continue;
            }
            if cmd == "races" {
                worker_races(eng, d, p);
                continue;
            }
            if cmd == "deadlock" {
                worker_deadlock(eng, d, p);
                continue;
            }
            if cmd == "schedule" {
                worker_turns(p);
                continue;
            }
        }
        if cmd == "step" {
            pos++;
        }
        else if cmd == "back" {
            pos--;
        }
        else if cmd.len > 6 && cmd[..6] == "break=" {
            pos = breakpoint(
                eng,
                d,
                pos,
                cmd[6..]
            );
        }
        else if starts_with(cmd, "goto=") {
            pos = number(cmd[5..], d.stops.len - 1);
        }
        else if cmd == "locals" && pos >= 0 && pos < d.stops.len {
            show(
                eng,
                d,
                pos,
                true
            );
            continue;
        }
        else {
            fail("unknown command or no current stop");
        }
        if pos < 0 || pos >= d.stops.len {
            fail("outside recorded stops");
        }
        let _ = seek(
            eng,
            d,
            p,
            pos,
            false
        );
    }
}
