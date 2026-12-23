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
var entry_files = Paths {};
var workspace_folders = Paths {};

const ROOT_CANDIDATES: i64 = 400;     // Files read in the search for a root.
const ROOT_LEVELS:     i64 = 8;       // Directories up from the file.

// Appends the files that `path`'s imports would name, whether they are there
// or not, each with whether it is relative to the package's directory.
struct Import { path: PathSpan, packaged: bool }
root struct Imports { text: u8[>..] = [], list: Import[>..] = [], has_main: bool = false }

fn read_imports(path: const u8[:], package: const u8[:], out: Imports&) -> bool {
    var source: u8[>..] = [];
    if !overlay_read(path, source) { return false; }
    var l = syn::Lexed {};
    syn::lex(source, l);
    out.has_main = false;
    var depth = 0;
    for i in l.toks.len {
        let t = l.toks[i];
        if t.kind == syn::T_LCURLY { depth++; }
        else if t.kind == syn::T_RCURLY { depth--; }
        else if depth != 0 { continue; }
        else if t.kind == syn::T_FN && l.toks[i + 1].kind == syn::T_IDENT {
            if source[l.toks[i + 1].start..l.toks[i + 1].end] == "main" { out.has_main = true; }
        } else if t.kind == syn::T_IMPORT {
            var at = i + 1;
            let relative = l.toks[at].kind == syn::T_DOT;
            if relative { at++; }
            let first = at;
            while l.toks[at].kind == syn::T_IDENT && l.toks[at + 1].kind == syn::T_DOT { at += 2; }
            if l.toks[at].kind != syn::T_IDENT || l.toks[at + 1].kind != syn::T_SEMI { continue; }
            let start = out.text.len;
            out.text.append(if relative { directory_of(path) } else { package });
            for k in first..at + 1 {
                if l.toks[k].kind != syn::T_IDENT { continue; }
                out.text.push('/');
                out.text.append(source[l.toks[k].start..l.toks[k].end]);
            }
            out.text.append(".goose");
            out.list.push(Import { path: PathSpan { start: start, end: out.text.len }, packaged: !relative });
        }
    }
    return true;
}

// Whether the program at `root` has the file `path`.
fn program_has(root: const u8[:], path: const u8[:], budget: i64&) -> bool {
    if root == path { return true; }
    var files = Imports {};
    let package = directory_of(root);
    if !read_imports(root, package, files) { return false; }
    var at = 0;
    while at < files.list.len && budget > 0 {
        let span = files.list[at].path;
        at++;
        var file: u8[>..] = [];
        file.append(files.text[span.start..span.end]);
        if file == path { return true; }
        var again = false;
        for other in files.list[..at - 1] {
            if files.text[other.path.start..other.path.end] == file { again = true; break; }
        }
        if again { continue; }
        budget--;
        read_imports(file, package, files);
    }
    return false;
}

// Puts the root to check `path` under into `root`, and the directory its
// imports are looked up from into `package`.
fn find_root(path: const u8[:], root: u8[>..]&, package: u8[>..]&) {
    var budget = ROOT_CANDIDATES;
    for s in entry_files.spans {
        let entry = entry_files.text[s.start..s.end];
        if program_has(entry, path, budget) {
            root.append(entry);
            package.append(directory_of(entry));
            return;
        }
    }
    var own = Imports {};
    read_imports(path, directory_of(path), own);
    if !own.has_main {
        var dir: u8[>..] = [];
        dir.append(directory_of(path));
        for _ in ROOT_LEVELS {
            var names: u8[>..] = [];
            list_dir(dir, names);
            var candidates = Paths {};
            add_path(candidates, dir, "main.goose");
            var from = 0;
            for c, i in names {
                if c != '\n' { continue; }
                let name = names[from..i];
                from = i + 1;
                if name.len > 6 && ends_with(name, ".goose") && name != "main.goose" { add_path(candidates, dir, name); }
            }
            for s in candidates.spans {
                if budget <= 0 { break; }
                budget--;
                let candidate = candidates.text[s.start..s.end];
                var probe = Imports {};
                if candidate == path || !read_imports(candidate, dir, probe) || !probe.has_main { continue; }
                if program_has(candidate, path, budget) {
                    root.append(candidate);
                    package.append(dir);
                    return;
                }
            }
            if dir.len <= 1 || is_dir(str(dir, "/.git")) { break; }
            let up = directory_of(dir).len;
            dir.resize(up, 0);
        }
    }
    // On its own. The package's directory is the nearest that has the files
    // it imports, except those that are the standard library's.
    root.append(path);
    var dir: u8[>..] = [];
    dir.append(directory_of(path));
    var best = 0;
    for level in ROOT_LEVELS {
        var found = 0;
        var files = Imports {};
        read_imports(path, dir, files);
        for i in files.list {
            if i.packaged && overlay_exists(files.text[i.path.start..i.path.end]) { found++; }
        }
        if level == 0 || found > best { package.clear(); package.append(dir); best = found; }
        if dir.len <= 1 { break; }
        let up = directory_of(dir).len;
        dir.resize(up, 0);
    }
}
