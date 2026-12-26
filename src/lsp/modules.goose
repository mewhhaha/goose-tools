// Modules a program does not import yet, by the names they declare: for
// adding the import that a name lacks.
import std;
import os;
import fmt;
import paths;
import syntax.parser;
import lsp.analysis;
import lsp.documents;

// A top-level name, its `ns::` or nothing, and its module as `import` has it.
struct Export {
    name: PathSpan,
    space: PathSpan,
    module: PathSpan,
    kind: u8
}

root struct Exports {
    text: u8[>..] = [],
    list: Export[>..] = []
}

fn export_text(e: Exports&, bytes: const u8[:]) -> PathSpan {
    let start = e.text.len;
    e.text.append(bytes);
    return PathSpan {
        start: start,
        end: e.text.len
    };
}

// Adds what the file `path` declares. `word`, if not empty, is the only name
// wanted.
fn add_exports(
    e: Exports&,
    path: const u8[:],
    module: const u8[:],
    word: const u8[:]
) {
    var source: u8[>..] = [];
    if !overlay_read(path, source) ||
        (word.len > 0 && find(source, word) < 0) {
        return;
    }
    var l = syn::Lexed {};
    var t = syn::Tree {};
    syn::lex(source, l);
    syn::parse(source, l, t);
    var space: u8[>..] = [];
    for d in t.decls {
        if d.kind != syn::D_NAMESPACE { continue; }
        for k in l.toks[d.first..d.last + 1] {
            if k.kind == syn::T_IDENT {
                space.append(source[k.start..k.end]);
                space.append("::");
            }
        }
    }
    let within = export_text(e, space);
    let from = export_text(e, module);
    for d in t.decls {
        if d.parent >= 0 || d.kind > syn::D_GLOBAL { continue; }
        let name = source[l.toks[d.name].start..l.toks[d.name].end];
        if name.len == 0 ||
            name[0] == '_' ||
            name == "main" ||
            (word.len > 0 &&
                name != word) { continue; }
        let kept = export_text(e, name);
        e.list.push(Export {
            name: kept,
            space: within,
            module: from,
            kind: d.kind
        });
    }
}

// `import`'s spelling of the file `path` under `dir`. False where it has none.
fn module_name(
    dir: const u8[:],
    path: const u8[:],
    out: u8[>..]&
) -> bool {
    var start = dir.len;
    if path.len <= start + 7 || path[..start] != dir { return false; }
    if path[start] == '/' {
        start++;
    }
    var first = true;
    for c in path[start..path.len - 6] {
        if c == '/' {
            if first { return false; }
            out.push('.');
            first = true;
            continue;
        }
        if !(if first {
                syn::is_ident_start(c)
            } else { syn::is_ident(c) }) { return false; }
        out.push(c);
        first = false;
    }
    return !first;
}

// The standard library's, read once.
var library_exports = Exports {}

;
var library_read: bool = false;

fn read_library() {
    if library_read { return; }
    library_read = true;
    var names: u8[>..] = [];
    list_dir(standard_library, names);
    var from = 0;
    for c, i in names {
        if c != '\n' { continue; }
        let file = names[from..i];
        from = i + 1;
        if file.len <= 6 ||
            !ends_with(file, ".goose") ||
            ends_with(
                file,
                "_internal.goose"
            ) { continue; }
        add_exports(
            library_exports,
            str(standard_library, "/", file),
            file[..file.len - 6],
            ""
        );
    }
}

const MODULE_NS: i64 = 1000000000; // How long to look through a package.

// Every declaration of `word` in the package's files.
fn find_exports(
    package: const u8[:],
    word: const u8[:],
    out: Exports&
) {
    let until = clock_ns() + MODULE_NS;
    var files = Paths {};
    if package.len <= 1 || !files_under(package, files) { return; }
    for f in files.spans {
        if clock_ns() > until { return; }
        let path = files.text[f.start..f.end];
        var module: u8[>..] = [];
        if module_name(package, path, module) {
            add_exports(
                out,
                path,
                module,
                word
            );
        }
    }
}

// Where a new import goes in `text`, and the line itself: after the last one,
// or else after the comments and namespace that the file starts with.
fn place_import(
    text: const u8[:],
    module: const u8[:],
    line: u8[>..]&
) -> i64 {
    var l = syn::Lexed {};
    syn::lex(text, l);
    var after = -1;
    var depth = 0;
    var imported = false;
    for t, i in l.toks {
        if t.kind == syn::T_LCURLY {
            depth++;
        }
        if t.kind == syn::T_RCURLY {
            depth--;
        }
        if depth != 0 ||
            (t.kind != syn::T_IMPORT &&
                (t.kind != syn::T_NAMESPACE ||
                    imported)) { continue; }
        var at = i;
        while l.toks[at].kind != syn::T_SEMI && l.toks[at].kind != syn::T_EOF {
            at++;
        }
        if l.toks[at].kind == syn::T_SEMI {
            after = l.toks[at].end;
        }
        if t.kind == syn::T_IMPORT {
            imported = true;
        }
    }
    if after < 0 {
        // Above the first declaration and its own comment.
        after = 0;
        let first = l.toks[0].start;
        for c in l.comments {
            if c.end >= first { break; }
            var end = c.end as i64;
            while end < text.len && text[end] != '\n' {
                end++;
            }
            if end + 1 < text.len &&
                (text[end + 1] == '\n' ||
                    text[end + 1] == '\r') {
                after = end + 1;
            }
        }
        format(
            line,
            "import ",
            module,
            ";\n"
        );
        return after;
    }
    while after < text.len && text[after] != '\n' {
        after++;
    }
    if after == text.len {
        line.push('\n');
    } else {
        after++;
    }
    format(
        line,
        "import ",
        module,
        ";\n"
    );
    return after;
}
