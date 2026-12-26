import std;
import os;
import types.error;
import decode.module;
import runtime.store;
import goose_host.replay;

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
    if !ok || n < 0 || n > maximum { fail("number out of range"); }
    return n;
}

fn show(eng: const wrt::Engine&, d: const wdebug::Session&, pos: i64, locals: bool) {
    if pos < 0 || pos >= d.stops.len { fail("no current stop"); return; }
    let stop = d.stops[pos];
    let row = d.points[stop.point];
    var line: u8[>..] = [];
    format(line, "#", pos, " ", wrt::eng_mod_slice(eng, 0, row.file), ":", row.line);
    if locals {
        for i in row.count {
            let name = d.locals[row.first + i].name;
            format(line, " ", wrt::eng_mod_slice(eng, 0, name), "=", d.values[stop.first + i]);
        }
    }
    line.push(10);
    write_stdout(line);
}

fn breakpoint(eng: const wrt::Engine&, d: const wdebug::Session&, pos: i64, spec: const u8[:]) -> i64 {
    for i in pos + 1..d.stops.len {
        let row = d.points[d.stops[i].point];
        var location: u8[>..] = [];
        format(location, wrt::eng_mod_slice(eng, 0, row.file), ":", row.line);
        if location[..] == spec { return i; }
    }
    fail("no matching source stop ahead");
    return -1;
}

fn benchmark(eng: wrt::Engine&, d: wdebug::Session&, input: i64, n: i64, plain: bool) {
    if n == 0 { fail("expected 1..1000 iterations"); }
    var normal:    i64 = 0;
    var recording: i64 = 0;
    var replay:    i64 = 0;
    for i in 0..n + 1 {
        var live = wdebug::Run { mode: wdebug::Mode.Normal, input: input };
        let begin = clock_ns();
        check(wdebug::execute(eng, d, live));
        let end = clock_ns();
        if i > 0 { normal += end - begin; }
        if plain { continue; }
        var record = wdebug::Run { mode: wdebug::Mode.Record, input: input };
        var verify = wdebug::Run { mode: wdebug::Mode.Replay, input: 0 };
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
    format(msg, "iterations=", n, " normal_ns=", normal / n);
    if !plain { format(msg, " record_ns=", recording / n, " replay_ns=", replay / n); }
    msg.push(10);
    write_stdout(msg);
}

fn seek(eng: wrt::Engine&, d: wdebug::Session&, pos: i64) {
    var run = wdebug::Run { mode: wdebug::Mode.Replay, input: 0, until: pos };
    check(wdebug::execute(eng, d, run));
    show(eng, d, pos, false);
}

fn replay(eng: wrt::Engine&, d: wdebug::Session&) {
    var verify = wdebug::Run { mode: wdebug::Mode.Replay, input: 0 };
    check(wdebug::execute(eng, d, verify));
    var msg: u8[>..] = [];
    format(msg, "replay matched worker=", verify.worker, " memory_bytes=", d.memory_bytes, "\n");
    write_stdout(msg);
}

const HELP: const u8[:] = """
    break FILE:LINE    set a breakpoint (or break LINE in the current file)
    breakpoints        show active breakpoints
    clear [FILE:LINE]  remove a breakpoint or clear all
    continue           resume to the next breakpoint or the end
    step / back        move forward / backward one recorded statement
    locals             inspect the current mapped values
    list               list recorded stops (* marks breakpoints)
    restart            return to the first stop in this recording
    replay             verify the entire recording through completion
    help / quit        show commands / leave the debugger

    """;

// Each breakpoint applies to every visit to the same source location.
// Display labels from the module are never opened as filesystem paths.
fn mark(eng: const wrt::Engine&, d: const wdebug::Session&, pos: i64,
        marked: bool[:], spec: const u8[:], enabled: bool) {
    let current = d.points[d.stops[min(pos, d.stops.len - 1)].point];
    let file = wrt::eng_mod_slice(eng, 0, current.file);
    var found = false;
    for stop, i in d.stops {
        let row = d.points[stop.point];
        let path = wrt::eng_mod_slice(eng, 0, row.file);
        var location: u8[>..] = [];
        format(location, path, ":", row.line);
        if location[..] == spec || (path == file && location[path.len + 1..] == spec) {
            marked[i] = enabled;
            if !found {
                write_stdout(if enabled { "breakpoint set " } else { "breakpoint cleared " });
                write_stdout(location);
                write_stdout("\n");
            }
            found = true;
        }
    }
    if !found { write_stdout("no matching recorded location (try list)\n"); }
}

// Bound input even on a pipe. Drain a long command without parsing a prefix.
fn command(line: u8[>..]&) -> bool {
    line.clear();
    var byte: u8[>..] = [];
    loop {
        byte.clear();
        if !read_stdin(byte, 1) { return line.len > 0; }
        if byte[0] == 10 { return true; }
        if line.len <= 1024 { line.push(byte[0]); }
    }
}

fn interactive(eng: wrt::Engine&, d: wdebug::Session&) {
    var marked: bool[>..] = [];
    marked.resize(d.stops.len, false);
    var pos: i64 = 0;
    write_stdout("Recorded execution. Type help for commands.\n");
    seek(eng, d, pos);
    var line: u8[>..] = [];
    loop {
        write_stdout("(goose) ");
        flush_stdout();
        if !command(line) { write_stdout("\n"); break; }
        if line.len > 1024 { write_stdout("command exceeds 1024 bytes\n"); continue; }
        let cmd = trim(line);
        if cmd.len == 0 { continue; }
        if cmd == "quit" || cmd == "q" { break; }
        if cmd == "help" || cmd == "?" { write_stdout(HELP); continue; }
        if cmd == "list" || cmd == "breakpoints" {
            var any = false;
            for i in d.stops.len {
                if cmd == "breakpoints" && !marked[i] { continue; }
                write_stdout(if i == pos { "> " } else { "  " });
                write_stdout(if marked[i] { "* " } else { "  " });
                show(eng, d, i, false);
                any = true;
            }
            if !any { write_stdout("no breakpoints\n"); }
            continue;
        }
        if cmd == "clear" {
            for i in marked.len { marked[i] = false; }
            write_stdout("all breakpoints cleared\n");
            continue;
        }
        if cmd.len > 6 && (cmd[..6] == "break " || cmd[..6] == "break=" || cmd[..6] == "clear ") {
            mark(eng, d, pos, marked, trim(cmd[6..]), cmd[..6] != "clear ");
            continue;
        }
        if cmd == "locals" || cmd == "l" {
            if pos == d.stops.len { write_stdout("at end, use back or restart\n"); }
            else {
                show(eng, d, pos, true);
                if d.points[d.stops[pos].point].count == 0 { write_stdout("no mapped locals\n"); }
            }
            continue;
        }
        var next = pos;
        if cmd == "step" || cmd == "s" { next++; }
        else if cmd == "back" || cmd == "b" { next--; }
        else if cmd == "restart" { next = 0; }
        else if cmd == "replay" { next = d.stops.len; }
        else if cmd == "continue" || cmd == "c" {
            next++;
            while next < marked.len && !marked[next] { next++; }
        } else { write_stdout("unknown command (try help)\n"); continue; }
        if next < 0 { write_stdout("already at first stop\n"); continue; }
        if next > d.stops.len { write_stdout("at end, use back or restart\n"); continue; }
        if next == d.stops.len { replay(eng, d); }
        else { seek(eng, d, next); }
        pos = next;
    }
    flush_stdout();
}

fn main() {
    let a = args();
    let prompt = a.len == 5 && a[1] == "--interactive" && a[3] == "--input";
    if !prompt && (a.len < 4 || a[1] != "--input") { fail("expected --input N"); return; }
    let input = number(a[if prompt { 4 } else { 2 }], 1000000);
    var raw: u8[>..] = [];
    if prompt {
        let size = number(a[2], 1048576);
        while raw.len < size {
            if !read_stdin(raw, min(4096, size - raw.len)) { fail("truncated module"); }
        }
    } else {
        while read_stdin(raw, 4096) {
            if raw.len > 1048576 { fail("module exceeds 1 MiB"); }
        }
    }
    var pool = wdec::Module {};
    var eng = wrt::Engine { pool: pool, .. };
    var d = wdebug::Session {};
    check(wdebug::prepare(eng, d, raw));
    if a.len == 5 && (a[3] == "--bench" || a[3] == "--normal") {
        benchmark(eng, d, input, number(a[4], 1000), a[3] == "--normal");
        return;
    }
    var record = wdebug::Run { mode: wdebug::Mode.Record, input: input };
    check(wdebug::execute(eng, d, record));
    if prompt { interactive(eng, d); return; }
    var summary: u8[>..] = [];
    format(summary, "recorded stops=", d.stops.len, " events=", d.events.len, " worker=", record.worker, "\n");
    write_stdout(summary);
    var pos: i64 = -1;
    for cmd in a[3..] {
        if cmd == "locals" { show(eng, d, pos, true); continue; }
        if cmd == "replay" {
            replay(eng, d);
            pos = d.stops.len;
            continue;
        }
        if cmd == "step" { pos++; }
        else if cmd == "back" { pos--; }
        else if cmd.len > 6 && cmd[..6] == "break=" { pos = breakpoint(eng, d, pos, cmd[6..]); }
        else { fail("unknown command"); }
        if pos < 0 || pos >= d.stops.len { fail("outside recorded stops"); }
        seek(eng, d, pos);
    }
}
