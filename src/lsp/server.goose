// The language server: messages in, answers and diagnostics out.
import std;
import os;
import json;
import paths;
import fmt;
import version;
import syntax.format;
import lsp.analysis;
import lsp.calls;
import lsp.colours;
import lsp.complete;
import lsp.describe;
import lsp.documents;
import lsp.fixes;
import lsp.hints;
import lsp.lookup;
import lsp.modules;
import lsp.roots;
import lsp.text;

const LSP_USAGE: const u8[:] = """
    usage: goose-tools lsp [--stdio] [--stdlib dir]

    Runs a language server on standard input and output, for an editor to
    start.

      --stdlib dir   The standard library to check programs with.

    """;

const E_PARSE: i64 = -32700;
const E_REQUEST: i64 = -32600;
const E_METHOD: i64 = -32601;
const E_PARAMS: i64 = -32602;
const E_NOT_READY: i64 = -32002;
const E_FAILED: i64 = -32803;

// A program that open files are checked in.
// After an edit its types are checked first, and its lifetimes, for which
// `late` is set, once no edit follows.
struct Root {
    path: PathSpan,
    package: PathSpan,
    stale: bool,
    used: bool,
    late: bool = false,
    took: i64 = 0
}

// A file some root's program has, and one diagnostic in it if json is not
// empty. `late` is for one that came of checking lifetimes.
struct Row {
    root: i64,
    path: PathSpan,
    json: PathSpan,
    message: PathSpan = PathSpan {
        start: 0,
        end: 0
    },
    start: i64 = 0,
    end: i64 = 0,
    warning: bool = false,
    late: bool = false,
}

// A file whose diagnostics the client has, and a hash of what it was sent.
struct Published {
    path: PathSpan,
    hash: u64
}

root struct State {
    bytes: u8[>..] = [],
    roots: Root[>..] = [],
    rows: Row[>..] = [],
    // The root each document is checked in, beside `documents`.
    of_document: i64[>..] = [],
    published: Published[>..] = [], // Files whose diagnostics are not empty.
    choices: Choice[>..] = [],
    trials: Trial[>..] = [],
}

// For checking the lifetimes of the programs `a` and `b`.
var scopes_a = Scopes {}

;
var scopes_b = Scopes {}

;

struct Server {
    s: State&,
    // The last program that parsed, and one to check the next in: `good` and
    // `spare` say which is which.
    a: Program&,
    b: Program&,
    good_is_b: bool = false,
    good_root: i64 = -1,
    can_ask: bool = false, // The client answers workspace/configuration.
    asked: i64 = 0, // The last such question, and
    waiting: bool = false, // whether its answer is still to come.
    quiet: i64 = 0, // When to check, if no edit comes before.
    // Whether it can be told to ask again for colours and hints, and whether
    // it should be: it has some from a program older than the text.
    can_recolour: bool = false,
    can_rehint: bool = false,
    dim: bool = false,
    refreshes: i64 = 0,
    ready: bool = false,
    done: bool = false,
}

fn good(v: Server&) -> Program& {
    return if v.good_is_b { v.b } else { v.a };
}

fn spare(v: Server&) -> Program& {
    return if v.good_is_b { v.a } else { v.b };
}

fn analyze_spare(v: Server&, root: const u8[:]) -> bool {
    // The front end keeps some of its tables outside the program.
    scopes_a.due = false;
    scopes_b.due = false;
    if v.good_is_b {
        return analyze(v.a, root, scopes_a);
    }
    return analyze(v.b, root, scopes_b);
}

fn keep(s: State&, bytes: const u8[:]) -> PathSpan {
    let start = s.bytes.len;
    s.bytes.append(bytes);
    return PathSpan {
        start: start,
        end: s.bytes.len
    };
}

fn bytes_at(s: const State&, at: PathSpan) -> const u8[:] {
    return s.bytes[at.start..at.end];
}

// ---- Messages ----

fn read_message(body: u8[>..]&) -> bool {
    body.clear();
    var length = -1;
    var line: u8[>..] = [];
    loop {
        line.clear();
        if !read_line(line) { return false; }
        if line.len == 0 {
            if length >= 0 { break; }
            continue;
        }
        let name = "content-length:";
        var same = line.len > name.len;
        for c, i in name {
            if same && (line[i] | 0x20) != (c | 0x20) {
                same = false;
            }
        }
        if !same { continue; }
        length = 0;
        for c in line[name.len..] {
            if c >= '0' && c <= '9' && length < 1000000000 {
                length = length * 10 + (c - '0');
            }
        }
    }
    while body.len < length {
        if !read_stdin(body, min(4096, length - body.len)) { return false; }
    }
    return true;
}

fn send(body: const u8[:]) {
    write_stdout(str("Content-Length: ", body.len, "\r\n\r\n"));
    write_stdout(body);
    flush_stdout();
}

fn put_id(out: u8[>..]&, id: json::Node?) {
    let text, is_text = json::as_string(id);
    if is_text {
        put_string(out, text);
        return;
    }
    let number, is_number = json::as_i64(id);
    if is_number {
        format(out, number);
    } else {
        out.append("null");
    }
}

fn answer(id: json::Node?, result: const u8[:]) {
    var out: u8[>..] = [];
    out.append("{\"jsonrpc\":\"2.0\",\"id\":");
    put_id(out, id);
    out.append(",\"result\":");
    out.append(result);
    out.push('}');
    send(out);
}

fn refuse(
    id: json::Node?,
    code: i64,
    why: const u8[:]
) {
    var out: u8[>..] = [];
    out.append("{\"jsonrpc\":\"2.0\",\"id\":");
    put_id(out, id);
    format(
        out,
        ",\"error\":{\"code\":",
        code,
        ",\"message\":"
    );
    put_string(out, why);
    out.append("}}");
    send(out);
}

fn text_member(n: json::Node?, key: const u8[:]) -> const u8[:] {
    let text, _ = json::as_string(json::member(n, key));
    return text;
}

fn int_member(
    n: json::Node?,
    key: const u8[:],
    other: i64
) -> i64 {
    let v, ok = json::as_i64(json::member(n, key));
    return if ok { v } else { other };
}

fn bool_member(n: json::Node?, key: const u8[:]) -> bool {
    let v, ok = json::as_bool(json::member(n, key));
    return ok && v;
}

// ---- Programs and diagnostics ----

// A file: URI's path, or any other URI as it is.
fn document_name(uri: const u8[:], out: u8[>..]&) {
    if !uri_path(uri, out) {
        out.clear();
        out.append(uri);
    }
}

fn put_uri(out: u8[>..]&, path: const u8[:]) {
    var uri: u8[>..] = [];
    if path.len > 0 && path[0] == '/' {
        path_uri(path, uri);
    } else {
        uri.append(path);
    }
    let at = find_document(path);
    if at >= 0 {
        uri.clear();
        uri.append(document_uri(at));
    }
    put_string(out, uri);
}

// Which root a file was given where there are several. `errors` of a trial.
struct Choice {
    path: PathSpan,
    root: PathSpan,
    package: PathSpan
}

struct Trial {
    root: PathSpan,
    errors: i64
}

// Where several programs have the file, the one in use if there is one, or
// else the first that checks: a folder may well have one that no longer does.
fn choose_root(
    v: Server&,
    path: const u8[:],
    root: u8[>..]&,
    package: u8[>..]&,
    try_them: bool
) {
    var found = Candidates {};
    find_roots(path, found);
    var best = 0;
    if found.roots.len > 1 {
        for c in v.s.choices {
            if bytes_at(v.s, c.path) != path { continue; }
            for r, i in found.roots {
                if found.text[r.start..r.end] == bytes_at(v.s, c.root) {
                    root.append(bytes_at(v.s, c.root));
                    package.append(bytes_at(v.s, c.package));
                    return;
                }
            }
        }
        if try_them {
            var least = 1 << 40;
            var until = clock_ns() + TRIAL_NS;
            for r, i in found.roots {
                if least == 0 || (i > 0 && clock_ns() > until) { break; }
                var name: u8[>..] = [];
                name.append(found.text[r.start..r.end]);
                package_directory.clear();
                package_directory.append(
                    found.text[found.packages[i].start..found.packages[i].end]
                );
                let errors = try_root(v, name);
                if errors < least {
                    least = errors;
                    best = i;
                }
            }
            let a = keep(v.s, path);
            let b = keep(
                v.s,
                found.text[found.roots[best].start..found.roots[best].end]
            );
            let c = keep(
                v.s,
                found.text[found.packages[best].start..found.packages[best].end]
            );
            v.s.choices.push(Choice {
                path: a,
                root: b,
                package: c
            });
        }
    }
    root.append(found.text[found.roots[best].start..found.roots[best].end]);
    package.append(found.text[found.packages[best].start..found.packages[best].end]);
}

const TRIAL_NS: i64 = 2000000000;

// How many errors the types of the program at `root` have.
fn try_root(v: Server&, root: const u8[:]) -> i64 {
    for t in v.s.trials {
        if bytes_at(v.s, t.root) == root { return t.errors; }
    }
    let parsed = analyze_spare(v, root);
    let errors = if parsed {
        spare(v).diagnostics.len
    } else { 1 << 30 };
    let name = keep(v.s, root);
    v.s.trials.push(Trial {
        root: name,
        errors: errors
    });
    return errors;
}

fn root_for(v: Server&, path: const u8[:]) -> i64 {
    var root: u8[>..] = [];
    var package: u8[>..] = [];
    choose_root(
        v,
        path,
        root,
        package,
        true
    );
    for r, i in v.s.roots {
        if bytes_at(v.s, r.path) == root && bytes_at(v.s, r.package) == package {
            return i;
        }
    }
    let a = keep(v.s, root);
    let b = keep(v.s, package);
    v.s.roots.push(Root {
        path: a,
        package: b,
        stale: true,
        used: true
    });
    return v.s.roots.len - 1;
}

// Finds each open file's root again: files or their imports have changed.
fn place_documents(v: Server&) {
    v.s.of_document.clear();
    for i in documents.len {
        var path: u8[>..] = [];
        path.append(document_path(i));
        let r = root_for(v, path);
        v.s.of_document.push(r);
    }
    for i in v.s.roots.len {
        var used = false;
        for r in v.s.of_document {
            if r == i {
                used = true;
            }
        }
        if !used && v.s.roots[i].used {
            drop_rows(v, i);
        }
        if used && !v.s.roots[i].used {
            v.s.roots[i].stale = true;
        }
        v.s.roots[i].used = used;
    }
}

fn drop_rows(v: Server&, root: i64) {
    var kept: Row[>..] = [];
    for r in v.s.rows {
        if r.root != root {
            kept.push(r);
        }
    }
    v.s.rows.clear();
    v.s.rows.append(kept);
}

// Marks the programs that have `path`, or all of them where it is empty.
fn mark_stale(v: Server&, path: const u8[:]) {
    if path.len == 0 {
        for i in v.s.roots.len {
            v.s.roots[i].stale = true;
        }
        return;
    }
    for r in v.s.rows {
        if bytes_at(v.s, r.path) == path {
            v.s.roots[r.root].stale = true;
        }
    }
    let at = find_document(path);
    if at >= 0 && at < v.s.of_document.len {
        v.s.roots[v.s.of_document[at]].stale = true;
    }
}

fn put_diagnostic(
    c: LineCursor&,
    start: i64,
    end: i64,
    message: const u8[:],
    warning: bool,
    out: u8[>..]&
) {
    out.append("{\"range\":");
    put_range(
        out,
        c,
        start,
        end
    );
    out.append(if warning { ",\"severity\":2" } else { ",\"severity\":1" });
    out.append(",\"source\":\"goose\",\"message\":");
    put_string(out, message);
    out.push('}');
}

// Keeps the diagnostics of one source from the `from`th on.
fn add_diagnostics(
    s: State&,
    p: const Program&,
    r: i64,
    source: i64,
    path: PathSpan,
    found: const Diagnostic[:],
    warning: bool,
    late: bool
) {
    let text = source_text(p, source);
    var c = LineCursor { text: text };
    for d in found {
        if d.source != source { continue; }
        let start, end = diagnostic_span(text, p.sources[source].text_start, d);
        var out: u8[>..] = [];
        put_diagnostic(
            c,
            start,
            end,
            p.messages[d.message_start..d.message_start + d.message_len],
            warning,
            out
        );
        let json = keep(s, out);
        let message = keep(
            s,
            p.messages[d.message_start..d.message_start + d.message_len]
        );
        s.rows.push(Row {
            root: r,
            path: path,
            json: json,
            message: message,
            start: start,
            end: end,
            warning: warning,
            late: late
        });
    }
}

// Checks the types of root `r` and keeps what it found. The program becomes
// the one that questions are answered from if it parsed.
fn check_root(v: Server&, r: i64) {
    let began = clock_ns();
    let root = v.s.roots[r];
    // Checked again only because another program was in its place.
    let same = !root.stale && !root.late;
    v.s.roots[r].stale = false;
    package_directory.clear();
    package_directory.append(bytes_at(v.s, root.package));
    var path: u8[>..] = [];
    path.append(bytes_at(v.s, root.path));
    let parsed = analyze_spare(v, path);
    let p = spare(v);
    let due = parsed && (if v.good_is_b { scopes_a.due } else { scopes_b.due });
    v.s.roots[r].late = due && !same;
    // What the last check of its lifetimes found stands until the next has
    // run, moved along with the text.
    var old: Row[>..] = [];
    if due && (same || v.good_root == r) {
        for w in v.s.rows {
            if w.root == r && w.late && w.json.end > w.json.start {
                old.push(w);
            }
        }
    }
    drop_rows(v, r);
    for i in p.sources.len {
        if p.sources[i].library { continue; }
        let name = keep(v.s, source_path(p, i));
        v.s.rows.push(Row {
            root: r,
            path: name,
            json: PathSpan {
                start: 0,
                end: 0
            }
        });
        add_diagnostics(
            v.s,
            p,
            r,
            i,
            name,
            p.diagnostics,
            false,
            false
        );
        add_diagnostics(
            v.s,
            p,
            r,
            i,
            name,
            p.warnings,
            true,
            false
        );
        let text = source_text(p, i);
        var c = LineCursor { text: text };
        for w in old {
            if bytes_at(v.s, w.path) != source_path(p, i) { continue; }
            if same {
                var kept = w;
                kept.path = name;
                v.s.rows.push(kept);
                continue;
            }
            let before = find_source(good(v), source_path(p, i));
            if before < 0 { continue; }
            let start = carry_offset(source_text(good(v), before), text, w.start);
            let end = carry_offset(source_text(good(v), before), text, w.end);
            if start < 0 || end < start { continue; }
            var out: u8[>..] = [];
            var message: u8[>..] = [];
            message.append(bytes_at(v.s, w.message));
            put_diagnostic(
                c,
                start,
                end,
                message,
                w.warning,
                out
            );
            var moved = w;
            moved.path = name;
            moved.json = keep(v.s, out);
            moved.start = start;
            moved.end = end;
            v.s.rows.push(moved);
        }
    }
    if parsed {
        v.good_is_b = !v.good_is_b;
        v.good_root = r;
        index_nodes(good(v));
    }
    v.s.roots[r].took = clock_ns() - began;
}

// Checks the lifetimes of root `r`, and its types again if the program was
// not kept.
fn check_root_lifetimes(v: Server&, r: i64) {
    if v.good_root != r || !(if v.good_is_b { scopes_b.due } else { scopes_a.due }) {
        check_root(v, r);
        if !v.s.roots[r].late { return; }
    }
    let began = clock_ns();
    v.s.roots[r].late = false;
    let p = good(v);
    let errors = p.diagnostics.len;
    let warnings = p.warnings.len;
    if v.good_is_b {
        analyze_lifetimes(v.b, scopes_b);
    } else {
        analyze_lifetimes(v.a, scopes_a);
    }
    var kept: Row[>..] = [];
    for w in v.s.rows {
        if w.root != r || !w.late {
            kept.push(w);
        }
    }
    v.s.rows.clear();
    v.s.rows.append(kept);
    for w in kept {
        if w.root != r || w.json.end > w.json.start { continue; }
        let i = find_source(p, bytes_at(v.s, w.path));
        if i < 0 { continue; }
        add_diagnostics(
            v.s,
            p,
            r,
            i,
            w.path,
            p.diagnostics[errors..],
            false,
            true
        );
        add_diagnostics(
            v.s,
            p,
            r,
            i,
            w.path,
            p.warnings[warnings..],
            true,
            true
        );
    }
    v.s.roots[r].took += clock_ns() - began;
}

// Sends every file's diagnostics that a client may not have. An open file's
// come from its own program; another's from any program that has it.
fn publish(v: Server&) {
    var files: PathSpan[>..] = [];
    for r in v.s.rows {
        if r.json.end == r.json.start {
            add_file(v.s, files, r.path);
        }
    }
    for f in v.s.published {
        add_file(v.s, files, f.path);
    }
    var now: Published[>..] = [];
    for f in files {
        let path = bytes_at(v.s, f);
        let open = find_document(path);
        var list: u8[>..] = [];
        var sent: PathSpan[>..] = [];
        for r in v.s.rows {
            if r.json.end == r.json.start || bytes_at(v.s, r.path) != path { continue; }
            if open >= 0 && v.s.of_document[open] != r.root { continue; }
            var again = false;
            for x in sent {
                if bytes_at(v.s, x) == bytes_at(v.s, r.json) {
                    again = true;
                    break;
                }
            }
            if again { continue; }
            if sent.len > 0 {
                list.push(',');
            }
            sent.push(r.json);
            list.append(bytes_at(v.s, r.json));
        }
        let hash = hash(list);
        var known = false;
        var same = false;
        for x in v.s.published {
            if bytes_at(v.s, x.path) == path {
                known = true;
                same = x.hash == hash;
            }
        }
        if sent.len > 0 {
            now.push(Published {
                path: f,
                hash: hash
            });
        }
        // An open file's marks have moved with the editor's text, so they are
        // sent again even if they are the same.
        if open < 0 &&
            (same ||
                    (sent.len == 0 &&
                            !known)) { continue; }
        var out: u8[>..] = [];
        out.append(
            "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":"
        );
        put_uri(out, path);
        if open >= 0 {
            format(out, ",\"version\":", documents[open].version);
        }
        out.append(",\"diagnostics\":[");
        out.append(list);
        out.append("]}}");
        send(out);
    }
    v.s.published.clear();
    v.s.published.append(now);
    pack_state(v.s);
}

fn add_file(
    s: const State&,
    files: PathSpan[>..]&,
    f: PathSpan
) {
    for x in files {
        if bytes_at(s, x) == bytes_at(s, f) { return; }
    }
    files.push(f);
}

// Drops the bytes nothing names any more, once they are most of them.
fn pack_state(s: State&) {
    if s.bytes.len < 4194304 { return; }
    var kept: u8[>..] = [];
    for i in s.roots.len {
        s.roots[i].path = move_bytes(s, kept, s.roots[i].path);
        s.roots[i].package = move_bytes(s, kept, s.roots[i].package);
    }
    for i in s.rows.len {
        s.rows[i].path = move_bytes(s, kept, s.rows[i].path);
        s.rows[i].json = move_bytes(s, kept, s.rows[i].json);
        s.rows[i].message = move_bytes(s, kept, s.rows[i].message);
    }
    for i in s.choices.len {
        s.choices[i].path = move_bytes(s, kept, s.choices[i].path);
        s.choices[i].root = move_bytes(s, kept, s.choices[i].root);
        s.choices[i].package = move_bytes(s, kept, s.choices[i].package);
    }
    for i in s.trials.len {
        s.trials[i].root = move_bytes(s, kept, s.trials[i].root);
    }
    for i in s.published.len {
        s.published[i].path = move_bytes(s, kept, s.published[i].path);
    }
    s.bytes.clear();
    s.bytes.append(kept);
}

fn move_bytes(
    s: const State&,
    to: u8[>..]&,
    at: PathSpan
) -> PathSpan {
    let start = to.len;
    to.append(s.bytes[at.start..at.end]);
    return PathSpan {
        start: start,
        end: to.len
    };
}

fn any_stale(v: Server&) -> bool {
    for r in v.s.roots {
        if r.stale && r.used { return true; }
    }
    return false;
}

fn first_late(v: Server&) -> i64 {
    for r, i in v.s.roots {
        if r.late && r.used { return i; }
    }
    return -1;
}

// Checks the types of every program that changed.
fn check_stale(v: Server&) {
    if !any_stale(v) { return; }
    for i in v.s.roots.len {
        if v.s.roots[i].stale && v.s.roots[i].used {
            check_root(v, i);
        }
    }
    publish(v);
}

// The longest a check waits for typing to stop, and the longest that messages
// wait meanwhile, as the server cannot look whether there are any.
const QUIET_NS: i64 = 100000000;
const LATE_NS: i64 = 600000000; // The same before checking lifetimes.
const NAP_MS: i64 = 20;

// After an edit. The client answers in order, so when its answer to a
// question comes, every edit it made before has been read: checking then,
// not at once, checks the last of a run of quick edits only.
fn check_later(v: Server&) {
    if !v.can_ask {
        check_stale(v);
        loop {
            let r = first_late(v);
            if r < 0 { break; }
            check_root_lifetimes(v, r);
            publish(v);
        }
        return;
    }
    // A check that takes long is worth a wait for the next key.
    var took = 0;
    for r in v.s.roots {
        if r.stale && r.used {
            took += r.took;
        }
    }
    v.quiet = clock_ns() + min(QUIET_NS, took / 10);
    ask_client(v);
}

fn ask_client(v: Server&) {
    if v.waiting { return; }
    v.waiting = true;
    v.asked++;
    send(str(
        "{\"jsonrpc\":\"2.0\",\"id\":\"edits-",
        v.asked,
        "\",\"method\":\"workspace/configuration\",\"params\":{\"items\":[{\"section\":\"goose\"}]}}"
    ));
}

// A question may have had a program checked, and closing a file does: the
// lifetimes of what they left are still to come. So is asking again for what
// was answered from before the check.
fn catch_up(v: Server&) {
    if !v.done {
        refresh(v);
    }
    if v.waiting || v.done || first_late(v) < 0 { return; }
    if v.can_ask {
        ask_client(v);
    } else {
        check_later(v);
    }
}

// The client has nothing more to say for now.
fn check_in_quiet(v: Server&) {
    let stale = any_stale(v);
    let late = first_late(v);
    if !stale && late < 0 { return; }
    if clock_ns() < v.quiet {
        sleep_ms(NAP_MS);
    } else if stale {
        var took = 0;
        for r in v.s.roots {
            if r.stale && r.used {
                took += r.took;
            }
        }
        check_stale(v);
        refresh(v);
        v.quiet = clock_ns() + min(LATE_NS, took / 4);
    } else {
        check_root_lifetimes(v, late);
        publish(v);
    }
    if any_stale(v) || first_late(v) >= 0 {
        ask_client(v);
    }
}

// ---- Places ----

// A question's document and byte offset in its text. False if it is not open.
struct Place {
    document: i64,
    offset: i64
}

fn find_place(params: json::Node?, place: Place&) -> bool {
    var path: u8[>..] = [];
    document_name(text_member(json::member(params, "textDocument"), "uri"), path);
    place.document = find_document(path);
    if place.document < 0 { return false; }
    let position = json::member(params, "position");
    place.offset = offset_at(
        document_text(place.document),
        int_member(position, "line", 0),
        int_member(position, "character", 0)
    );
    return true;
}

// The document's source in the good program, checked again if it is stale and
// `fresh` asks for that. Large programs take long enough to notice, so what an
// editor asks on its own, as the cursor moves, is answered without.
fn program_source(
    v: Server&,
    document: i64,
    fresh: bool
) -> i64 {
    let r = v.s.of_document[document];
    if v.good_root != r || (fresh && v.s.roots[r].stale) {
        check_root(v, r);
        publish(v);
    }
    if v.good_root != r { return -1; }
    return find_source(good(v), document_path(document));
}

// The name at a place, as a token of the good program.
fn place_token(
    v: Server&,
    place: Place&,
    fresh: bool = true
) -> i64 {
    let source = program_source(v, place.document, fresh);
    if source < 0 { return -1; }
    let at = carry_offset(
        document_text(place.document),
        source_text(good(v), source),
        place.offset
    );
    if at < 0 { return -1; }
    return token_at(good(v), source, at);
}

fn put_location(
    p: const Program&,
    target: Target,
    out: u8[>..]&
) {
    out.append("{\"uri\":");
    put_uri(out, source_path(p, target.source));
    out.append(",\"range\":");
    put_token_range(p, target.token, out);
    out.push('}');
}

// A token's range in its file as the editor has it now.
fn put_token_range(
    p: const Program&,
    token: i64,
    out: u8[>..]&
) {
    let t: const Token& = p.tokens[token];
    let base = p.sources[t.source].text_start;
    let old = source_text(p, t.source);
    var start: i64 = t.start - base;
    var end: i64 = t.end - base;
    let open = find_document(source_path(p, t.source));
    let now = if open >= 0 { document_text(open) } else { old };
    if open >= 0 {
        start = max(0, carry_offset(old, now, start));
        end = max(start, carry_offset(old, now, end));
    }
    var c = LineCursor { text: now };
    put_range(
        out,
        c,
        start,
        end
    );
}

// ---- Questions ----

fn hover(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) {
    let token = place_token(v, place);
    if token < 0 {
        out.append("null");
        return;
    }
    let p = good(v);
    let target = resolve_loosely(p, token);
    var body: u8[>..] = [];
    var docs: u8[>..] = [];
    if target.token >= 0 {
        let node = token_nodes[token];
        let own = node >= 0 &&
            (p.nodes[node].kind == N_NAME ||
                    p.nodes[node].kind == N_MEMBER);
        describe(
            p,
            target.token,
            if own {
                p.nodes[node].type_id as i64
            } else { -1 },
            body
        );
        put_docs(p, target.token, docs);
    } else {
        let node = token_nodes[token];
        if node < 0 {
            out.append("null");
            return;
        }
        let n = p.nodes[node];
        if is_builtin(p, n) {
            format(body, "builtin ", token_text(p, token));
        } else if n.type_id >= 0 && n.kind != N_CALL {
            format(body, token_text(p, token), ": ");
            put_type(p, n.type_id, body);
        }
    }
    if body.len == 0 {
        out.append("null");
        return;
    }
    var text: u8[>..] = [];
    format(
        text,
        "```goose\n",
        body[..],
        "\n```\n"
    );
    if docs.len > 0 {
        format(text, "\n", docs[..]);
    }
    out.append("{\"contents\":{\"kind\":\"markdown\",\"value\":");
    put_string(out, text);
    out.append("},\"range\":");
    put_token_range(p, token, out);
    out.push('}');
}

// The file an import at the place names, if it is on one.
fn import_target(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) -> bool {
    let text = document_text(place.document);
    var l = syn::Lexed {};
    syn::lex(text, l);
    for t, i in l.toks {
        if t.kind != syn::T_IMPORT || t.start > place.offset { continue; }
        var at = i + 1;
        while l.toks[at].kind == syn::T_DOT || l.toks[at].kind == syn::T_IDENT {
            at++;
        }
        if l.toks[at].kind != syn::T_SEMI || l.toks[at].start < place.offset {
            continue;
        }
        var first = i + 1;
        let relative = l.toks[first].kind == syn::T_DOT;
        if relative {
            first++;
        }
        for pass in 2 {
            out.clear();
            if relative {
                out.append(directory_of(document_path(place.document)));
            }
            else if pass == 0 {
                out.append(
                    bytes_at(v.s, v.s.roots[v.s.of_document[place.document]].package)
                );
            }
            else {
                out.append(standard_library);
            }
            for k in first..at {
                if l.toks[k].kind == syn::T_IDENT {
                    out.push('/');
                    out.append(text[l.toks[k].start..l.toks[k].end]);
                }
            }
            out.append(".goose");
            if overlay_exists(out) { return true; }
        }
    }
    return false;
}

fn definition(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) {
    var file: u8[>..] = [];
    if import_target(v, place, file) {
        out.append("{\"uri\":");
        put_uri(out, file);
        out.append(
            ",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}}}"
        );
        return;
    }
    var token = place_token(v, place, false);
    if token < 0 {
        token = place_token(v, place);
    }
    let target = if token < 0 { NO_TARGET } else {
        resolve_loosely(good(v), token)
    };
    if target.token < 0 {
        out.append("null");
        return;
    }
    put_location(good(v), target, out);
}

// One use of a name: a file, its bytes, and whether it could be told what
// they refer to.
struct Use {
    path: PathSpan,
    start: i64,
    end: i64,
    sure: bool,
    declares: bool
}

root struct Uses {
    text: u8[>..] = [],
    list: Use[>..] = [],
    files: PathSpan[>..] = [],
    partial: bool = false
}

// Adds the uses in program `p` of the declaration whose name is at byte
// `offset` of the file `path`.
fn add_uses(
    p: Program&,
    path: const u8[:],
    offset: i64,
    only: i64,
    uses: Uses&
) {
    let source = find_source(p, path);
    if source < 0 { return; }
    let name = token_at(p, source, offset);
    if name < 0 { return; }
    let word = p.tokens[name].text_start;
    let node = declaring_node(p, name);
    let member = node >= 0 &&
        (p.nodes[node].kind == N_FIELD ||
                p.nodes[node].kind == N_VARIANT);
    let callable = node >= 0 && p.nodes[node].kind == N_FUNCTION;
    for i in p.sources.len {
        let s = p.sources[i];
        if s.library || (only >= 0 && i != only) { continue; }
        var file = PathSpan {
            start: 0,
            end: 0
        };
        var known = false;
        for f in uses.files {
            if uses.text[f.start..f.end] == source_path(p, i) {
                file = f;
                known = true;
                break;
            }
        }
        if !known {
            let start = uses.text.len;
            uses.text.append(source_path(p, i));
            file = PathSpan {
                start: start,
                end: uses.text.len
            };
            uses.files.push(file);
        }
        for t in s.token_start..s.token_end {
            if p.tokens[t].kind != T_IDENT || p.tokens[t].text_start != word {
                continue;
            }
            let target = resolve_loosely(p, t);
            let same = target.token == name;
            if !same && target.token >= 0 { continue; }
            if !same {
                // Nothing says what this one is. After a dot it can only be a
                // member or a function; a checked builtin is neither.
                let dotted = token_kind(p, t - 1) == T_DOT;
                if dotted && !member && !callable { continue; }
                if !dotted && member && token_kind(p, t + 1) != T_COLON { continue; }
                let n = token_nodes[t];
                if n >= 0 && p.nodes[n].symbol >= 0 { continue; }
                if token_kind(p, t - 1) == T_IMPORT || token_kind(p, t - 1) == T_NAMESPACE {
                    continue;
                }
            }
            let start = p.tokens[t].start - s.text_start;
            var again = -1;
            for u, k in uses.list {
                if u.start == start && u.path.start == file.start {
                    again = k;
                    break;
                }
            }
            if again >= 0 {
                if same {
                    uses.list[again].sure = true;
                }
                continue;
            }
            uses.list.push(Use {
                path: file,
                start: start,
                end: p.tokens[t].end - s.text_start,
                sure: same,
                declares: t == name
            });
        }
    }
}

const SEARCH_NS: i64 = 6000000000; // How long a search of the workspace may take.

// The uses of the declaration that `token` of the good program refers to, in
// every program of the workspace that has its file. False if there is none.
fn find_uses(
    v: Server&,
    token: i64,
    whole: bool,
    uses: Uses&,
    library: bool&
) -> bool {
    if token < 0 { return false; }
    let p = good(v);
    let target = resolve_loosely(p, token);
    if target.token < 0 { return false; }
    library = p.sources[target.source].library;
    var path: u8[>..] = [];
    path.append(source_path(p, target.source));
    let offset = p.tokens[target.token].start - p.sources[target.source].text_start;
    if !whole {
        add_uses(
            p,
            path,
            offset,
            p.tokens[token].source,
            uses
        );
        return true;
    }
    add_uses(
        p,
        path,
        offset,
        -1,
        uses
    );
    var word: u8[>..] = [];
    word.append(token_text(p, target.token));
    // A local's uses are all in its own file.
    let node = declaring_node(p, target.token);
    let local = node >= 0 &&
        (p.nodes[node].kind == N_PARAM ||
                p.nodes[node].kind == N_BINDING ||
                (p.nodes[node].kind == N_VARIABLE &&
                        enclosed(p, target.token)));
    if local { return true; }

    let until = clock_ns() + SEARCH_NS;
    var files = Paths {};
    for f in workspace_folders.spans {
        files_under(workspace_folders.text[f.start..f.end], files);
    }
    var changed = false;
    for f in files.spans {
        if clock_ns() > until {
            uses.partial = true;
            break;
        }
        let file = files.text[f.start..f.end];
        var known = false;
        for k in uses.files {
            if uses.text[k.start..k.end] == file {
                known = true;
                break;
            }
        }
        if known { continue; }
        var text: u8[>..] = [];
        if !overlay_read(file, text) || find(text, word) < 0 { continue; }
        var root: u8[>..] = [];
        var package: u8[>..] = [];
        choose_root(
            v,
            file,
            root,
            package,
            false
        );
        // Reading the imports is much quicker than checking the program.
        var budget = ROOT_CANDIDATES;
        if !program_has(
            root,
            package,
            path,
            budget,
            if library { standard_library[..] } else { "" }
        ) && budget > 0 { continue; }
        package_directory.clear();
        package_directory.append(package);
        if !analyze_spare(v, root) {
            // Broken, but it may well have the file.
            if find_source(spare(v), path) >= 0 {
                uses.partial = true;
            }
            continue;
        }
        if find_source(spare(v), path) < 0 { continue; }
        index_nodes(spare(v));
        changed = true;
        add_uses(
            spare(v),
            path,
            offset,
            -1,
            uses
        );
    }
    if changed {
        index_nodes(good(v));
    }
    return true;
}

// Whether a token is inside braces: a declaration there is a local.
fn enclosed(p: const Program&, token: i64) -> bool {
    var depth = 0;
    for t in p.sources[p.tokens[token].source].token_start..token {
        let k = p.tokens[t].kind;
        if k == T_LCURLY {
            depth++;
        } else if k == T_RCURLY {
            depth--;
        }
    }
    return depth > 0;
}

fn put_use_range(
    uses: const Uses&,
    u: Use,
    out: u8[>..]&
) {
    var text: u8[>..] = [];
    overlay_read(uses.text[u.path.start..u.path.end], text);
    var c = LineCursor { text: text };
    put_range(
        out,
        c,
        u.start,
        u.end
    );
}

fn references(
    v: Server&,
    place: Place&,
    declarations: bool,
    out: u8[>..]&
) {
    var uses = Uses {};
    var library = false;
    if !find_uses(
        v,
        place_token(v, place),
        true,
        uses,
        library
    ) {
        out.append("null");
        return;
    }
    out.push('[');
    var first = true;
    for u in uses.list {
        if !u.sure || (u.declares && !declarations) { continue; }
        if !first {
            out.push(',');
        }
        first = false;
        out.append("{\"uri\":");
        put_uri(out, uses.text[u.path.start..u.path.end]);
        out.append(",\"range\":");
        put_use_range(uses, u, out);
        out.push('}');
    }
    out.push(']');
}

fn highlights(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) {
    var uses = Uses {};
    var library = false;
    if !find_uses(
        v,
        place_token(v, place, false),
        false,
        uses,
        library
    ) {
        out.append("null");
        return;
    }
    // The program may be older than the document's text.
    let text = document_text(place.document);
    let edit = find_edit(
        source_text(good(v), find_source(good(v), document_path(place.document))),
        text
    );
    out.push('[');
    var first = true;
    for u in uses.list {
        let start = carry(edit, u.start);
        let end = carry(edit, u.end);
        if !u.sure || start < 0 || end < start { continue; }
        if !first {
            out.push(',');
        }
        first = false;
        out.append("{\"range\":");
        var c = LineCursor { text: text };
        put_range(
            out,
            c,
            start,
            end
        );
        out.push('}');
    }
    out.push(']');
}

// Refuses what it cannot do completely: a rename that misses a use breaks
// the program.
fn rename(
    v: Server&,
    id: json::Node?,
    place: Place&,
    name: const u8[:]
) {
    if name.len == 0 ||
        !syn::is_ident_start(name[0]) ||
        syn::keyword(name) != syn::T_IDENT {
        refuse(id, E_PARAMS, "not a name");
        return;
    }
    for c in name {
        if !syn::is_ident(c) {
            refuse(id, E_PARAMS, "not a name");
            return;
        }
    }
    var uses = Uses {};
    var library = false;
    if !find_uses(
        v,
        place_token(v, place),
        true,
        uses,
        library
    ) {
        refuse(id, E_FAILED, "nothing to rename here");
        return;
    }
    if library {
        refuse(id, E_FAILED, "this name is the standard library's");
        return;
    }
    if uses.partial {
        refuse(
            id,
            E_FAILED,
            "a program that has this file does not check, or the workspace is too large to search"
        );
        return;
    }
    for r in v.s.rows {
        if r.root == v.good_root && find(bytes_at(v.s, r.json), "\"severity\":1") >= 0 {
            refuse(
                id,
                E_FAILED,
                "the program has errors, so uses of this name could be missed"
            );
            return;
        }
    }
    for u in uses.list {
        if u.sure { continue; }
        var text: u8[>..] = [];
        let path = uses.text[u.path.start..u.path.end];
        overlay_read(path, text);
        var line = 1;
        for c in text[..u.start] {
            if c == '\n' {
                line++;
            }
        }
        refuse(
            id,
            E_FAILED,
            str(
                "cannot tell what the same name refers to at ",
                path,
                ":",
                line,
                ", in code no program calls"
            )
        );
        return;
    }
    var out: u8[>..] = [];
    out.append("{\"changes\":{");
    var files = 0;
    for f in uses.files {
        var edits = 0;
        for u in uses.list {
            if u.path.start != f.start { continue; }
            if edits == 0 {
                if files > 0 {
                    out.push(',');
                }
                files++;
                put_uri(out, uses.text[f.start..f.end]);
                out.append(":[");
            } else {
                out.push(',');
            }
            edits++;
            out.append("{\"range\":");
            put_use_range(uses, u, out);
            out.append(",\"newText\":");
            put_string(out, name);
            out.push('}');
        }
        if edits > 0 {
            out.push(']');
        }
    }
    out.append("}}");
    answer(id, out);
}

fn prepare_rename(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) {
    let token = place_token(v, place);
    let target = if token < 0 { NO_TARGET } else {
        resolve_loosely(good(v), token)
    };
    if target.token < 0 || good(v).sources[target.source].library {
        out.append("null");
        return;
    }
    put_token_range(good(v), token, out);
}

fn symbol_kind(k: u8) -> i64 {
    if k == syn::D_FUNCTION { return 12; }
    if k == syn::D_STRUCT { return 23; }
    if k == syn::D_ENUM { return 10; }
    if k == syn::D_VARIANT { return 22; }
    if k == syn::D_FIELD { return 8; }
    if k == syn::D_NAMESPACE { return 3; }
    if k == syn::D_ALIAS { return 5; }
    return 13;
}

recursive fn put_symbols(
    text: const u8[:],
    l: const syn::Lexed&,
    t: const syn::Tree&,
    parent: i64,
    c: LineCursor&,
    out: u8[>..]&
) {
    out.push('[');
    var first = true;
    for d, i in t.decls {
        if d.parent != parent || d.kind == syn::D_IMPORT || i <= parent { continue; }
        if !first {
            out.push(',');
        }
        first = false;
        let name = l.toks[d.name];
        out.append("{\"name\":");
        put_string(
            out,
            if name.end > name.start {
                text[name.start..name.end]
            } else { "?" }
        );
        format(
            out,
            ",\"kind\":",
            symbol_kind(d.kind),
            ",\"range\":"
        );
        put_range(
            out,
            c,
            min(l.toks[d.first].start, name.start),
            max(l.toks[d.last].end, name.end)
        );
        out.append(",\"selectionRange\":");
        put_range(
            out,
            c,
            name.start,
            name.end
        );
        out.append(",\"children\":");
        put_symbols(
            text,
            l,
            t,
            i,
            c,
            out
        );
        out.push('}');
    }
    out.push(']');
}

fn document_symbols(place: Place&, out: u8[>..]&) {
    let text = document_text(place.document);
    var l = syn::Lexed {};
    var t = syn::Tree {};
    syn::lex(text, l);
    syn::parse(text, l, t);
    var c = LineCursor { text: text };
    put_symbols(
        text,
        l,
        t,
        -1,
        c,
        out
    );
}

fn folding(place: Place&, out: u8[>..]&) {
    let text = document_text(place.document);
    var l = syn::Lexed {};
    syn::lex(text, l);
    var open: i64[>..] = [];
    var first = true;
    out.push('[');
    for t, i in l.toks {
        if t.kind == syn::T_LCURLY ||
            t.kind == syn::T_LPAREN ||
            t.kind == syn::T_LBRACKET {
            open.push(i);
        }
        else if (t.kind == syn::T_RCURLY ||
                t.kind == syn::T_RPAREN ||
                t.kind == syn::T_RBRACKET) &&
            open.len > 0 {
            let from = syn::line_of(l, l.toks[open.pop()].start);
            let to = syn::line_of(l, t.start) - 1;
            if to > from {
                put_fold(
                    out,
                    from,
                    to,
                    "",
                    first
                );
            }
        }
    }
    // Runs of line comments, and of imports.
    var i = 0;
    while i < l.comments.len {
        let from = syn::line_of(l, l.comments[i].start);
        var to = syn::line_of(l, l.comments[i].end);
        while i + 1 < l.comments.len && syn::line_of(l, l.comments[i + 1].start) == to + 1 {
            i++;
            to = syn::line_of(l, l.comments[i].end);
        }
        if to > from {
            put_fold(
                out,
                from,
                to,
                "comment",
                first
            );
        }
        i++;
    }
    var from = -1;
    var to = -1;
    for t in l.toks {
        if t.kind == syn::T_IMPORT {
            to = syn::line_of(l, t.start);
            if from < 0 {
                from = to;
            }
        }
        else if t.kind == syn::T_FN ||
            t.kind == syn::T_STRUCT ||
            t.kind == syn::T_LCURLY { break; }
    }
    if to > from {
        put_fold(
            out,
            from,
            to,
            "imports",
            first
        );
    }
    out.push(']');
}

fn put_fold(
    out: u8[>..]&,
    from: i64,
    to: i64,
    kind: const u8[:],
    first: bool&
) {
    if !first {
        out.push(',');
    }
    first = false;
    format(
        out,
        "{\"startLine\":",
        from,
        ",\"endLine\":",
        to
    );
    if kind.len > 0 {
        format(
            out,
            ",\"kind\":\"",
            kind,
            "\""
        );
    }
    out.push('}');
}

// Whether the letters of `query` are in `name` in order, whatever their case.
fn matches(name: const u8[:], query: const u8[:]) -> bool {
    var at = 0;
    for c in name {
        if at < query.len && (c | 0x20) == (query[at] | 0x20) {
            at++;
        }
    }
    return at == query.len;
}

fn workspace_symbols(
    v: Server&,
    query: const u8[:],
    out: u8[>..]&
) {
    out.push('[');
    var count = 0;
    let p = good(v);
    if v.good_root >= 0 {
        for s in p.sources.len {
            if p.sources[s].library { continue; }
            each_declaration(p, s) { d =>
                let n = p.nodes[d];
                let kind = declaration_kind(n);
                if kind != 0 &&
                    n.token >= 0 &&
                    count < 500 &&
                    matches(token_text(p, n.token), query) {
                    if count > 0 {
                        out.push(',');
                    }
                    count++;
                    out.append("{\"name\":");
                    put_string(out, token_text(p, n.token));
                    format(
                        out,
                        ",\"kind\":",
                        if kind == C_FUNCTION { 12 } else if kind == C_STRUCT { 23 } else if kind == C_ENUM {
                            10
                        } else { 13 }
                    );
                    out.append(",\"location\":");
                    put_location(
                        p,
                        Target {
                            source: s,
                            token: n.token
                        },
                        out
                    );
                    out.push('}');
                }
            };
        }
    }
    out.push(']');
}

// The edits that format a document, only those that touch lines from..to.
fn formatting(
    place: Place&,
    from: i64,
    to: i64,
    out: u8[>..]&
) -> bool {
    let input = document_text(place.document);
    var text: u8[>..] = [];
    var lexed = syn::Lexed {};
    var tree = syn::Tree {};
    var layout = syn::Layout {};
    var result: u8[>..] = [];
    var again = syn::Lexed {};
    var why: u8[>..] = [];
    var w = FmtWork {
        text: text,
        lexed: lexed,
        tree: tree,
        layout: layout,
        out: result,
        again: again
    };
    if !format_text(w, input, why) {
        if w.refused {
            let d = lexed.diags[0];
            format(
                out,
                "line ",
                syn::line_of(lexed, d.start) + 1,
                ": ",
                lexed.messages[d.text..d.text + d.len]
            );
        }
        return false;
    }
    // The verified output has exactly the same ordered tokens and comments.
    // The renderer can split a line but never joins two nonblank lines. Match
    // these anchors instead of guessing where runs of similar lines align.
    var original = syn::Layout {};
    syn::collect(text, lexed, original);
    if original.items.len != layout.items.len { return false; }
    out.push('[');
    var c = LineCursor { text: input };
    var a = 0;
    var b = 0;
    var line = 0;
    var first = true;
    fn emit(x: i64, y: i64) {
        if line >= from && line <= to && input[a..x] != result[b..y] {
            if !first {
                out.push(',');
            }
            first = false;
            out.append("{\"range\":");
            put_range(
                out,
                c,
                a,
                x
            );
            out.append(",\"newText\":");
            put_string(out, result[b..y]);
            out.push('}');
        }
        a = x;
        b = y;
    }
    for it, i in original.items {
        if it.nl == 0 { continue; }
        let next = syn::line_of(lexed, it.start);
        // Positions in the editor count the BOM and both bytes of CRLF.
        var x = a;
        var n = line;
        while n < next && x < input.len {
            if input[x] == '\n' {
                n++;
            }
            x++;
        }
        let target = syn::line_of(again, layout.items[i].start);
        emit(x, again.lines[target]);
        line = next;
    }
    emit(input.len, result.len);
    out.push(']');
    return true;
}

// ---- Completion ----

// Sets the trial text to the document without the name being typed at
// `start`, and what it needs around that to parse.
fn completion(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) {
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    let start, _ = word_around(text, place.offset);
    let prefix = text[start..place.offset];
    var l = syn::Lexed {};
    var t = syn::Tree {};
    syn::lex(text, l);
    for c in l.comments {
        if c.start < place.offset &&
            place.offset <= c.end &&
            (!c.multi ||
                    place.offset < c.end) {
            out.append("null");
            return;
        }
    }
    // The last token that ends before the name.
    var last = -1;
    for k, i in l.toks {
        if k.kind != syn::T_EOF && k.end <= start {
            last = i;
        } else if k.kind != syn::T_EOF && k.start < start && k.end > start {
            out.append("null");
            return;
        }
    }
    let before = if last >= 0 {
        l.toks[last].kind as i64
    } else { syn::T_EOF };
    if before == syn::T_INT {
        if l.toks[last].end == start && prefix.len > 0 {
            out.append("null");
            return;
        }
    }
    var items = Items {};
    let source = program_source(v, place.document, false);
    if before == syn::T_DOT && last > 0 {
        let value = l.toks[last - 1];
        complete_member(
            v,
            place,
            value.start,
            value.end,
            l.toks[last].start,
            prefix,
            items
        );
    } else if before == syn::T_COLONCOLON && last > 0 {
        var space: u8[>..] = [];
        var first = last - 1;
        while first > 1 && l.toks[first - 1].kind == syn::T_COLONCOLON {
            first -= 2;
        }
        space.append(text[l.toks[first].start..l.toks[last].end]);
        if v.good_root >= 0 {
            put_declarations(
                good(v),
                items,
                space,
                prefix
            );
        }
    } else {
        syn::parse(text, l, t);
        var locals: Local[>..] = [];
        locals_at(
            l,
            t,
            last + 1,
            locals
        );
        var i = locals.len;
        while i > 0 {
            i--;
            let k = l.toks[locals[i].token];
            if k.start != start {
                put_item(
                    items,
                    text[k.start..k.end],
                    prefix,
                    C_VARIABLE,
                    "",
                    '0'
                );
            }
        }
        if source >= 0 {
            var own: u8[>..] = [];
            put_namespace(good(v), source, own);
            if own.len > 0 {
                put_declarations(
                    good(v),
                    items,
                    own,
                    prefix
                );
            }
            put_declarations(
                good(v),
                items,
                "",
                prefix
            );
            put_namespaces(good(v), items, prefix);
            if prefix.len > 0 {
                put_library(
                    v,
                    items,
                    text,
                    prefix
                );
            }
        }
        // Those of this file that the program last checked does not have.
        for d in t.decls {
            if d.parent < 0 && d.kind <= syn::D_GLOBAL {
                let k = l.toks[d.name];
                if k.start != start {
                    put_item(
                        items,
                        text[k.start..k.end],
                        prefix,
                        if d.kind == syn::D_FUNCTION { C_FUNCTION } else { C_STRUCT },
                        "",
                        '3'
                    );
                }
            }
        }
        put_keywords(items, prefix);
        for k in [
            "print",
            "format",
            "str",
            "assert",
            "abort"
        ] {
            put_item(
                items,
                k,
                prefix,
                C_FUNCTION,
                "builtin",
                '5'
            );
        }
    }
    // Told that some are missing, the client asks again as more is typed.
    out.append(if items.spans.len >= COMPLETION_LIMIT {
            "{\"isIncomplete\":true,\"items\":["
        } else {
            "{\"isIncomplete\":false,\"items\":["
        });
    out.append(items.out);
    out.append("]}");
}

// The type of a `name.field.field` that ends at `end`, by where the last good
// program declares the name, which holds unless its declaration is what was
// edited since. -1 where that does not say.
fn known_type(
    v: Server&,
    place: Place&,
    text: const u8[:],
    end: i64
) -> i64 {
    let source = program_source(v, place.document, false);
    if source < 0 { return -1; }
    let p = good(v);
    var l = syn::Lexed {};
    var t = syn::Tree {};
    syn::lex(text, l);
    syn::parse(text, l, t);
    var last = -1;
    for k, i in l.toks {
        if k.end == end && k.kind == syn::T_IDENT {
            last = i;
        }
    }
    if last < 0 { return -1; }
    var first = last;
    while first > 1 &&
        l.toks[first - 1].kind == syn::T_DOT &&
        l.toks[first - 2].kind == syn::T_IDENT {
        first -= 2;
    }
    let before = if first > 0 {
        l.toks[first - 1].kind as i64
    } else { syn::T_EOF };
    if before == syn::T_DOT || before == syn::T_COLONCOLON { return -1; }
    let name = text[l.toks[first].start..l.toks[first].end];
    var locals: Local[>..] = [];
    locals_at(
        l,
        t,
        first,
        locals
    );
    var declared = -1;
    while locals.len > 0 && declared < 0 {
        let k = l.toks[locals.pop().token];
        if text[k.start..k.end] == name {
            declared = k.start;
        }
    }
    if declared < 0 {
        for d in t.decls {
            if d.parent < 0 &&
                d.kind == syn::D_GLOBAL &&
                text[l.toks[d.name].start..l.toks[d.name].end] == name {
                declared = l.toks[d.name].start;
            }
        }
    }
    if declared < 0 { return -1; }
    let old = source_text(p, source);
    // The type may be the edit itself, so what follows the name must stand.
    var stop = declared;
    while stop < text.len &&
        text[stop] != ';' &&
        text[stop] != '{' &&
        text[stop] != ')' &&
        text[stop] != '\n' {
        stop++;
    }
    let from = carry_offset(text, old, declared);
    let to = carry_offset(text, old, stop);
    if from < 0 || to - from != stop - declared { return -1; }
    let token = token_at(p, source, from);
    if token < 0 || token_text(p, token) != name { return -1; }
    let node = token_nodes[token];
    if node < 0 { return -1; }
    var type_id = p.nodes[node].type_id as i64;
    for i in 0..(last - first) / 2 {
        while type_id >= 0 && p.types[type_id].kind == TY_REF {
            type_id = p.types[type_id].element;
        }
        if type_id < 0 || p.types[type_id].kind != TY_STRUCT { return -1; }
        let k = l.toks[first + 2 * i + 2];
        var m = p.types[type_id].first as i64;
        type_id = -1;
        while m >= 0 && type_id < 0 {
            if p.nodes[m].token >= 0 && token_text(p, p.nodes[m].token) == text[k.start..k.end] {
                type_id = p.nodes[m].type_id;
            }
            m = p.nodes[m].next;
        }
    }
    if type_id >= 0 &&
        (p.types[type_id].kind == TY_GENERIC ||
                p.types[type_id].kind == TY_FN) { return -1; }
    return type_id;
}

// The standard library's names that lack only an import, with it.
fn put_library(
    v: Server&,
    items: Items&,
    text: const u8[:],
    prefix: const u8[:]
) {
    read_library();
    let e = library_exports;
    var module = -1;
    var there = false;
    var edit: u8[>..] = [];
    for x in e.list {
        let name = e.text[x.name.start..x.name.end];
        if name.len < prefix.len || (name[0] | 0x20) != (prefix[0] | 0x20) { continue; }
        if x.module.start != module {
            module = x.module.start;
            there = has_module(
                v,
                standard_library,
                e.text[x.module.start..x.module.end]
            );
            var line: u8[>..] = [];
            let at = place_import(text, e.text[x.module.start..x.module.end], line);
            var c = LineCursor { text: text };
            edit.clear();
            edit.append("{\"range\":");
            put_range(
                edit,
                c,
                at,
                at
            );
            edit.append(",\"newText\":");
            put_string(edit, line);
            edit.push('}');
        }
        if there { continue; }
        var label: u8[>..] = [];
        format(label, e.text[x.space.start..x.space.end], name);
        put_item(
            items,
            label,
            prefix,
            if x.kind == syn::D_FUNCTION { C_FUNCTION } else if x.kind == syn::D_GLOBAL {
                C_CONSTANT
            } else { C_STRUCT },
            str("import ", e.text[x.module.start..x.module.end]),
            '7',
            edit
        );
    }
}

// Members of the value whose last token is value_start..value_end. The text
// does not parse with nothing after the dot, so the value's type comes from
// checking the text with the dot and what follows it left out.
fn complete_member(
    v: Server&,
    place: Place&,
    value_start: i64,
    value_end: i64,
    dot: i64,
    prefix: const u8[:],
    items: Items&
) {
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    let word = text[value_start..value_end];
    // A type or enum by name: its variants.
    if v.good_root >= 0 {
        for s in good(v).sources.len {
            each_declaration(good(v), s) { d =>
                let n = good(v).nodes[d];
                if n.kind == N_ENUM && n.token >= 0 && token_text(good(v), n.token) == word {
                    put_members(
                        good(v),
                        items,
                        d,
                        prefix
                    );
                }
            };
        }
        if items.spans.len > 0 { return; }
    }
    let known = known_type(
        v,
        place,
        text,
        value_end
    );
    if known >= 0 {
        put_value_members(
            good(v),
            items,
            known,
            prefix
        );
        return;
    }
    trial_path.clear();
    trial_path.append(document_path(place.document));
    let r = v.s.roots[v.s.of_document[place.document]];
    package_directory.clear();
    package_directory.append(bytes_at(v.s, r.package));
    var root: u8[>..] = [];
    root.append(bytes_at(v.s, r.path));
    // As it is; as a statement of its own; as a condition or loop header.
    for tail in [
        "",
        ";",
        ")",
        ");",
        " {}",
        "])",
        "];",
        ") {}"
    ] {
        trial_text.clear();
        trial_text.append(text[..dot]);
        trial_text.append(tail);
        trial_text.append(text[place.offset..]);
        var l = syn::Lexed {};
        var t = syn::Tree {};
        syn::lex(trial_text, l);
        syn::parse(trial_text, l, t);
        if l.diags.len > 0 { continue; }
        analyze_spare(v, root);
        let source = find_source(spare(v), trial_path);
        if source < 0 { continue; }
        let type_id = type_ending_at(spare(v), source, value_end);
        if type_id < 0 { continue; }
        // What describes a declaration looks its node up.
        index_nodes(spare(v));
        put_value_members(
            spare(v),
            items,
            type_id,
            prefix
        );
        if v.good_root >= 0 {
            index_nodes(good(v));
        }
        break;
    }
    trial_path.clear();
    trial_text.clear();
}

fn signature_help(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) {
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    var l = syn::Lexed {};
    syn::lex(text, l);
    var last = -1;
    for k, i in l.toks {
        if k.kind != syn::T_EOF && k.end <= place.offset {
            last = i;
        }
    }
    var name, argument = call_around(l, last);
    if name < 0 || program_source(v, place.document, false) < 0 {
        out.append("null");
        return;
    }
    let word = text[l.toks[name].start..l.toks[name].end];
    // value.f(a) passes the value first.
    let dotted = name > 0 && l.toks[name - 1].kind == syn::T_DOT;
    if dotted {
        argument++;
    }
    let p = good(v);
    var count = 0;
    var active = -1;
    var most = -1;
    out.append("{\"signatures\":[");
    for s in p.sources.len {
        each_declaration(p, s) { d =>
            let n = p.nodes[d];
            if n.kind == N_FUNCTION &&
                n.token >= 0 &&
                count < 50 &&
                token_text(p, n.token) == word {
                if count > 0 {
                    out.push(',');
                }
                let parameters = put_signature(p, n.token, out);
                // The first that has the argument.
                if active < 0 && parameters > argument {
                    active = count;
                }
                if parameters > most {
                    most = parameters;
                }
                count++;
            }
        };
    }
    if count == 0 {
        out.clear();
        out.append("null");
        return;
    }
    format(
        out,
        "],\"activeSignature\":",
        max(active, 0),
        ",\"activeParameter\":",
        argument,
        "}"
    );
}

// ---- Colours and hints ----

// The offsets of a question's range, or all of the document.
fn place_range(
    params: json::Node?,
    place: Place&,
    from: i64&,
    to: i64&
) {
    let text = document_text(place.document);
    let range = json::member(params, "range");
    from = 0;
    to = text.len;
    if range {
        let a = json::member(range, "start");
        let b = json::member(range, "end");
        from = offset_at(text, int_member(a, "line", 0), int_member(a, "character", 0));
        to = offset_at(text, int_member(b, "line", 0), int_member(b, "character", 0));
        if to < from {
            to = from;
        }
    }
}

fn colours(
    v: Server&,
    place: Place&,
    from: i64,
    to: i64,
    previous: const u8[:],
    whole: bool,
    out: u8[>..]&
) {
    let source = program_source(v, place.document, false);
    if v.s.roots[v.s.of_document[place.document]].stale {
        v.dim = true;
    }
    var found: i64[>..] = [];
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    colour_text(
        good(v),
        source,
        text,
        from,
        to,
        found
    );
    if whole {
        put_colours(
            document_path(place.document),
            found,
            previous,
            out
        );
        return;
    }
    out.append("{\"data\":");
    put_numbers(out, found);
    out.push('}');
}

fn hints(
    v: Server&,
    place: Place&,
    from: i64,
    to: i64,
    out: u8[>..]&
) {
    let source = program_source(v, place.document, false);
    if v.s.roots[v.s.of_document[place.document]].stale {
        v.dim = true;
    }
    if source < 0 {
        out.append("null");
        return;
    }
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    put_hints(
        good(v),
        source,
        text,
        from,
        to,
        out
    );
}

// Has the client ask again for what a program older than its text answered.
fn refresh(v: Server&) {
    if !v.dim || any_stale(v) { return; }
    v.dim = false;
    v.refreshes++;
    if v.can_recolour {
        send(
            str(
                "{\"jsonrpc\":\"2.0\",\"id\":\"colours-",
                v.refreshes,
                "\",\"method\":\"workspace/semanticTokens/refresh\"}"
            )
        );
    }
    if v.can_rehint {
        send(
            str(
                "{\"jsonrpc\":\"2.0\",\"id\":\"hints-",
                v.refreshes,
                "\",\"method\":\"workspace/inlayHint/refresh\"}"
            )
        );
    }
}

// ---- Types and calls ----

fn type_definition(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) {
    let token = place_token(v, place);
    let p = good(v);
    var type_id = if token >= 0 && token_nodes[token] >= 0 {
        p.nodes[token_nodes[token]].type_id as i64
    } else { -1 };
    while type_id >= 0 &&
        (p.types[type_id].kind == TY_REF ||
                p.types[type_id].kind == TY_ARRAY ||
                p.types[type_id].kind == TY_SLICE) {
        type_id = p.types[type_id].element;
    }
    if type_id < 0 || p.types[type_id].declaration < 0 {
        out.append("null");
        return;
    }
    let target = target_of(p, p.nodes[p.types[type_id].declaration].token);
    if target.token < 0 {
        out.append("null");
        return;
    }
    put_location(p, target, out);
}

fn put_program_function(
    p: const Program&,
    token: i64,
    out: u8[>..]&
) {
    let source = p.tokens[token].source;
    var text: u8[>..] = [];
    text.append(source_text(p, source));
    var l = syn::Lexed {};
    var functions: FunctionSpan[>..] = [];
    syn::lex(text, l);
    find_functions(l, functions);
    let at = function_around(
        l,
        functions,
        p.tokens[token].start - p.sources[source].text_start
    );
    var uri: u8[>..] = [];
    put_uri(uri, source_path(p, source));
    if at < 0 {
        out.append("null");
    } else {
        put_function(
            text,
            l,
            functions[at],
            uri,
            out
        );
    }
}

fn prepare_calls(
    v: Server&,
    place: Place&,
    out: u8[>..]&
) {
    let token = place_token(v, place);
    let p = good(v);
    let target = if token < 0 { NO_TARGET } else {
        resolve_loosely(p, token)
    };
    let node = declaring_node(p, target.token);
    if node < 0 || p.nodes[node].kind != N_FUNCTION {
        out.append("null");
        return;
    }
    out.push('[');
    put_program_function(p, target.token, out);
    out.push(']');
}

// Checks a program to answer from, though none of its files may be open. Then
// it is not told of edits, and what is wrong in it is not the client's to see.
fn visit_root(v: Server&, r: i64) {
    check_root(v, r);
    if !v.s.roots[r].used {
        drop_rows(v, r);
        v.s.roots[r].stale = true;
        v.s.roots[r].late = false;
    }
    publish(v);
}

// The function that a call hierarchy item is of, as a token of the good
// program. The item's file need not be open.
fn item_token(v: Server&, item: json::Node?) -> i64 {
    var path: u8[>..] = [];
    document_name(text_member(item, "uri"), path);
    if v.good_root >= 0 && v.s.roots[v.good_root].stale {
        visit_root(v, v.good_root);
    }
    if v.good_root < 0 || find_source(good(v), path) < 0 {
        // A caller found in another program.
        let count = v.s.roots.len;
        let r = root_for(v, path);
        if r >= count {
            v.s.roots[r].used = false;
        }
        visit_root(v, r);
        if v.good_root != r { return -1; }
    }
    let p = good(v);
    let source = find_source(p, path);
    if source < 0 { return -1; }
    let start = json::member(json::member(item, "selectionRange"), "start");
    let token = token_at(
        p,
        source,
        offset_at(
            source_text(p, source),
            int_member(start, "line", 0),
            int_member(start, "character", 0)
        )
    );
    return if token >= 0 {
        resolve_loosely(p, token).token
    } else { -1 };
}

fn incoming_calls(
    v: Server&,
    item: json::Node?,
    out: u8[>..]&
) {
    let token = item_token(v, item);
    var uses = Uses {};
    var library = false;
    if token < 0 || !find_uses(
        v,
        token,
        true,
        uses,
        library
    ) {
        out.append("null");
        return;
    }
    out.push('[');
    var first = true;
    for f in uses.files {
        var text: u8[>..] = [];
        var any = false;
        for u in uses.list {
            if u.path.start == f.start && u.sure && !u.declares {
                any = true;
                break;
            }
        }
        if !any { continue; }
        overlay_read(uses.text[f.start..f.end], text);
        var l = syn::Lexed {};
        var functions: FunctionSpan[>..] = [];
        syn::lex(text, l);
        find_functions(l, functions);
        var uri: u8[>..] = [];
        put_uri(uri, uses.text[f.start..f.end]);
        for d, i in functions {
            var count = 0;
            var c = LineCursor { text: text };
            for u in uses.list {
                if u.path.start != f.start ||
                    !u.sure ||
                    u.declares ||
                    function_around(l, functions, u.start) != i { continue; }
                if count == 0 {
                    if !first {
                        out.push(',');
                    }
                    first = false;
                    out.append("{\"from\":");
                    put_function(
                        text,
                        l,
                        d,
                        uri,
                        out
                    );
                    out.append(",\"fromRanges\":[");
                } else {
                    out.push(',');
                }
                count++;
                put_range(
                    out,
                    c,
                    u.start,
                    u.end
                );
            }
            if count > 0 {
                out.append("]}");
            }
        }
    }
    out.push(']');
}

fn outgoing_calls(
    v: Server&,
    item: json::Node?,
    out: u8[>..]&
) {
    let token = item_token(v, item);
    if token < 0 {
        out.append("null");
        return;
    }
    let p = good(v);
    let source = p.tokens[token].source;
    let base = p.sources[source].text_start;
    var text: u8[>..] = [];
    text.append(source_text(p, source));
    var l = syn::Lexed {};
    var functions: FunctionSpan[>..] = [];
    syn::lex(text, l);
    find_functions(l, functions);
    let at = function_around(l, functions, p.tokens[token].start - base);
    if at < 0 {
        out.append("null");
        return;
    }
    let from = l.toks[functions[at].first].start + base;
    let to = l.toks[functions[at].last].end + base;
    var calls: Target[>..] = []; // The use's token, as `source`, and what it calls.
    for k in p.sources[source].token_start..p.sources[source].token_end {
        if p.tokens[k].start < from ||
            p.tokens[k].end > to ||
            p.tokens[k].kind != T_IDENT ||
            k == token { continue; }
        let target = resolve_token(p, k);
        let node = declaring_node(p, target.token);
        if node >= 0 &&
            p.nodes[node].kind == N_FUNCTION &&
            target.token != k &&
            function_around(l, functions, p.tokens[k].start - base) == at {
            calls.push(Target {
                source: k,
                token: target.token
            });
        }
    }
    out.push('[');
    var first = true;
    for i in calls.len {
        var again = false;
        for x in calls[..i] {
            if x.token == calls[i].token {
                again = true;
                break;
            }
        }
        if again { continue; }
        if !first {
            out.push(',');
        }
        first = false;
        out.append("{\"to\":");
        put_program_function(p, calls[i].token, out);
        out.append(",\"fromRanges\":[");
        var c = LineCursor { text: text };
        var some = false;
        for x in calls {
            if x.token != calls[i].token { continue; }
            if some {
                out.push(',');
            }
            some = true;
            put_range(
                out,
                c,
                p.tokens[x.source].start - base,
                p.tokens[x.source].end - base
            );
        }
        out.append("]}");
    }
    out.push(']');
}

// ---- Quick fixes ----

fn put_action(
    place: Place&,
    text: const u8[:],
    kind: const u8[:],
    f: Fix&,
    diagnostic: const u8[:],
    preferred: bool,
    out: u8[>..]&
) {
    if out.len > 1 {
        out.push(',');
    }
    out.append("{\"title\":");
    put_string(out, f.title);
    format(
        out,
        ",\"kind\":\"",
        kind,
        "\""
    );
    if diagnostic.len > 0 {
        format(
            out,
            ",\"diagnostics\":[",
            diagnostic,
            "]"
        );
    }
    if preferred {
        out.append(",\"isPreferred\":true");
    }
    out.append(",\"edit\":{\"changes\":{");
    put_uri(out, document_path(place.document));
    out.append(":[");
    var c = LineCursor { text: text };
    for e, i in f.edits {
        if i > 0 {
            out.push(',');
        }
        out.append("{\"range\":");
        put_range(
            out,
            c,
            e.start,
            e.end
        );
        out.append(",\"newText\":");
        put_string(out, f.text[e.text.start..e.text.end]);
        out.push('}');
    }
    out.append("]}}}");
}

// Whether a client that asks for the kinds `only` wants `kind`.
fn wants(only: json::Node?, kind: const u8[:]) -> bool {
    if !only { return true; }
    var found = false;
    json::each(only) { o =>
        let k, _ = json::as_string(o);
        if k.len == 0 || k == kind || (starts_with(kind, k) && kind[k.len] == '.') {
            found = true;
        }
    };
    return found;
}

fn code_actions(
    v: Server&,
    place: Place&,
    from: i64,
    to: i64,
    only: json::Node?,
    out: u8[>..]&
) {
    let source = program_source(v, place.document, true);
    if source < 0 {
        out.append("null");
        return;
    }
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    // The program is the document's unless its root did not parse.
    if source_text(good(v), source) != text {
        out.append("[]");
        return;
    }
    let root = v.s.of_document[place.document];
    var l = syn::Lexed {};
    syn::lex(text, l);
    var f = Fix {};
    var casts: i64[>..] = [];
    var here = false;
    let quick = wants(only, "quickfix");
    out.push('[');
    for i in v.s.rows.len {
        let r = v.s.rows[i];
        if r.root != root || r.json.end == r.json.start || bytes_at(v.s, r.path) != document_path(
            place.document
        ) { continue; }
        var message: u8[>..] = [];
        var json: u8[>..] = [];
        message.append(bytes_at(v.s, r.message));
        json.append(bytes_at(v.s, r.json));
        if is_redundant_cast(message) {
            casts.push(r.start);
        }
        if !quick || r.start > to || r.end < from { continue; }
        if is_redundant_cast(message) {
            here = true;
        }
        let lacks = lacks_name(message);
        if lacks {
            suggest_names(
                v,
                place,
                text,
                l,
                r.start,
                json,
                f,
                out
            );
        }
        if suggest_fix(
            good(v),
            source,
            text,
            l,
            r.start,
            r.end,
            message,
            f
        ) {
            put_action(
                place,
                text,
                "quickfix",
                f,
                json,
                !lacks,
                out
            );
        }
    }
    sort(casts) { a, b =>
        a < b
    };
    // The kind that editors run on saving is given only if asked for.
    let all = only != null && wants(only, "source.fixAll.goose");
    if (casts.len > 1 &&
            quick &&
            here) ||
        all {
        if drop_casts(
            text,
            l,
            casts,
            f
        ) > 0 {
            f.title.append("Remove the redundant casts in this file");
            put_action(
                place,
                text,
                if all {
                    "source.fixAll.goose"
                } else { "quickfix" },
                f,
                "",
                false,
                out
            );
        }
    }
    out.push(']');
}

// Offers what declares the name at `start`: with its namespace, if it is in
// the program, or with an import.
fn suggest_names(
    v: Server&,
    place: Place&,
    text: const u8[:],
    l: const syn::Lexed&,
    start: i64,
    json: const u8[:],
    f: Fix&,
    out: u8[>..]&
) {
    let at = token_from(l, start);
    if l.toks[at].kind != syn::T_IDENT { return; }
    let word = text[l.toks[at].start..l.toks[at].end];
    var first = at;
    while first > 1 &&
        l.toks[first - 1].kind == syn::T_COLONCOLON &&
        l.toks[first - 2].kind == syn::T_IDENT {
        first -= 2;
    }
    let space = text[l.toks[first].start..l.toks[at].start];
    let method = first > 0 && l.toks[first - 1].kind == syn::T_DOT;
    let p = good(v);
    if space.len == 0 && !method {
        for s in p.sources.len {
            var own: u8[>..] = [];
            put_namespace(p, s, own);
            if own.len == 0 { continue; }
            var found = false;
            each_declaration(p, s) { d =>
                if p.nodes[d].token >= 0 &&
                    declaration_kind(p.nodes[d]) != 0 &&
                    token_text(p, p.nodes[d].token) == word {
                    found = true;
                }
            };
            if !found { continue; }
            clear_fix(f);
            format(
                f.title,
                "Change to `",
                own,
                word,
                "`"
            );
            add_edit(
                f,
                l.toks[at].start,
                l.toks[at].start,
                own
            );
            put_action(
                place,
                text,
                "quickfix",
                f,
                json,
                false,
                out
            );
        }
    }
    read_library();
    var package: u8[>..] = [];
    package.append(bytes_at(v.s, v.s.roots[v.s.of_document[place.document]].package));
    var others = Exports {};
    find_exports(package, word, others);
    offer_imports(
        v,
        place,
        text,
        library_exports,
        standard_library,
        word,
        space,
        method,
        l.toks[at].start,
        json,
        f,
        out
    );
    offer_imports(
        v,
        place,
        text,
        others,
        package,
        word,
        space,
        method,
        l.toks[at].start,
        json,
        f,
        out
    );
}

fn offer_imports(
    v: Server&,
    place: Place&,
    text: const u8[:],
    e: const Exports&,
    dir: const u8[:],
    word: const u8[:],
    space: const u8[:],
    method: bool,
    start: i64,
    json: const u8[:],
    f: Fix&,
    out: u8[>..]&
) {
    var last = -1;
    for x in e.list {
        if e.text[x.name.start..x.name.end] != word || x.module.start == last {
            continue;
        }
        let own = e.text[x.space.start..x.space.end];
        if space.len > 0 && space != own { continue; }
        if method && x.kind != syn::D_FUNCTION { continue; }
        let module = e.text[x.module.start..x.module.end];
        if has_module(v, dir, module) { continue; }
        last = x.module.start;
        clear_fix(f);
        format(f.title, "Import ", module);
        var line: u8[>..] = [];
        let at = place_import(text, module, line);
        add_edit(
            f,
            at,
            at,
            line
        );
        if space.len == 0 && !method && own.len > 0 {
            add_edit(
                f,
                start,
                start,
                own
            );
        }
        put_action(
            place,
            text,
            "quickfix",
            f,
            json,
            false,
            out
        );
    }
}

// Whether the good program has the module already.
fn has_module(
    v: Server&,
    dir: const u8[:],
    module: const u8[:]
) -> bool {
    var path: u8[>..] = [];
    path.append(dir);
    path.push('/');
    for c in module {
        path.push(if c == '.' { '/' } else { c });
    }
    path.append(".goose");
    return find_source(good(v), path) >= 0;
}

// ---- The conversation ----

const CAPABILITIES: const u8[:] = """
    "textDocumentSync":{"openClose":true,"change":2,"save":{"includeText":false}},
    "hoverProvider":true,"definitionProvider":true,"referencesProvider":true,"documentHighlightProvider":true,
    "renameProvider":{"prepareProvider":true},"documentSymbolProvider":true,"workspaceSymbolProvider":true,
    "foldingRangeProvider":true,"documentFormattingProvider":true,"documentRangeFormattingProvider":true,
    "typeDefinitionProvider":true,"callHierarchyProvider":true,"inlayHintProvider":true,
    "codeActionProvider":{"codeActionKinds":["quickfix","source.fixAll.goose"]},
    "completionProvider":{"triggerCharacters":[".",":"]},"signatureHelpProvider":{"triggerCharacters":["(",","]}
    """;

fn add_folder(uri: const u8[:]) {
    var path: u8[>..] = [];
    if !uri_path(uri, path) { return; }
    while path.len > 1 && path[path.len - 1] == '/' {
        path.pop();
    }
    add_path(workspace_folders, path, "");
}

fn initialize(
    v: Server&,
    id: json::Node?,
    params: json::Node?
) {
    let capabilities = json::member(params, "capabilities");
    let encodings = json::member(
        json::member(capabilities, "general"),
        "positionEncodings"
    );
    if encodings {
        json::each(encodings) { e =>
            let name, _ = json::as_string(e);
            if name == "utf-8" {
                utf8_columns = true;
            }
        };
    }
    let workspace = json::member(capabilities, "workspace");
    v.can_ask = bool_member(workspace, "configuration");
    v.can_recolour = bool_member(
        json::member(workspace, "semanticTokens"),
        "refreshSupport"
    );
    v.can_rehint = bool_member(json::member(workspace, "inlayHint"), "refreshSupport");
    let folders = json::member(params, "workspaceFolders");
    if folders {
        json::each(folders) { f =>
            add_folder(text_member(f, "uri"));
        };
    }
    if workspace_folders.spans.len == 0 {
        add_folder(text_member(params, "rootUri"));
    }
    let entries = json::member(
        json::member(params, "initializationOptions"),
        "entryFiles"
    );
    if entries {
        json::each(entries) { e =>
            let name, ok = json::as_string(e);
            if ok && name.len > 0 {
                var joined: u8[>..] = [];
                if name[0] != '/' && workspace_folders.spans.len > 0 {
                    let f = workspace_folders.spans[0];
                    joined.append(workspace_folders.text[f.start..f.end]);
                    joined.push('/');
                }
                joined.append(name);
                var plain: u8[>..] = [];
                add_parts(joined, plain);
                add_path(entry_files, plain, "");
            }
        };
    }
    var out: u8[>..] = [];
    out.append("{\"capabilities\":{\"positionEncoding\":");
    out.append(if utf8_columns { "\"utf-8\"," } else { "\"utf-16\"," });
    out.append(CAPABILITIES);
    out.append(
        ",\"semanticTokensProvider\":{\"full\":{\"delta\":true},\"range\":true,\"legend\":"
    );
    out.append(COLOUR_LEGEND);
    out.append("}},\"serverInfo\":{\"name\":\"goose-tools\",\"version\":\"");
    out.append(VERSION);
    out.append("\"}}");
    answer(id, out);
    v.ready = true;
}

fn change_document(params: json::Node?, path: const u8[:]) {
    let at = find_document(path);
    if at < 0 { return; }
    var text: u8[>..] = [];
    text.append(document_text(at));
    let changes = json::member(params, "contentChanges");
    if changes {
        json::each(changes) { c =>
            let range = json::member(c, "range");
            let new = text_member(c, "text");
            var next: u8[>..] = [];
            if range {
                let a = json::member(range, "start");
                let b = json::member(range, "end");
                let from = offset_at(
                    text,
                    int_member(a, "line", 0),
                    int_member(a, "character", 0)
                );
                let to = max(
                    from,
                    offset_at(
                        text,
                        int_member(b, "line", 0),
                        int_member(b, "character", 0)
                    )
                );
                next.append(text[..from]);
                next.append(new);
                next.append(text[to..]);
            } else {
                next.append(new);
            }
            text.clear();
            text.append(next);
        };
    }
    set_document(
        path,
        "",
        text,
        int_member(json::member(params, "textDocument"), "version", 0)
    );
}

fn notify(
    v: Server&,
    method: const u8[:],
    params: json::Node?
) {
    let item = json::member(params, "textDocument");
    var path: u8[>..] = [];
    document_name(text_member(item, "uri"), path);
    if method == "textDocument/didOpen" {
        var disk: u8[>..] = [];
        overlay_read(path, disk);
        if disk != text_member(item, "text") {
            v.s.trials.clear();
        }
        set_document(
            path,
            text_member(item, "uri"),
            text_member(item, "text"),
            int_member(item, "version", 0)
        );
        place_documents(v);
        mark_stale(v, path);
        check_later(v);
    } else if method == "textDocument/didChange" {
        v.s.trials.clear();
        change_document(params, path);
        mark_stale(v, path);
        check_later(v);
    } else if method == "textDocument/didSave" {
        place_documents(v);
        check_later(v);
    } else if method == "textDocument/didClose" {
        // What others import is the disk's text again.
        mark_stale(v, path);
        v.s.trials.clear();
        close_document(path);
        place_documents(v);
        check_stale(v);
        publish(v);
    } else if method == "workspace/didChangeWatchedFiles" {
        v.s.trials.clear();
        place_documents(v);
        mark_stale(v, "");
        check_later(v);
    }
}

fn request(
    v: Server&,
    id: json::Node?,
    method: const u8[:],
    params: json::Node?
) {
    var out: u8[>..] = [];
    var place = Place {
        document: -1,
        offset: 0
    };
    if method == "shutdown" {
        v.done = true;
        answer(id, "null");
        return;
    }
    if method == "workspace/symbol" {
        check_stale(v);
        workspace_symbols(v, text_member(params, "query"), out);
        answer(id, out);
        return;
    }
    if starts_with(method, "callHierarchy/") {
        let item = json::member(params, "item");
        if method == "callHierarchy/incomingCalls" {
            incoming_calls(v, item, out);
        }
        else if method == "callHierarchy/outgoingCalls" {
            outgoing_calls(v, item, out);
        }
        else {
            refuse(id, E_METHOD, str("unknown method ", method));
            return;
        }
        answer(id, out);
        return;
    }
    if !starts_with(method, "textDocument/") {
        refuse(id, E_METHOD, str("unknown method ", method));
        return;
    }
    let known = find_place(params, place);
    let what = method[13..];
    let range = json::member(params, "range");
    for name in [
        "hover",
        "definition",
        "references",
        "documentHighlight",
        "rename",
        "prepareRename",
        "documentSymbol",
        "foldingRange",
        "formatting",
        "rangeFormatting",
        "completion",
        "signatureHelp",
        "typeDefinition",
        "prepareCallHierarchy",
        "codeAction",
        "inlayHint",
        "semanticTokens/full",
        "semanticTokens/full/delta",
        "semanticTokens/range"
    ] {
        if name == what && !known {
            refuse(id, E_PARAMS, "the document is not open");
            return;
        }
    }
    if what == "hover" {
        hover(v, place, out);
    }
    else if what == "definition" {
        definition(v, place, out);
    }
    else if what == "references" {
        references(
            v,
            place,
            bool_member(json::member(params, "context"), "includeDeclaration"),
            out
        );
    }
    else if what == "documentHighlight" {
        highlights(v, place, out);
    }
    else if what == "rename" {
        rename(
            v,
            id,
            place,
            text_member(params, "newName")
        );
        return;
    }
    else if what == "prepareRename" {
        prepare_rename(v, place, out);
    }
    else if what == "documentSymbol" {
        document_symbols(place, out);
    }
    else if what == "foldingRange" {
        folding(place, out);
    }
    else if what == "completion" {
        completion(v, place, out);
    }
    else if what == "signatureHelp" {
        signature_help(v, place, out);
    }
    else if what == "typeDefinition" {
        type_definition(v, place, out);
    }
    else if what == "prepareCallHierarchy" {
        prepare_calls(v, place, out);
    }
    else if what == "codeAction" || what == "inlayHint" || starts_with(
        what,
        "semanticTokens/"
    ) {
        var from = 0;
        var to = 0;
        if known {
            place_range(
                params,
                place,
                from,
                to
            );
        }
        if what == "codeAction" {
            code_actions(
                v,
                place,
                from,
                to,
                json::member(json::member(params, "context"), "only"),
                out
            );
        }
        else if what == "inlayHint" {
            hints(
                v,
                place,
                from,
                to,
                out
            );
        }
        else if what == "semanticTokens/full" {
            colours(
                v,
                place,
                from,
                to,
                "",
                true,
                out
            );
        }
        else if what == "semanticTokens/full/delta" {
            colours(
                v,
                place,
                from,
                to,
                text_member(params, "previousResultId"),
                true,
                out
            );
        }
        else if what == "semanticTokens/range" {
            colours(
                v,
                place,
                from,
                to,
                "",
                false,
                out
            );
        }
        else {
            refuse(id, E_METHOD, str("unknown method ", method));
            return;
        }
    }
    else if what == "formatting" || what == "rangeFormatting" {
        var from = 0;
        var to = 1 << 40;
        if what == "rangeFormatting" {
            from = int_member(json::member(range, "start"), "line", 0);
            let end = json::member(range, "end");
            to = int_member(end, "line", 0);
            if to > from && int_member(end, "character", 0) == 0 {
                to--;
            }
        }
        if !formatting(
            place,
            from,
            to,
            out
        ) {
            refuse(
                id,
                E_FAILED,
                if out.len > 0 { out[..] } else {
                    "the file does not parse, so it cannot be formatted"
                }
            );
            return;
        }
    } else {
        refuse(id, E_METHOD, str("unknown method ", method));
        return;
    }
    answer(id, out);
}

fn serve(v: Server&) -> i64 {
    var body: u8[>..] = [];
    while read_message(body) {
        forget_imports();
        var nodes: json::Node[>..] = [];
        var decoded: u8[>..] = [];
        let message, why = json::parse(body, nodes, decoded);
        if why.len > 0 {
            refuse(null, E_PARSE, why);
            continue;
        }
        let method, has_method = json::as_string(json::member(message, "method"));
        let id = json::member(message, "id");
        let params = json::member(message, "params");
        if !has_method {
            // An answer, to the one kind of question there is.
            let which, _ = json::as_string(id);
            if v.waiting && !v.done && which == str("edits-", v.asked) {
                v.waiting = false;
                check_in_quiet(v);
            }
            continue;
        }
        if method == "exit" {
            return if v.done { 0 } else { 1 };
        }
        if !id {
            if v.ready && !v.done {
                notify(v, method, params);
                catch_up(v);
            }
            continue;
        }
        if method == "initialize" && !v.ready {
            initialize(v, id, params);
        }
        else if !v.ready {
            refuse(id, E_NOT_READY, "not initialized");
        }
        else if v.done {
            refuse(id, E_REQUEST, "the server is shutting down");
        }
        else if method == "initialize" {
            refuse(id, E_REQUEST, "initialized already");
        }
        else {
            request(
                v,
                id,
                method,
                params
            );
            catch_up(v);
        }
    }
    return if v.done { 0 } else { 1 };
}
