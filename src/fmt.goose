// `goose-tools fmt`: one layout for the CLI and editor.
import std;
import os;
import syntax.format;
import paths;
import patch;

const FMT_USAGE: const u8[:] = """
    usage: goose-tools fmt [--check | --diff | --verify] [path...]
           goose-tools fmt [--check | --diff | --verify] [-]

    Rewrites Goose files in the project layout. A directory stands for the
    .goose files under it. With no path, or -, formats standard input to
    standard output.

      --check    Write nothing; list the files that are not formatted.
      --diff     Print a unified diff without writing files. Implies --check.
      --verify   Write nothing; check that every file formats to the same
                 program, and that formatting the result changes nothing.

    Exit status: 0 formatted, 1 --check or --diff found a difference, 2 an error.

    """;

// What formatting one text needs, kept from file to file.
struct FmtWork {
    text: u8[>..]&, // The input with LF line breaks.
    lexed: syn::Lexed&,
    tree: syn::Tree&,
    layout: syn::Layout&,
    out: u8[>..]&, // The formatted text.
    again: syn::Lexed&,
    refused: bool = false,
}

// The CLI preview and editor use the same token and comment anchors.
// Map line boundaries back to the original bytes, including BOM and CRLF.
fn format_changes(
    w: const FmtWork&,
    input: const u8[:],
    changes: LinePatch&
) -> bool {
    var original = syn::Layout {};
    syn::collect(w.text, w.lexed, original);
    if original.items.len != w.layout.items.len { return false; }
    patch_open(changes, input, w.out);
    var a = 0;
    var x = 0;
    for it, i in original.items {
        if it.nl == 0 { continue; }
        let b = syn::line_of(w.lexed, it.start);
        let y = syn::line_of(w.again, w.layout.items[i].start);
        if b < a || y < x { continue; }
        if b >= changes.old.len || y >= changes.new.len { return false; }
        patch_interval(
            changes,
            input,
            w.out,
            LineChange {
                a: a,
                b: b,
                x: x,
                y: y
            }
        );
        a = b;
        x = y;
    }
    patch_interval(
        changes,
        input,
        w.out,
        LineChange {
            a: a,
            b: changes.old.len - 1,
            x: x,
            y: changes.new.len - 1
        }
    );
    return input == w.out || changes.edits.len > 0;
}

fn format_preview(
    w: const FmtWork&,
    input: const u8[:],
    path: const u8[:],
    out: u8[>..]&
) -> bool {
    var changes = LinePatch {};
    if !format_changes(w, input, changes) {
        fmt_error(path, ": error: could not align the verified formatting edits");
        return false;
    }
    patch_write(
        out,
        path,
        input,
        w.out,
        changes
    );
    return true;
}

// Source observations across the files supplied to a single invocation.
// Preflight possible observers before the first write, regardless of path order.
// We have no module resolution here. When names collide, err on the safe side.
struct FmtReferences {
    embedded: Paths&,
    callers: Paths&,
    computed: bool = false,
}

fn fmt_contains(names: const Paths&, key: const u8[:]) -> bool {
    for s in names.spans {
        if names.text[s.start..s.end] == key { return true; }
    }
    return false;
}

// Only plain double-quoted paths have an unambiguous spelling here.
fn fmt_embedded_path(
    src: const u8[:],
    l: const syn::Lexed&,
    i: i64
) -> const u8[:] {
    if i + 3 >= l.toks.len ||
        l.toks[i + 2].kind != syn::T_STR ||
        l.toks[i + 3].kind != syn::T_RPAREN { return ""; }
    let arg = l.toks[i + 2];
    let path = src[arg.start..arg.end];
    if path.len < 3 ||
        path[0] != '"' ||
        path[1] == '"' ||
        position(path, '\\') >= 0 { return ""; }
    return path[1..path.len - 1];
}

fn fmt_references(files: const Paths&, refs: FmtReferences&) {
    if files.spans.len < 2 { return; }
    var raw: u8[>..] = [];
    var src: u8[>..] = [];
    var l = syn::Lexed {};
    var tree = syn::Tree {};
    for s in files.spans {
        let path = files.text[s.start..s.end];
        raw.clear();
        if !read_file(path, raw) ||
            find(raw, "src_line") < 0 &&
            find(raw, "embed_file") < 0 {
            continue;
        }
        src.clear();
        syn::normalize(raw, src);
        syn::lex(src, l);
        syn::parse(src, l, tree);
        if l.diags.len > 0 { continue; }
        for t, i in l.toks {
            if t.kind != syn::T_IDENT || l.toks[i + 1].kind != syn::T_LPAREN {
                continue;
            }
            let name = src[t.start..t.end];
            if name == "embed_file" {
                let key = fmt_embedded_path(src, l, i);
                if key.len == 0 {
                    refs.computed = true;
                    continue;
                }
                var joined: u8[>..] = [];
                if key[0] != '/' {
                    var here: u8[>..] = [];
                    if !absolute_path(path, here) {
                        refs.computed = true;
                        continue;
                    }
                    joined.append(directory_of(here));
                    joined.push('/');
                }
                joined.append(key);
                var abs: u8[>..] = [];
                if !absolute_path(joined, abs) {
                    refs.computed = true;
                    continue;
                }
                add_path(refs.embedded, abs, "");
            } else if name == "src_line" {
                for d in tree.decls {
                    if d.kind == syn::D_FUNCTION &&
                        d.name >= 0 &&
                        i > d.name &&
                        i <= d.header {
                        let f = l.toks[d.name];
                        add_path(refs.callers, src[f.start..f.end], "");
                    }
                }
            }
        }
    }
}

fn fmt_observed(
    path: const u8[:],
    refs: const FmtReferences&,
    w: FmtWork&
) -> bool {
    if refs.computed || refs.embedded.spans.len > 0 {
        var abs: u8[>..] = [];
        if refs.computed ||
            !absolute_path(path, abs) ||
            fmt_contains(
                refs.embedded,
                abs
            ) {
            fmt_error(
                path,
                ": error: formatting could change bytes read by embed_file() in this input set"
            );
            return true;
        }
    }
    if refs.callers.spans.len == 0 { return false; }
    for t, i in w.lexed.toks {
        if t.kind == syn::T_IDENT &&
            fmt_contains(refs.callers, w.text[t.start..t.end]) &&
            syn::line_of(w.lexed, t.start) != syn::line_of(
                w.again,
                w.again.toks[i].start
            ) {
            syn::report(
                w.lexed,
                t.start,
                t.end,
                "formatting could change a src_line() parameter default in this input set"
            );
            print_diags(path, w.text, w.lexed);
            return true;
        }
    }
    return false;
}

// These builtins make otherwise invisible layout changes observable.
// A src_line() in a parameter default denotes the caller's line. Test all
// token lines, including call sites, and ignore comments and string contents.
fn format_observer(
    src: const u8[:],
    before: const syn::Lexed&,
    after: const syn::Lexed&
) -> i64, bool {
    var line = -1;
    for t, i in before.toks {
        if t.kind != syn::T_IDENT || before.toks[i + 1].kind != syn::T_LPAREN {
            continue;
        }
        let name = src[t.start..t.end];
        if name == "src_line" {
            line = i;
        } else if name == "embed_file" {
            // A plain data path is common. A computed path may name this
            // very source, even if its value comes from another module.
            let path = fmt_embedded_path(src, before, i);
            if path.len > 0 && !ends_with(path, ".goose") { continue; }
            return i, false;
        }
    }
    if line >= 0 {
        for t, i in before.toks {
            if t.kind != syn::T_EOF &&
                syn::line_of(before, t.start) != syn::line_of(
                    after,
                    after.toks[i].start
                ) {
                return line, true;
            }
        }
    }
    return -1, false;
}

// Formats `input` into w.out. False where it does not parse, which
// w.lexed.diags says, or where the result fails its check, which `why` says.
fn format_text(
    w: FmtWork&,
    input: const u8[:],
    why: u8[>..]&
) -> bool {
    w.refused = false;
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
    if input != w.out {
        let at, line = format_observer(w.text, w.lexed, w.again);
        if at >= 0 {
            let t = w.lexed.toks[at];
            syn::report(
                w.lexed,
                t.start,
                t.end,
                if line {
                    "formatting could change a line number observed by src_line()"
                } else {
                    "cannot rule out a source file read by embed_file()"
                }
            );
            w.refused = true;
            return false;
        }
    }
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
    var diff = false;
    var patch: u8[>..] = [];
    var verify = false;
    var use_stdin = arguments.len == 0;
    var named = Paths {};
    for a in arguments {
        if a == "--check" {
            check = true;
        }
        else if a == "--diff" {
            diff = true;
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
        fmt_error(if diff {
                "goose-tools fmt takes --diff or --verify, not both"
            } else {
                "goose-tools fmt takes --check or --verify, not both"
            });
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
        if diff {
            if !format_preview(
                w,
                input,
                "<stdin>",
                patch
            ) { return 2; }
            write_stdout(patch);
        } else {
            write_stdout("<stdin>\n");
        }
        return 1;
    }

    var files = Paths {};
    var absolute: u8[>..] = [];
    for s in named.spans {
        absolute.clear();
        let spelling = named.text[s.start..s.end];
        if !(if diff {
                absolute_path(spelling, absolute)
            } else {
                plain_path(spelling, absolute)
            }) {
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
    var embedded = Paths {};
    var callers = Paths {};
    var refs = FmtReferences {
        embedded: embedded,
        callers: callers
    };
    fmt_references(files, refs);
    var verified = 0;
    var skipped = 0;
    if diff {
        let names: const u8[:] = files.text;
        sort(files.spans) { a, b =>
            path_less(names[a.start..a.end], names[b.start..b.end])
        };
    }
    for s, i in files.spans {
        let path = files.text[s.start..s.end];
        if diff && i > 0 {
            let prev = files.spans[i - 1];
            if path == files.text[prev.start..prev.end] { continue; }
        }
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
            } else if verify && !w.refused {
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
        if input != w.out && fmt_observed(path, refs, w) {
            code = 2;
            continue;
        }
        if verify {
            verified++;
            continue;
        }
        if input == w.out { continue; }
        if diff {
            if !format_preview(
                w,
                input,
                path,
                patch
            ) {
                code = 2;
            }
            if code == 0 {
                code = 1;
            }
        } else if check {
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
    if diff && code == 1 {
        write_stdout(patch);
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
