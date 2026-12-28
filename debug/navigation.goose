import std;
import os;
import runtime.store;
import goose_host.replay;
import display;

// Search adjacent observations of the same symbol in a single invocation.
// Never confuse a child frame, a new loop binding or a shadow with a write.
// A stop describes state *before* executing its statement, so a reverse
// watch lands on the earlier stop and a forward watch on the later one.
fn changed(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    name: const u8[:],
    reverse: bool
) -> i64 {
    let i = local_index(
        eng,
        d,
        pos,
        name
    );
    if i < 0 {
        write_stdout("no such mapped local in this frame\n");
        return -1;
    }
    let item = d.locals[d.points[d.stops[pos].point].first + i];
    let bits = d.values[d.stops[pos].first + i];
    var at = pos;
    while at >= 0 {
        var other = d.stops[at].previous;
        if !reverse {
            other = at + 1;
            while other < d.stops.len &&
                (d.stops[other].tid != d.stops[at].tid ||
                    d.stops[other].depth > d.stops[at].depth) {
                other++;
            }
            if other >= d.stops.len || d.stops[other].previous != at { break; }
        }
        if other < 0 { break; }
        let stop = d.stops[other];
        let row = d.points[stop.point];
        var index = -1;
        for j in row.count {
            let there = d.locals[row.first + j];
            if there.symbol == item.symbol &&
                there.scalar == item.scalar &&
                wrt::eng_mod_slice(eng, 0, there.name) == name {
                index = j;
                break;
            }
        }
        if index < 0 {
            if reverse {
                var out: u8[>..] = [];
                format(
                    out,
                    name,
                    " first visible at #",
                    at,
                    " = "
                );
                value_text(out, item.scalar, bits);
                format(
                    out,
                    ". Returning to #",
                    other,
                    " before it entered scope.\n"
                );
                write_stdout(out);
                return other;
            }
            break;
        }
        let value = d.values[stop.first + index];
        if value != bits {
            var out: u8[>..] = [];
            format(out, name, " changed ");
            value_text(out, item.scalar, if reverse { value } else { bits });
            out.append(" -> ");
            value_text(out, item.scalar, if reverse { bits } else { value });
            format(
                out,
                " between #",
                min(at, other),
                " and #",
                max(at, other),
                "\n"
            );
            write_stdout(out);
            return other;
        }
        at = other;
    }
    write_stdout("no observed change in this scope and invocation\n");
    return -1;
}

fn select_frame(
    d: const wdebug::Session&,
    pos: i64,
    current: i64,
    cmd: u8[:]
) -> i64 {
    if cmd == "up" {
        return d.stops[current].caller;
    }
    var at = pos;
    if cmd == "down" {
        while at >= 0 && d.stops[at].caller != current {
            at = d.stops[at].caller;
        }
        return at;
    }
    let n, ok = parse_int(trim(cmd[6..]));
    if !ok || n < 0 || n > d.stops.len { return -1; }
    for i in n {
        if at < 0 { return -1; }
        at = d.stops[at].caller;
    }
    return at;
}

fn step_past(
    d: const wdebug::Session&,
    pos: i64,
    finish: bool
) -> i64 {
    if pos >= d.stops.len { return pos + 1; }
    let depth = d.stops[pos].depth;
    var at = pos + 1;
    while at < d.stops.len {
        if d.stops[at].tid != d.stops[pos].tid {
            at++;
            continue;
        }
        // An expression can make multiple calls at the same depth.
        // Only a continuation of this invocation counts as the next line.
        if d.stops[at].depth < depth || (!finish && d.stops[at].previous == pos) {
            break;
        }
        at++;
    }
    return at;
}

// Conditions are evaluated over recorded scalars. No user expression,
// function call or string from the module is evaluated as Goose code.
fn relation(
    op: const u8[:],
    equal: bool,
    less: bool
) -> bool {
    if op == "==" { return equal; }
    if op == "!=" { return !equal; }
    if op == "<" { return less; }
    if op == "<=" {
        return less || equal;
    }
    if op == ">" {
        return !less && !equal;
    }
    return !less;
}

fn signed_value(tag: u32, bits: i64) -> i64 {
    if tag == 2 { return bits as! i8; }
    if tag == 3 { return bits as! i16; }
    if tag == 4 { return bits as! i32; }
    return bits;
}

fn matches(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    name: const u8[:],
    op: const u8[:],
    rhs: const u8[:]
) -> bool {
    if name == "$tid" && d.stops[pos].tid >= 0 {
        let n, ok = parse_int(rhs);
        return ok && relation(op, d.stops[pos].tid == n, d.stops[pos].tid < n);
    }
    let i = local_index(
        eng,
        d,
        pos,
        name
    );
    if i < 0 { return false; }
    let stop = d.stops[pos];
    let row = d.points[stop.point];
    let tag = d.locals[row.first + i].scalar;
    if tag > 9 { return false; }
    let left = d.values[stop.first + i];
    let j = local_index(
        eng,
        d,
        pos,
        rhs
    );
    if j >= 0 && d.locals[row.first + j].scalar != tag { return false; }
    if tag >= 6 {
        let n, ok = parse_uint(rhs);
        if !ok && j < 0 { return false; }
        let a = left as! u64;
        let b = if j >= 0 {
            d.values[stop.first + j] as! u64
        } else { n };
        return relation(op, a == b, a < b);
    }
    let n, ok = parse_int(rhs);
    var b = n;
    if j >= 0 {
        b = signed_value(tag, d.values[stop.first + j]);
    }
    else if tag == 1 && (rhs == "true" || rhs == "false") {
        b = if rhs == "true" { 1 } else { 0 };
    }
    else if !ok { return false; }
    let a = signed_value(tag, left);
    return relation(op, a == b, a < b);
}

fn mark(
    eng: const wrt::Engine&,
    d: const wdebug::Session&,
    pos: i64,
    marked: bool[:],
    spec: u8[:],
    enabled: bool
) {
    let current = d.points[d.stops[min(pos, d.stops.len - 1)].point];
    let file = wrt::eng_mod_slice(eng, 0, current.file);
    let at = find(spec, " if ");
    let end = if at < 0 { spec.len } else { at };
    let target = trim(spec[..end]);
    let fields = words(spec[if at < 0 { spec.len } else { at + 4 }..]);
    if at >= 0 &&
        (fields.len != 3 ||
            (fields[1] != "==" &&
                fields[1] != "!=" &&
                fields[1] != ">" &&
                fields[1] != ">=" &&
                fields[1] != "<" &&
                fields[1] != "<=")) {
        write_stdout("expected a condition like break 13 if i == 1\n");
        return;
    }
    var selected: bool[>..] = [];
    var location: u8[>..] = [];
    for row in d.points {
        location.clear();
        let path = wrt::eng_mod_slice(eng, 0, row.file);
        format(
            location,
            path,
            ":",
            row.line
        );
        selected.push(
            location[..] == target ||
                (path == file && location[path.len + 1..] == target)
        );
    }
    var hits = 0;
    for stop, i in d.stops {
        if !selected[stop.point] { continue; }
        if at >= 0 && !matches(
            eng,
            d,
            i,
            fields[0],
            fields[1],
            fields[2]
        ) { continue; }
        marked[i] = enabled;
        if hits == 0 {
            let row = d.points[stop.point];
            location.clear();
            format(
                location,
                wrt::eng_mod_slice(eng, 0, row.file),
                ":",
                row.line
            );
        }
        hits++;
    }
    if hits == 0 {
        write_stdout("no matching recorded location or condition (try list)\n");
        return;
    }
    write_stdout(if enabled { "breakpoint set " } else {
            "breakpoint cleared "
        });
    if at >= 0 {
        location.append(spec[at..]);
    }
    format(
        location,
        " (visits=",
        hits,
        ")\n"
    );
    write_stdout(location);
}
