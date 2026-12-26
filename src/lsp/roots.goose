// Which program to check a file in. The checker sees a module differently
// alone than under the program that calls it, and `import a.b;` is looked up
// from the directory of the program's root file. So a file is checked under a
// root that imports it where there is one: one the client named, or a file
// with a `main` beside it or in a directory above.
import std;
import os;
import paths;
import syntax.parser;
import lsp.documents;

// The client's `entryFiles`, and its workspace folders, as paths.
var entry_files = Paths {}

;
var workspace_folders = Paths {}

;

const ROOT_CANDIDATES: i64 = 400; // Files read in the search for a root.
const ROOT_LEVELS: i64 = 8; // Directories up from the file.

// What a file imports, as read once per message: `imports` of the `a/b` that
// `import a.b;` and `import .a.b;` name.
struct Import {
    name: PathSpan,
    relative: bool
}

struct FileImports {
    path: PathSpan,
    first: i64,
    last: i64,
    has_main: bool,
    there: bool
}

root struct ImportCache {
    text: u8[>..] = [],
    files: FileImports[>..] = [],
    imports: Import[>..] = []
}

var import_cache = ImportCache {}

;

fn forget_imports() {
    import_cache.text.clear();
    import_cache.files.clear();
    import_cache.imports.clear();
}

fn cache_text(bytes: const u8[:]) -> PathSpan {
    let start = import_cache.text.len;
    import_cache.text.append(bytes);
    return PathSpan {
        start: start,
        end: import_cache.text.len
    };
}

fn file_imports(path: const u8[:]) -> FileImports {
    for f in import_cache.files {
        if import_cache.text[f.path.start..f.path.end] == path { return f; }
    }
    var file = FileImports {
        path: cache_text(path),
        first: import_cache.imports.len,
        last: 0,
        has_main: false,
        there: false
    };
    var source: u8[>..] = [];
    if overlay_read(path, source) {
        file.there = true;
        var l = syn::Lexed {};
        syn::lex(source, l);
        var depth = 0;
        for i in l.toks.len {
            let t = l.toks[i];
            if t.kind == syn::T_LCURLY {
                depth++;
            }
            else if t.kind == syn::T_RCURLY {
                depth--;
            }
            else if depth != 0 { continue; }
            else if t.kind == syn::T_FN && l.toks[i + 1].kind == syn::T_IDENT {
                if source[l.toks[i + 1].start..l.toks[i + 1].end] == "main" {
                    file.has_main = true;
                }
            } else if t.kind == syn::T_IMPORT {
                var at = i + 1;
                let relative = l.toks[at].kind == syn::T_DOT;
                if relative {
                    at++;
                }
                let first = at;
                while l.toks[at].kind == syn::T_IDENT &&
                    l.toks[at + 1].kind == syn::T_DOT {
                    at += 2;
                }
                if l.toks[at].kind != syn::T_IDENT || l.toks[at + 1].kind != syn::T_SEMI {
                    continue;
                }
                var name: u8[>..] = [];
                for k in first..at + 1 {
                    if l.toks[k].kind != syn::T_IDENT { continue; }
                    if name.len > 0 {
                        name.push('/');
                    }
                    name.append(source[l.toks[k].start..l.toks[k].end]);
                }
                import_cache.imports.push(Import {
                    name: cache_text(name),
                    relative: relative
                });
            }
        }
    }
    file.last = import_cache.imports.len;
    import_cache.files.push(file);
    return file;
}

// The file that import `i` of the file `path` names, there or not.
fn import_path(
    i: i64,
    path: const u8[:],
    package: const u8[:],
    out: u8[>..]&
) {
    let from = import_cache.imports[i];
    out.append(if from.relative { directory_of(path) } else { package });
    if out.len == 0 || out[out.len - 1] != '/' {
        out.push('/');
    }
    out.append(import_cache.text[from.name.start..from.name.end]);
    out.append(".goose");
}

// Whether the program at `root` has the file `path`. `library` is where the
// standard library is if `path` is of it, or else empty.
fn program_has(
    root: const u8[:],
    package: const u8[:],
    path: const u8[:],
    budget: i64&,
    library: const u8[:] = ""
) -> bool {
    if root == path { return true; }
    var files = Paths {};
    add_path(files, root, "");
    var at = 0;
    while at < files.spans.len && budget > 0 {
        var file: u8[>..] = [];
        file.append(files.text[files.spans[at].start..files.spans[at].end]);
        at++;
        budget--;
        let has = file_imports(file);
        for i in has.first..has.last {
            var other: u8[>..] = [];
            let inside = library.len > 0 && directory_of(file) == library;
            import_path(
                i,
                file,
                if inside { library } else { package },
                other
            );
            if library.len > 0 &&
                !inside &&
                !import_cache.imports[i].relative &&
                !overlay_exists(other) {
                other.clear();
                import_path(
                    i,
                    file,
                    library,
                    other
                );
            }
            if other == path { return true; }
            var again = false;
            for s in files.spans {
                if files.text[s.start..s.end] == other {
                    again = true;
                    break;
                }
            }
            if !again {
                add_path(files, other, "");
            }
        }
    }
    return false;
}

// The roots to check `path` under, the likeliest first, and beside each the
// directory its imports are looked up from.
root struct Candidates {
    text: u8[>..] = [],
    roots: PathSpan[>..] = [],
    packages: PathSpan[>..] = []
}

const CANDIDATE_ROOTS: i64 = 4;

fn add_candidate(
    c: Candidates&,
    root: const u8[:],
    package: const u8[:]
) {
    let a = c.text.len;
    c.text.append(root);
    let b = c.text.len;
    c.text.append(package);
    c.roots.push(PathSpan {
        start: a,
        end: b
    });
    c.packages.push(PathSpan {
        start: b,
        end: c.text.len
    });
}

fn find_roots(path: const u8[:], out: Candidates&) {
    var budget = ROOT_CANDIDATES;
    for s in entry_files.spans {
        let entry = entry_files.text[s.start..s.end];
        if program_has(
            entry,
            directory_of(entry),
            path,
            budget
        ) {
            add_candidate(out, entry, directory_of(entry));
            return;
        }
    }
    if !file_imports(path).has_main {
        var dir: u8[>..] = [];
        dir.append(directory_of(path));
        for _ in ROOT_LEVELS {
            var names: u8[>..] = [];
            list_dir(dir, names);
            var files = Paths {};
            add_path(files, dir, "main.goose");
            var from = 0;
            for c, i in names {
                if c != '\n' { continue; }
                let name = names[from..i];
                from = i + 1;
                if name.len > 6 && ends_with(name, ".goose") && name != "main.goose" {
                    add_path(files, dir, name);
                }
            }
            for s in files.spans {
                if budget <= 0 || out.roots.len == CANDIDATE_ROOTS { break; }
                let candidate = files.text[s.start..s.end];
                if candidate == path { continue; }
                budget--;
                if file_imports(candidate).has_main &&
                    program_has(
                        candidate,
                        dir,
                        path,
                        budget
                    ) {
                    add_candidate(out, candidate, dir);
                }
            }
            if out.roots.len > 0 { return; }
            if dir.len <= 1 || is_dir(str(dir, "/.git")) { break; }
            let up = directory_of(dir).len;
            dir.resize(up, 0);
        }
    }
    // On its own. The package's directory is the nearest that has the files
    // it imports, except those that are the standard library's.
    var dir: u8[>..] = [];
    var package: u8[>..] = [];
    dir.append(directory_of(path));
    var best = 0;
    let has = file_imports(path);
    for level in ROOT_LEVELS {
        var found = 0;
        for i in has.first..has.last {
            var file: u8[>..] = [];
            import_path(
                i,
                path,
                dir,
                file
            );
            if !import_cache.imports[i].relative && overlay_exists(file) {
                found++;
            }
        }
        if level == 0 || found > best {
            package.clear();
            package.append(dir);
            best = found;
        }
        if dir.len <= 1 { break; }
        let up = directory_of(dir).len;
        dir.resize(up, 0);
    }
    add_candidate(out, path, package);
}
