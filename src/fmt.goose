// `goose-tools fmt`: one layout for the CLI and editor.
import std;
import os;
import syntax.format;
import paths;

const FMT_USAGE: const u8[:] = """
    usage: goose-tools fmt [--check | --verify] [path...]
           goose-tools fmt [--check | --verify] [-]

    Rewrites Goose files in the project layout. A directory stands for the
    .goose files under it. With no path, or -, formats standard input to
    standard output.

      --check    Write nothing; list the files that are not formatted.
      --verify   Write nothing; check that every file formats to the same
                 program, and that formatting the result changes nothing.

    Exit status: 0 formatted, 1 --check found a file that is not, 2 an error.

    """;

// What formatting one text needs, kept from file to file.
struct FmtWork {
    text: u8[>..]&, // The input with LF line breaks.
    lexed: syn::Lexed&,
    tree: syn::Tree&,
    layout: syn::Layout&,
    out: u8[>..]&, // The formatted text.
    again: syn::Lexed&,
}

// Formats `input` into w.out. False where it does not parse, which
// w.lexed.diags says, or where the result fails its check, which `why` says.
fn format_text(
    w: FmtWork&,
    input: const u8[:],
    why: u8[>..]&
) -> bool {
    w.text.clear();
    w.out.clear();
    why.clear();
    syn::normalize(input, w.text);
    syn::lex(w.text, w.lexed);
    syn::parse(w.text, w.lexed, w.tree);
    if w.lexed.diags.len > 0 { return false; }
    syn::layout(
        w.text,
        w.lexed,
        w.layout,
        w.out
    );
    syn::check_same(
        w.text,
        w.lexed,
        w.out,
        w.again,
        w.tree,
        why
    );
    if why.len > 0 { return false; }
    var second: u8[>..] = [];
    syn::layout(
        w.out,
        w.again,
        w.layout,
        second
    );
    if second != w.out {
        var i = 0;
        while i < min(second.len, w.out.len) && second[i] == w.out[i] {
            i++;
        }
        format(why, "unstable layout at output byte ", i);
    }
    return why.len == 0;
}

fn print_diags(
    path: const u8[:],
    text: const u8[:],
    l: const syn::Lexed&
) {
    var out: u8[>..] = [];
    for d in l.diags {
        let line = syn::line_of(l, d.start);
        let start = l.lines[line] as i64;
        format(
            out,
            path,
            ":",
            line + 1,
            ":",
            d.start - start + 1,
            ": error: ",
            l.messages[d.text..d.text + d.len],
            "\n"
        );
        let source = text[start..syn::line_end(text, start)];
        if source.len > 400 { continue; }
        format(out, source, "\n");
        for c in source[..min(d.start - start, source.len)] {
            if c == '\t' {
                out.push('\t');
            } else if (c & 0xC0) != 0x80 {
                out.push(' ');
            }
        }
        out.append("^\n");
    }
    write_stderr(out);
}

fn path_less(a: const u8[:], b: const u8[:]) -> bool {
    for i in 0..min(a.len, b.len) {
        if a[i] != b[i] { return a[i] < b[i]; }
    }
    return a.len < b.len;
}

// A directory of the walk: its path, the directory it was found in, and a
// hash of its entries' names.
struct Visit {
    path: PathSpan,
    parent: i64,
    names: u64
}

root struct Walk {
    text: u8[>..] = [],
    dirs: Visit[>..] = []
}

fn add_dir(
    w: Walk&,
    path: const u8[:],
    parent: i64
) {
    let start = w.text.len;
    w.text.append(path);
    w.dirs.push(Visit {
        path: PathSpan {
            start: start,
            end: w.text.len
        },
        parent: parent,
        names: 0
    });
}

fn hash_names(names: const u8[:]) -> u64 {
    var h: u64 = 14695981039346656037;
    for c in names {
        h = (h ^ c) * 1099511628211;
    }
    return h;
}

// Whether directory `at` leads back to one above it through a symbolic link.
// The os module cannot tell a link from a directory, so this looks for what a
// link back does: the same names, however often its part of the path repeats.
fn leads_back(w: const Walk&, at: i64) -> bool {
    let d = w.dirs[at];
    let own: const u8[:] = w.text[d.path.start..d.path.end];
    var up = d.parent;
    while up >= 0 {
        let a = w.dirs[up];
        up = a.parent;
        if a.names != d.names { continue; }
        let step = own[a.path.end - a.path.start..];
        var path: u8[>..] = [];
        path.append(own);
        var names: u8[>..] = [];
        var same = true;
        for _ in 8 {
            if step[0] != '/' && path[path.len - 1] != '/' {
                path.push('/');
            }
            path.append(step);
            names.clear();
            if !list_dir(path, names) || hash_names(names) != d.names {
                same = false;
                break;
            }
        }
        if same { return true; }
    }
    return false;
}

// Adds the .goose files under `dir`, sorted, leaving out directories whose
// names start with a dot and build trees (those with a CMakeCache.txt).
fn files_under(dir: const u8[:], files: Paths&) -> bool {
    let first = files.spans.len;
    var dirs = Walk {};
    var names: u8[>..] = [];
    var path: u8[>..] = [];
    add_dir(dirs, dir, -1);
    var at = -1;
    while at + 1 < dirs.dirs.len {
        at++;
        let d = dirs.dirs[at];
        path.clear();
        path.append(dirs.text[d.path.start..d.path.end]);
        names.clear();
        if !list_dir(path, names) {
            if at == 0 { return false; }
            continue;
        }
        dirs.dirs[at].names = hash_names(names);
        if leads_back(dirs, at) { continue; }
        let base = path.len;
        var from = 0;
        for c, i in names {
            if c != '\n' { continue; }
            let name = names[from..i];
            from = i + 1;
            path.resize(base, 0);
            if path[base - 1] != '/' {
                path.push('/');
            }
            path.append(name);
            if is_dir(path) {
                let own = path.len;
                path.append("/CMakeCache.txt");
                let build = file_exists(path);
                path.resize(own, 0);
                if name[0] != '.' && !build {
                    add_dir(dirs, path, at);
                }
            } else if name.len > 6 && ends_with(name, ".goose") {
                add_path(files, path, "");
            }
        }
    }
    let text: const u8[:] = files.text;
    sort(files.spans[first..]) { a, b =>
        path_less(text[a.start..a.end], text[b.start..b.end])
    };
    return true;
}

// Replaces the file's text. Writing in place keeps its permissions and
// links, which renaming a new file over it would not; a copy of the old text
// stands beside it until the new text has been read back.
fn replace_file(
    path: const u8[:],
    old: const u8[:],
    new: const u8[:]
) -> bool {
    var saved: u8[>..] = [];
    saved.append(path);
    saved.append(".goose-tools-old");
    if file_exists(saved) {
        fmt_error("a copy from an interrupted run is in the way: ", saved);
        return false;
    }
    if !write_file_atomic(saved, old) { return false; }
    var back: u8[>..] = [];
    if write_file(path, new) && read_file(path, back) && back == new {
        return delete_file(saved);
    }
    back.clear();
    if read_file(path, back) && back == old {
        delete_file(saved);
    }
    else {
        fmt_error("the old text is in ", saved);
    }
    return false;
}

fn fmt_error(
    message: const u8[:],
    path: const u8[:] = "",
    rest: const u8[:] = ""
) {
    write_stderr(message);
    write_stderr(path);
    write_stderr(rest);
    write_stderr("\n");
}

fn fmt_main(arguments: u8[:][:]) -> i64 {
    var check = false;
    var verify = false;
    var use_stdin = arguments.len == 0;
    var named = Paths {};
    for a in arguments {
        if a == "--check" {
            check = true;
        }
        else if a == "--verify" {
            verify = true;
        }
        else if a == "--help" || a == "-h" {
            write_stdout(FMT_USAGE);
            return 0;
        }
        else if a == "-" {
            use_stdin = true;
        }
        else if a.len > 1 && a[0] == '-' {
            fmt_error("goose-tools fmt: unknown option ", a);
            return 2;
        }
        else {
            add_path(named, a, "");
        }
    }
    if named.spans.len == 0 {
        use_stdin = true;
    }
    if use_stdin && named.spans.len > 0 {
        fmt_error("goose-tools fmt: - takes no other files");
        return 2;
    }
    if check && verify {
        fmt_error("goose-tools fmt takes --check or --verify, not both");
        return 2;
    }

    var text: u8[>..] = [];
    var lexed = syn::Lexed {};
    var tree = syn::Tree {};
    var layout = syn::Layout {};
    var out: u8[>..] = [];
    var again = syn::Lexed {};
    var w = FmtWork {
        text: text,
        lexed: lexed,
        tree: tree,
        layout: layout,
        out: out,
        again: again
    };
    var input: u8[>..] = [];
    var why: u8[>..] = [];
    var code = 0;

    if use_stdin {
        read_all_stdin(input);
        if !format_text(w, input, why) {
            if why.len > 0 {
                fmt_error("internal error formatting <stdin>: ", why);
            }
            else {
                print_diags("<stdin>", w.text, w.lexed);
            }
            return 2;
        }
        if verify { return 0; }
        if !check {
            write_stdout(w.out);
            return 0;
        }
        if input == w.out { return 0; }
        write_stdout("<stdin>\n");
        return 1;
    }

    var files = Paths {};
    var absolute: u8[>..] = [];
    for s in named.spans {
        absolute.clear();
        if !plain_path(named.text[s.start..s.end], absolute) {
            fmt_error(
                "the working directory is unknown ($PWD is not set), so this path cannot be found: ",
                named.text[s.start..s.end]
            );
            code = 2;
            continue;
        }
        let path: const u8[:] = absolute;
        if is_dir(path) {
            if !files_under(path, files) {
                fmt_error("cannot read the directory ", path);
                code = 2;
            }
        } else if file_exists(path) {
            add_path(files, path, "");
        } else {
            fmt_error("cannot open file: ", path);
            code = 2;
        }
    }
    var verified = 0;
    var skipped = 0;
    for s in files.spans {
        let path = files.text[s.start..s.end];
        input.clear();
        if !read_file(path, input) {
            fmt_error("cannot read ", path);
            code = 2;
            continue;
        }
        if !format_text(w, input, why) {
            if why.len > 0 {
                fmt_error("internal error formatting ", path, ": ");
                fmt_error(why, "; file left unchanged");
                code = 2;
            } else if verify {
                write_stdout("skip ");
                write_stdout(path);
                write_stdout(": does not parse\n");
                skipped++;
            } else {
                print_diags(path, w.text, w.lexed);
                code = 2;
            }
            continue;
        }
        if verify {
            verified++;
            continue;
        }
        if input == w.out { continue; }
        if check {
            write_stdout(path);
            write_stdout("\n");
            if code == 0 {
                code = 1;
            }
        } else if !replace_file(path, input, w.out) {
            fmt_error("cannot write ", path);
            code = 2;
        }
    }
    if verify {
        print(
            "goose-tools fmt --verify: ",
            verified,
            " file(s) verified, ",
            skipped,
            " skipped"
        );
    }
    return code;
}
