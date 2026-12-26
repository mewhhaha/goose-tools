import std;
import os;
import types.error;
import decode.module;
import runtime.store;
import goose_host.trace;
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
    pos: i64,
    prompt: bool
) -> i64 {
    var run = wdebug::Run {
        mode: wdebug::Mode.Replay,
        input: 0,
        until: pos
    };
    check(wdebug::execute(eng, d, run));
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
    report: bool
) {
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
    report: const u8[:],
    focus: i64
) {
    var marked: bool[>..] = [];
    marked.resize(d.stops.len, false);
    var pos = max(0, focus);
    if focus < 0 && d.trap != wtype::TrapCode.None {
        pos = d.stops.len - 1;
    }
    var selected = pos;
    write_stdout("Recorded execution. Type help for commands.\n");
    var restored = seek(
        eng,
        d,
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
            continue;
        }
        if cmd == "stats" {
            var out: u8[>..] = [];
            format(
                out,
                "stops=",
                d.stops.len,
                " events=",
                d.events.len,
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
            events(d);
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
            (cmd[..6] == "break " ||
                cmd[..6] == "break=" ||
                cmd[..6] == "clear ") {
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
            starts_with(
                cmd,
                "p "
            ) {
            if pos == d.stops.len {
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
                    pos,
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
                    pos,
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
        if cmd == "step" || cmd == "s" {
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
            next = step_past(d, pos, cmd == "finish");
        } else if cmd == "rnext" ||
            cmd == "reverse-next" ||
            cmd == "rfinish" ||
            cmd == "reverse-finish" {
            let finish = cmd == "rfinish" || cmd == "reverse-finish";
            if pos == d.stops.len {
                if finish {
                    write_stdout("at end, use back or restart\n");
                    continue;
                }
                next--;
            } else {
                let stop = d.stops[pos];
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
            verify_all(eng, d, true);
            restored = 0;
        }
        else {
            restored = seek(
                eng,
                d,
                next,
                true
            );
        }
        pos = next;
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

fn main() {
    let a = args();
    if a.len < 5 ||
        (a[1] != "--module" &&
            a[1] != "--trace" &&
            a[1] != "--export") {
        fail("use goose-tools debug --help");
        return;
    }
    let trace = a[1] == "--trace";
    let size = number(a[2], if trace { wdebug::TRACE_LIMIT } else { 1048576 });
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
    var record = wdebug::Run {
        mode: wdebug::Mode.Record,
        input: input
    };
    if trace {
        check(wdebug::open_trace(
            eng,
            d,
            raw,
            record
        ));
        write_stdout("Recording reopened and state verified.\n");
    } else {
        check(wdebug::prepare(eng, d, raw));
        if a.len == 7 &&
            other == 0 &&
            (a[5] == "--bench" ||
                a[5] == "--normal") {
            benchmark(
                eng,
                d,
                input,
                number(a[6], 1000),
                a[5] == "--normal"
            );
            return;
        }
        check(wdebug::execute(eng, d, record));
        if a[1] == "--export" {
            verify_all(eng, d, false);
            var bytes: u8[>..] = [];
            check(wdebug::save_trace(raw, d, bytes));
            write_stdout(bytes);
            flush_stdout();
            return;
        }
    }
    if d.trap != wtype::TrapCode.None {
        write_stdout("Guest trapped after ");
        show(
            eng,
            d,
            d.stops.len - 1,
            false
        );
        write_stdout(d.reason);
        write_stdout("\n");
    }
    var report: u8[>..] = [];
    var focus = -1;
    if other > 0 {
        verify_all(eng, d, false);
        check(compare_runs(
            eng,
            d,
            record,
            patch,
            report,
            focus
        ));
        write_stdout(report);
    }
    if a.len == 5 {
        interactive(
            eng,
            d,
            report,
            focus
        );
        return;
    }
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
    var pos: i64 = -1;
    for cmd in a[5..] {
        if cmd == "replay" {
            verify_all(eng, d, true);
            pos = d.stops.len;
            continue;
        }
        if cmd == "events" {
            events(d);
            continue;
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
            pos,
            false
        );
    }
}
