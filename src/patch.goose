// Read-only unified diffs. The caller supplies verified line boundaries.
// Use that knowledge instead of guessing an alignment from repeated text.
import std;
import paths;

struct LineChange {
    a: i64,
    b: i64,
    x: i64,
    y: i64,
}

root struct LinePatch {
    old: i64[>..] = [],
    new: i64[>..] = [],
    edits: LineChange[>..] = [],
}

// Include LF in the preceding line. The final offset is always a sentinel.
fn patch_lines(src: const u8[:], offsets: i64[>..]&) {
    offsets.clear();
    offsets.push(0);
    for c, i in src {
        if c == '\n' {
            offsets.push(i + 1);
        }
    }
    if offsets[offsets.len - 1] != src.len {
        offsets.push(src.len);
    }
}

fn patch_open(
    changes: LinePatch&,
    before: const u8[:],
    after: const u8[:]
) {
    changes.edits.clear();
    patch_lines(before, changes.old);
    patch_lines(after, changes.new);
}

// Drop unchanged leading and trailing lines within an anchor interval.
fn patch_interval(
    changes: LinePatch&,
    before: const u8[:],
    after: const u8[:],
    region: LineChange
) {
    var r = region;
    while r.a < r.b &&
        r.x < r.y &&
        before[changes.old[r.a]..changes.old[r.a + 1]] == after[changes.new[r.x]..changes.new[r.x + 1]] {
        r.a++;
        r.x++;
    }
    while r.a < r.b &&
        r.x < r.y &&
        before[changes.old[r.b - 1]..changes.old[r.b]] == after[changes.new[r.y - 1]..changes.new[r.y]] {
        r.b--;
        r.y--;
    }
    if r.a != r.b || r.x != r.y {
        changes.edits.push(r);
    }
}

fn patch_name(
    out: u8[>..]&,
    prefix: const u8[:],
    name: const u8[:]
) {
    // Git's C-quoted spelling prevents a tab, newline or quote in a
    // file name from terminating the header or starting another one.
    var quote = false;
    for c in name {
        if c <= 32 ||
            c == 127 ||
            c == '"' ||
            c == '\\' {
            quote = true;
            break;
        }
    }
    if quote {
        out.push('"');
    }
    out.append(prefix);
    for c in name {
        if c < 32 || c == 127 {
            out.push('\\');
            out.push("01234567"[c >> 6]);
            out.push("01234567"[(c >> 3) & 7]);
            out.push("01234567"[c & 7]);
        } else {
            if c == '"' || c == '\\' {
                out.push('\\');
            }
            out.push(c);
        }
    }
    if quote {
        out.push('"');
    }
    out.push('\n');
}

fn patch_header(out: u8[>..]&, path: const u8[:]) {
    var full: u8[>..] = [];
    var cwd: u8[>..] = [];
    var base = 0;
    var local = true;
    if absolute_path(path, full) && absolute_path(".", cwd) {
        if cwd.len > 1 {
            cwd.push('/');
        }
        local = starts_with(full, cwd);
        if local {
            base = cwd.len;
        }
    } else {
        full.clear();
        full.append(path);
        local = !starts_with(path, "/") && !has_parent_part(path);
    }
    out.append("--- ");
    patch_name(out, if local { "a/" } else { "" }, full[base..]);
    out.append("+++ ");
    patch_name(out, if local { "b/" } else { "" }, full[base..]);
}

fn patch_range(
    out: u8[>..]&,
    start: i64,
    end: i64
) {
    let count = end - start;
    format(out, if count == 0 { start } else { start + 1 });
    if count != 1 {
        format(out, ",", count);
    }
}

fn patch_emit(
    out: u8[>..]&,
    marker: u8,
    src: const u8[:],
    offsets: const i64[:],
    start: i64,
    end: i64
) {
    for i in start..end {
        let line = src[offsets[i]..offsets[i + 1]];
        out.push(marker);
        out.append(line);
        if line[line.len - 1] != '\n' {
            out.append("\n\\ No newline at end of file\n");
        }
    }
}

fn patch_write(
    out: u8[>..]&,
    path: const u8[:],
    before: const u8[:],
    after: const u8[:],
    changes: const LinePatch&
) {
    if changes.edits.len == 0 { return; }
    patch_header(out, path);
    var i = 0;
    while i < changes.edits.len {
        let first = changes.edits[i];
        var last = i;
        // Three lines of context on each side. Merge touching hunks.
        while last + 1 < changes.edits.len &&
            changes.edits[last + 1].a <= changes.edits[last].b + 6 {
            last++;
        }
        let tail = changes.edits[last];
        let lead = min(first.a, 3);
        let back = min(changes.old.len - 1 - tail.b, 3);
        var at = first.a - lead;
        out.append("@@ -");
        patch_range(out, at, tail.b + back);
        out.append(" +");
        patch_range(out, first.x - lead, tail.y + back);
        out.append(" @@\n");
        while i <= last {
            let start = changes.edits[i];
            patch_emit(
                out,
                ' ',
                before,
                changes.old,
                at,
                start.a
            );
            // Show adjacent deletions first, then all their replacements.
            while i < last && changes.edits[i + 1].a == changes.edits[i].b {
                i++;
            }
            let end = changes.edits[i];
            patch_emit(
                out,
                '-',
                before,
                changes.old,
                start.a,
                end.b
            );
            patch_emit(
                out,
                '+',
                after,
                changes.new,
                start.x,
                end.y
            );
            at = end.b;
            i++;
        }
        patch_emit(
            out,
            ' ',
            before,
            changes.old,
            at,
            tail.b + back
        );
    }
}
