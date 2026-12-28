import std;
import os;
import binary;
import types.error;
import decode.module;
import runtime.store;
import goose_host.replay;

fn scalar_name(tag: u32) -> const u8[:] {
    if tag == 1 { return "bool"; }
    if tag == 2 { return "i8"; }
    if tag == 3 { return "i16"; }
    if tag == 4 { return "i32"; }
    if tag == 5 { return "i64"; }
    if tag == 6 { return "u8"; }
    if tag == 7 { return "u16"; }
    if tag == 8 { return "u32"; }
    if tag == 9 { return "u64"; }
    if tag == 10 { return "f32"; }
    return "f64";
}

fn value_text(
    out: u8[>..]&,
    tag: u32,
    bits: i64
) {
    if tag == 1 {
        format(out, bits != 0);
    }
    else if tag == 2 {
        format(out, (bits as! i8) as i64);
    }
    else if tag == 3 {
        format(out, (bits as! i16) as i64);
    }
    else if tag == 4 {
        format(out, (bits as! i32) as i64);
    }
    else if tag == 5 {
        format(out, bits);
    }
    else if tag == 6 {
        format(out, (bits as! u8) as i64);
    }
    else if tag == 7 {
        format(out, (bits as! u16) as i64);
    }
    else if tag == 8 {
        format(out, bits as! u32);
    }
    else if tag == 9 {
        format(out, bits as! u64);
    }
    else if tag == 10 {
        format(out, binary::f32_of_bits(bits as! u32));
    }
    else {
        format(out, binary::f64_of_bits(bits as! u64));
    }
}

fn location(
    out: u8[>..]&,
    eng: const wrt::Engine&,
    row: wdebug::Point
) {
    format(
        out,
        wrt::eng_mod_slice(eng, 0, row.file),
        ":",
        row.line
    );
}

fn function_name(
    out: u8[>..]&,
    eng: const wrt::Engine&,
    row: wdebug::Point
) {
    if row.name.end > row.name.start {
        out.append(wrt::eng_mod_slice(eng, 0, row.name));
    }
    else {
        format(
            out,
            "func[",
            row.function,
            "]"
        );
    }
}

fn show(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    locals: bool
) {
    let stop = d.stops[pos];
    let row = d.points[stop.point];
    var line: u8[>..] = [];
    format(
        line,
        "#",
        pos,
        " "
    );
    if stop.tid >= 0 {
        format(
            line,
            "[T",
            stop.tid,
            "] "
        );
    }
    location(line, eng, row);
    if locals {
        for i in row.count {
            let item = d.locals[row.first + i];
            let name = wrt::eng_mod_slice(eng, 0, item.name);
            format(line, " ", name);
            if local_index(
                eng,
                d,
                pos,
                name
            ) != i {
                line.append("[outer]");
            }
            line.push('=');
            value_text(line, item.scalar, d.values[stop.first + i]);
        }
    }
    line.push(10);
    write_stdout(line);
}

fn source(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    context: bool
) {
    let row = d.points[d.stops[pos].point];
    if row.source.end == row.source.start {
        if context {
            write_stdout("no source excerpt in this map\n");
        }
        return;
    }
    var out: u8[>..] = [];
    if !context {
        out.append("    ");
        function_name(out, eng, row);
        out.append(" | ");
        out.append(wrt::eng_mod_slice(eng, 0, row.source));
        out.push(10);
    } else {
        let line: i64 = row.line;
        for n in max(1, line - 3)..line + 4 {
            for p in d.points {
                if p.function != row.function ||
                    p.line != n ||
                    wrt::eng_mod_slice(eng, 0, p.file) != wrt::eng_mod_slice(
                        eng,
                        0,
                        row.file
                    ) { continue; }
                format(
                    out,
                    if n == line { " > " } else { "   " },
                    n,
                    " | ",
                    wrt::eng_mod_slice(eng, 0, p.source),
                    "\n"
                );
                break;
            }
        }
    }
    write_stdout(out);
}

fn stack_trace(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    selected: i64
) {
    var at = pos;
    var depth = 0;
    var line: u8[>..] = [];
    while at >= 0 {
        let row = d.points[d.stops[at].point];
        line.clear();
        format(
            line,
            if at == selected { "> " } else { "  " },
            "frame ",
            depth,
            " "
        );
        function_name(line, eng, row);
        line.append(" at ");
        location(line, eng, row);
        if depth > 0 {
            line.append(" (before call)");
        }
        line.push(10);
        write_stdout(line);
        depth++;
        at = d.stops[at].caller;
    }
}

fn local_index(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    name: const u8[:]
) -> i64 {
    let row = d.points[d.stops[pos].point];
    var i = row.count;
    while i > 0 {
        i--;
        if wrt::eng_mod_slice(eng, 0, d.locals[row.first + i].name) == name {
            return i;
        }
    }
    return -1;
}

fn inspect_local(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    name: const u8[:]
) {
    let stop = d.stops[pos];
    let row = d.points[stop.point];
    let i = local_index(
        eng,
        d,
        pos,
        name
    );
    if i < 0 {
        write_stdout("no such mapped local in this frame\n");
        return;
    }
    let item = d.locals[row.first + i];
    var out: u8[>..] = [];
    format(
        out,
        name,
        " (",
        scalar_name(item.scalar),
        ") = "
    );
    value_text(out, item.scalar, d.values[stop.first + i]);
    out.push(10);
    write_stdout(out);
}

fn events(d: const wdebug::Session&) {
    var line: u8[>..] = [];
    if d.events.len == 0 {
        write_stdout("no host events\n");
    }
    for e, i in d.events {
        line.clear();
        format(
            line,
            "#",
            i,
            " "
        );
        if e.op == wdebug::Op.Input {
            format(line, "input=", e.value);
        }
        else if e.op == wdebug::Op.Clock {
            format(line, "clock_ns=", e.value);
        }
        else if e.op == wdebug::Op.Random {
            format(line, "random=", e.value as! u64);
        }
        else {
            format(line, "dispatch=", e.value);
        }
        line.push(10);
        write_stdout(line);
    }
}
