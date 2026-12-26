// Paths and standard input, around two limits of the platform.
import std;
import os;

// Paths, one after the other in `text`.
struct PathSpan {
    start: i64,
    end: i64
}

root struct Paths {
    text: u8[>..] = [],
    spans: PathSpan[>..] = []
}

fn add_path(
    f: Paths&,
    dir: const u8[:],
    name: const u8[:]
) {
    let start = f.text.len;
    f.text.append(dir);
    if dir.len > 0 && name.len > 0 && dir[dir.len - 1] != '/' {
        f.text.push('/');
    }
    f.text.append(name);
    f.spans.push(PathSpan {
        start: start,
        end: f.text.len
    });
}

// Appends the parts of `path` to `out`, "." and ".." resolved by name.
fn add_parts(path: const u8[:], out: u8[>..]&) {
    var from = 0;
    for i in 0..path.len + 1 {
        if i < path.len && path[i] != '/' { continue; }
        let part = path[from..i];
        from = i + 1;
        if part.len == 0 || part == "." { continue; }
        if part == ".." {
            while out.len > 0 && out[out.len - 1] != '/' {
                out.pop();
            }
            if out.len > 0 {
                out.pop();
            }
            continue;
        }
        out.push('/');
        out.append(part);
    }
}

fn has_parent_part(path: const u8[:]) -> bool {
    var from = 0;
    for i in 0..path.len + 1 {
        if i < path.len && path[i] != '/' { continue; }
        if path[from..i] == ".." { return true; }
        from = i + 1;
    }
    return false;
}

// Appends `path` to `out`. A wtime-aot executable cannot open a path that
// goes up through "..", so such a path becomes an absolute one without.
// False where that needs a working directory and $PWD does not say it.
fn plain_path(path: const u8[:], out: u8[>..]&) -> bool {
    if !has_parent_part(path) {
        out.append(path);
        return true;
    }
    return absolute_path(path, out);
}

// `out` must be empty. The working directory is $PWD.
fn absolute_path(path: const u8[:], out: u8[>..]&) -> bool {
    if path.len == 0 || path[0] != '/' {
        var cwd: u8[>..] = [];
        if !env("PWD", cwd) || cwd.len == 0 || cwd[0] != '/' { return false; }
        add_parts(cwd, out);
    }
    add_parts(path, out);
    if out.len == 0 {
        out.push('/');
    }
    return true;
}

// The directory a path is in, without its slash (but for "/").
fn directory_of(path: const u8[:]) -> const u8[:] {
    var end = 0;
    for c, i in path {
        if c == '/' {
            end = i;
        }
    }
    return if end == 0 {
        path[..min(1, path.len)]
    } else { path[..end] };
}

// Reads standard input to its end. goosew v2026.6-18 loses data where one
// call to read_stdin gives more than 4096 bytes.
fn read_all_stdin(out: u8[>..]&) {
    while read_stdin(out, 4096) {}
}
