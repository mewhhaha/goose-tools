// The language server: messages in, answers and diagnostics out.
import std;
import os;
import json;
import paths;
import fmt;
import version;
import syntax.format;
import lsp.analysis;
import lsp.complete;
import lsp.describe;
import lsp.documents;
import lsp.lookup;
import lsp.roots;
import lsp.text;

const LSP_USAGE: const u8[:] = """
    usage: goose-tools lsp [--stdio] [--stdlib dir]

    Runs a language server on standard input and output, for an editor to
    start.

      --stdlib dir   The standard library to check programs with.

    """;

const E_PARSE:     i64 = -32700;
const E_REQUEST:   i64 = -32600;
const E_METHOD:    i64 = -32601;
const E_PARAMS:    i64 = -32602;
const E_NOT_READY: i64 = -32002;
const E_FAILED:    i64 = -32803;

// A program that open files are checked in.
struct Root { path: PathSpan, package: PathSpan, stale: bool, used: bool }
// A file some root's program has, and one diagnostic in it if json is not empty.
struct Row { root: i64, path: PathSpan, json: PathSpan }

root struct State {
    bytes: u8[>..]   = [],
    roots: Root[>..] = [],
    rows:  Row[>..]  = [],
    // The root each document is checked in, beside `documents`.
    of_document: i64[>..]      = [],
    published:   PathSpan[>..] = [],    // Files whose diagnostics are not empty.
}

struct Server {
    s: State&,
    // The last program that parsed, and one to check the next in: `good` and
    // `spare` say which is which.
    a:         Program&,
    b:         Program&,
    good_is_b: bool = false,
    good_root: i64  = -1,
    can_ask:   bool = false,        // The client answers workspace/configuration.
    asked:     i64  = 0,            // The last such question, and
    waiting:   bool = false,        // whether its answer is still to come.
    ready:     bool = false,
    done:      bool = false,
}

fn good(v: Server&) -> Program& { return if v.good_is_b { v.b } else { v.a }; }
fn spare(v: Server&) -> Program& { return if v.good_is_b { v.a } else { v.b }; }

fn analyze_spare(v: Server&, root: const u8[:]) -> bool {
    if v.good_is_b { return analyze(v.a, root); }
    return analyze(v.b, root);
}

fn keep(s: State&, bytes: const u8[:]) -> PathSpan {
    let start = s.bytes.len;
    s.bytes.append(bytes);
    return PathSpan { start: start, end: s.bytes.len };
}
fn bytes_at(s: const State&, at: PathSpan) -> const u8[:] { return s.bytes[at.start..at.end]; }

// ---- Messages ----

fn read_message(body: u8[>..]&) -> bool {
    body.clear();
    var length = -1;
    var line: u8[>..] = [];
    loop {
        line.clear();
        if !read_line(line) { return false; }
        if line.len == 0 { if length >= 0 { break; } continue; }
        let name = "content-length:";
        var same = line.len > name.len;
        for c, i in name { if same && (line[i] | 0x20) != (c | 0x20) { same = false; } }
        if !same { continue; }
        length = 0;
        for c in line[name.len..] {
            if c >= '0' && c <= '9' && length < 1000000000 { length = length * 10 + (c - '0'); }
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
    if is_text { put_string(out, text); return; }
    let number, is_number = json::as_i64(id);
    if is_number { format(out, number); } else { out.append("null"); }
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
fn refuse(id: json::Node?, code: i64, why: const u8[:]) {
    var out: u8[>..] = [];
    out.append("{\"jsonrpc\":\"2.0\",\"id\":");
    put_id(out, id);
    format(out, ",\"error\":{\"code\":", code, ",\"message\":");
    put_string(out, why);
    out.append("}}");
    send(out);
}

fn text_member(n: json::Node?, key: const u8[:]) -> const u8[:] {
    let text, _ = json::as_string(json::member(n, key));
    return text;
}
fn int_member(n: json::Node?, key: const u8[:], other: i64) -> i64 {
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
    if !uri_path(uri, out) { out.clear(); out.append(uri); }
}
fn put_uri(out: u8[>..]&, path: const u8[:]) {
    var uri: u8[>..] = [];
    if path.len > 0 && path[0] == '/' { path_uri(path, uri); } else { uri.append(path); }
    let at = find_document(path);
    if at >= 0 { uri.clear(); uri.append(document_uri(at)); }
    put_string(out, uri);
}

fn root_for(v: Server&, path: const u8[:]) -> i64 {
    var root:    u8[>..] = [];
    var package: u8[>..] = [];
    find_root(path, root, package);
    for r, i in v.s.roots {
        if bytes_at(v.s, r.path) == root && bytes_at(v.s, r.package) == package { return i; }
    }
    let a = keep(v.s, root);
    let b = keep(v.s, package);
    v.s.roots.push(Root { path: a, package: b, stale: true, used: true });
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
        for r in v.s.of_document { if r == i { used = true; } }
        if !used && v.s.roots[i].used { drop_rows(v, i); }
        if used && !v.s.roots[i].used { v.s.roots[i].stale = true; }
        v.s.roots[i].used = used;
    }
}

fn drop_rows(v: Server&, root: i64) {
    var kept: Row[>..] = [];
    for r in v.s.rows { if r.root != root { kept.push(r); } }
    v.s.rows.clear();
    v.s.rows.append(kept);
}

// Marks the programs that have `path`, or all of them where it is empty.
fn mark_stale(v: Server&, path: const u8[:]) {
    if path.len == 0 { for i in v.s.roots.len { v.s.roots[i].stale = true; } return; }
    for r in v.s.rows { if bytes_at(v.s, r.path) == path { v.s.roots[r.root].stale = true; } }
    let at = find_document(path);
    if at >= 0 && at < v.s.of_document.len { v.s.roots[v.s.of_document[at]].stale = true; }
}

fn put_diagnostic(p: const Program&, d: const Diagnostic&, warning: bool, out: u8[>..]&) {
    let text = source_text(p, d.source);
    let base = p.sources[d.source].text_start;
    var start = d.start - base;
    var end = d.end - base;
    if start < 0 || start > text.len { start = 0; end = 0; }
    if end <= start && start < text.len && text[start] != '\n' { end = start + char_bytes(text[start]); }
    var c = LineCursor { text: text };
    out.append("{\"range\":");
    put_range(out, c, start, end);
    out.append(if warning { ",\"severity\":2" } else { ",\"severity\":1" });
    out.append(",\"source\":\"goose\",\"message\":");
    put_string(out, p.messages[d.message_start..d.message_start + d.message_len]);
    out.push('}');
}

fn add_diagnostic(s: State&, p: const Program&, r: i64, path: PathSpan, d: const Diagnostic&, warning: bool) {
    var out: u8[>..] = [];
    put_diagnostic(p, d, warning, out);
    let json = keep(s, out);
    s.rows.push(Row { root: r, path: path, json: json });
}

// Checks root `r` and keeps what it found. The program becomes the one that
// questions are answered from if it parsed.
fn check_root(v: Server&, r: i64) {
    let root = v.s.roots[r];
    v.s.roots[r].stale = false;
    package_directory.clear();
    package_directory.append(bytes_at(v.s, root.package));
    var path: u8[>..] = [];
    path.append(bytes_at(v.s, root.path));
    let parsed = analyze_spare(v, path);
    let p = spare(v);
    drop_rows(v, r);
    for i in p.sources.len {
        if p.sources[i].library { continue; }
        let name = keep(v.s, source_path(p, i));
        v.s.rows.push(Row { root: r, path: name, json: PathSpan { start: 0, end: 0 } });
        for d in p.diagnostics { if d.source == i { add_diagnostic(v.s, p, r, name, d, false); } }
        for d in p.warnings { if d.source == i { add_diagnostic(v.s, p, r, name, d, true); } }
    }
    if parsed {
        v.good_is_b = !v.good_is_b;
        v.good_root = r;
        index_nodes(good(v));
    }
}

// Sends every file's diagnostics that a client may not have. An open file's
// come from its own program; another's from any program that has it.
fn publish(v: Server&) {
    var files: PathSpan[>..] = [];
    for r in v.s.rows { add_file(v.s, files, r.path); }
    for f in v.s.published { add_file(v.s, files, f); }
    var now: PathSpan[>..] = [];
    for f in files {
        let path = bytes_at(v.s, f);
        let open = find_document(path);
        var out: u8[>..] = [];
        out.append("{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":");
        put_uri(out, path);
        if open >= 0 { format(out, ",\"version\":", documents[open].version); }
        out.append(",\"diagnostics\":[");
        var sent: PathSpan[>..] = [];
        for r in v.s.rows {
            if r.json.end == r.json.start || bytes_at(v.s, r.path) != path { continue; }
            if open >= 0 && v.s.of_document[open] != r.root { continue; }
            var again = false;
            for x in sent { if bytes_at(v.s, x) == bytes_at(v.s, r.json) { again = true; } }
            if again { continue; }
            if sent.len > 0 { out.push(','); }
            sent.push(r.json);
            out.append(bytes_at(v.s, r.json));
        }
        out.append("]}}");
        var known = false;
        for x in v.s.published { if bytes_at(v.s, x) == path { known = true; } }
        if sent.len > 0 { now.push(f); }
        if sent.len > 0 || known || open >= 0 { send(out); }
    }
    v.s.published.clear();
    v.s.published.append(now);
    pack_state(v.s);
}
fn add_file(s: const State&, files: PathSpan[>..]&, f: PathSpan) {
    for x in files { if bytes_at(s, x) == bytes_at(s, f) { return; } }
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
    }
    for i in s.published.len { s.published[i] = move_bytes(s, kept, s.published[i]); }
    s.bytes.clear();
    s.bytes.append(kept);
}
fn move_bytes(s: const State&, to: u8[>..]&, at: PathSpan) -> PathSpan {
    let start = to.len;
    to.append(s.bytes[at.start..at.end]);
    return PathSpan { start: start, end: to.len };
}

fn check_stale(v: Server&) {
    var any = false;
    for i in v.s.roots.len {
        if v.s.roots[i].stale && v.s.roots[i].used { check_root(v, i); any = true; }
    }
    if any { publish(v); }
}

// After an edit. The client answers in order, so when its answer to a
// question comes, every edit it made before has been read: checking then,
// not at once, checks the last of a run of quick edits only.
fn check_later(v: Server&) {
    if !v.can_ask { check_stale(v); return; }
    if v.waiting { return; }
    v.waiting = true;
    v.asked++;
    send(str("{\"jsonrpc\":\"2.0\",\"id\":\"edits-", v.asked,
             "\",\"method\":\"workspace/configuration\",\"params\":{\"items\":[{\"section\":\"goose\"}]}}"));
}

// ---- Places ----

// A question's document and byte offset in its text. False if it is not open.
struct Place { document: i64, offset: i64 }
fn find_place(params: json::Node?, place: Place&) -> bool {
    var path: u8[>..] = [];
    document_name(text_member(json::member(params, "textDocument"), "uri"), path);
    place.document = find_document(path);
    if place.document < 0 { return false; }
    let position = json::member(params, "position");
    place.offset = offset_at(document_text(place.document), int_member(position, "line", 0), int_member(position, "character", 0));
    return true;
}

// The document's source in the good program, checked again if it is stale.
fn program_source(v: Server&, document: i64) -> i64 {
    let r = v.s.of_document[document];
    if v.s.roots[r].stale || v.good_root != r {
        check_root(v, r);
        publish(v);
    }
    if v.good_root != r { return -1; }
    return find_source(good(v), document_path(document));
}

// The name at a place, as a token of the good program.
fn place_token(v: Server&, place: Place&) -> i64 {
    let source = program_source(v, place.document);
    if source < 0 { return -1; }
    let at = carry_offset(document_text(place.document), source_text(good(v), source), place.offset);
    if at < 0 { return -1; }
    return token_at(good(v), source, at);
}

fn put_location(p: const Program&, target: Target, out: u8[>..]&) {
    out.append("{\"uri\":");
    put_uri(out, source_path(p, target.source));
    out.append(",\"range\":");
    put_token_range(p, target.token, out);
    out.push('}');
}

// A token's range in its file as the editor has it now.
fn put_token_range(p: const Program&, token: i64, out: u8[>..]&) {
    let t: const Token& = p.tokens[token];
    let base = p.sources[t.source].text_start;
    let old = source_text(p, t.source);
    var start: i64 = t.start - base;
    var end:   i64 = t.end - base;
    let open = find_document(source_path(p, t.source));
    let now = if open >= 0 { document_text(open) } else { old };
    if open >= 0 {
        start = max(0, carry_offset(old, now, start));
        end = max(start, carry_offset(old, now, end));
    }
    var c = LineCursor { text: now };
    put_range(out, c, start, end);
}

// ---- Questions ----

fn hover(v: Server&, place: Place&, out: u8[>..]&) {
    let token = place_token(v, place);
    if token < 0 { out.append("null"); return; }
    let p = good(v);
    let target = resolve_loosely(p, token);
    var body: u8[>..] = [];
    var docs: u8[>..] = [];
    if target.token >= 0 {
        let node = token_nodes[token];
        let own = node >= 0 && (p.nodes[node].kind == N_NAME || p.nodes[node].kind == N_MEMBER);
        describe(p, target.token, if own { p.nodes[node].type_id as i64 } else { -1 }, body);
        put_docs(p, target.token, docs);
    } else {
        let node = token_nodes[token];
        if node < 0 { out.append("null"); return; }
        let n = p.nodes[node];
        if is_builtin(p, n) {
            format(body, "builtin ", token_text(p, token));
        } else if n.type_id >= 0 && n.kind != N_CALL {
            format(body, token_text(p, token), ": ");
            put_type(p, n.type_id, body);
        }
    }
    if body.len == 0 { out.append("null"); return; }
    var text: u8[>..] = [];
    format(text, "```goose\n", body[..], "\n```\n");
    if docs.len > 0 { format(text, "\n", docs[..]); }
    out.append("{\"contents\":{\"kind\":\"markdown\",\"value\":");
    put_string(out, text);
    out.append("},\"range\":");
    put_token_range(p, token, out);
    out.push('}');
}

// The file an import at the place names, if it is on one.
fn import_target(v: Server&, place: Place&, out: u8[>..]&) -> bool {
    let text = document_text(place.document);
    var l = syn::Lexed {};
    syn::lex(text, l);
    for t, i in l.toks {
        if t.kind != syn::T_IMPORT || t.start > place.offset { continue; }
        var at = i + 1;
        while l.toks[at].kind == syn::T_DOT || l.toks[at].kind == syn::T_IDENT { at++; }
        if l.toks[at].kind != syn::T_SEMI || l.toks[at].start < place.offset { continue; }
        var first = i + 1;
        let relative = l.toks[first].kind == syn::T_DOT;
        if relative { first++; }
        for pass in 2 {
            out.clear();
            if relative { out.append(directory_of(document_path(place.document))); }
            else if pass == 0 { out.append(bytes_at(v.s, v.s.roots[v.s.of_document[place.document]].package)); }
            else { out.append(standard_library); }
            for k in first..at {
                if l.toks[k].kind == syn::T_IDENT { out.push('/'); out.append(text[l.toks[k].start..l.toks[k].end]); }
            }
            out.append(".goose");
            if overlay_exists(out) { return true; }
        }
    }
    return false;
}

fn definition(v: Server&, place: Place&, out: u8[>..]&) {
    var file: u8[>..] = [];
    if import_target(v, place, file) {
        out.append("{\"uri\":");
        put_uri(out, file);
        out.append(",\"range\":{\"start\":{\"line\":0,\"character\":0},\"end\":{\"line\":0,\"character\":0}}}");
        return;
    }
    let token = place_token(v, place);
    let target = if token < 0 { NO_TARGET } else { resolve_loosely(good(v), token) };
    if target.token < 0 { out.append("null"); return; }
    put_location(good(v), target, out);
}

// One use of a name: a file, its bytes, and whether it could be told what
// they refer to.
struct Use { path: PathSpan, start: i64, end: i64, sure: bool, declares: bool }
root struct Uses { text: u8[>..] = [], list: Use[>..] = [], files: PathSpan[>..] = [], partial: bool = false }

// Adds the uses in program `p` of the declaration whose name is at byte
// `offset` of the file `path`.
fn add_uses(p: Program&, path: const u8[:], offset: i64, only: i64, uses: Uses&) {
    let source = find_source(p, path);
    if source < 0 { return; }
    let name = token_at(p, source, offset);
    if name < 0 { return; }
    let word = p.tokens[name].text_start;
    let node = declaring_node(p, name);
    let member = node >= 0 && (p.nodes[node].kind == N_FIELD || p.nodes[node].kind == N_VARIANT);
    let callable = node >= 0 && p.nodes[node].kind == N_FUNCTION;
    for i in p.sources.len {
        let s = p.sources[i];
        if s.library || (only >= 0 && i != only) { continue; }
        var file = PathSpan { start: 0, end: 0 };
        var known = false;
        for f in uses.files { if uses.text[f.start..f.end] == source_path(p, i) { file = f; known = true; break; } }
        if !known {
            let start = uses.text.len;
            uses.text.append(source_path(p, i));
            file = PathSpan { start: start, end: uses.text.len };
            uses.files.push(file);
        }
        for t in s.token_start..s.token_end {
            if p.tokens[t].kind != T_IDENT || p.tokens[t].text_start != word { continue; }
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
                if token_kind(p, t - 1) == T_IMPORT || token_kind(p, t - 1) == T_NAMESPACE { continue; }
            }
            let start = p.tokens[t].start - s.text_start;
            var again = -1;
            for u, k in uses.list { if u.start == start && u.path.start == file.start { again = k; break; } }
            if again >= 0 { if same { uses.list[again].sure = true; } continue; }
            uses.list.push(Use { path: file, start: start, end: p.tokens[t].end - s.text_start, sure: same, declares: t == name });
        }
    }
}

const SEARCH_NS: i64 = 6000000000;      // How long a search of the workspace may take.

// The uses of the declaration that the name at a place refers to, in every
// program of the workspace that has its file. False if there is none.
fn find_uses(v: Server&, place: Place&, whole: bool, uses: Uses&, library: bool&) -> bool {
    let token = place_token(v, place);
    if token < 0 { return false; }
    let p = good(v);
    let target = resolve_loosely(p, token);
    if target.token < 0 { return false; }
    library = p.sources[target.source].library;
    var path: u8[>..] = [];
    path.append(source_path(p, target.source));
    let offset = p.tokens[target.token].start - p.sources[target.source].text_start;
    if !whole {
        add_uses(p, path, offset, p.tokens[token].source, uses);
        return true;
    }
    add_uses(p, path, offset, -1, uses);
    var word: u8[>..] = [];
    word.append(token_text(p, target.token));
    // A local's uses are all in its own file.
    let node = declaring_node(p, target.token);
    let local = node >= 0 && (p.nodes[node].kind == N_PARAM || p.nodes[node].kind == N_BINDING ||
                              (p.nodes[node].kind == N_VARIABLE && enclosed(p, target.token)));
    if local { return true; }

    let until = clock_ns() + SEARCH_NS;
    var files = Paths {};
    for f in workspace_folders.spans { files_under(workspace_folders.text[f.start..f.end], files); }
    var changed = false;
    for f in files.spans {
        if clock_ns() > until { uses.partial = true; break; }
        let file = files.text[f.start..f.end];
        var known = false;
        for k in uses.files { if uses.text[k.start..k.end] == file { known = true; break; } }
        if known { continue; }
        var text: u8[>..] = [];
        if !overlay_read(file, text) || find(text, word) < 0 { continue; }
        var root: u8[>..] = [];
        find_root(file, root, package_directory_for_search);
        package_directory.clear();
        package_directory.append(package_directory_for_search);
        package_directory_for_search.clear();
        if !analyze_spare(v, root) {
            // Broken, but it may well have the file.
            if find_source(spare(v), path) >= 0 { uses.partial = true; }
            continue;
        }
        if find_source(spare(v), path) < 0 { continue; }
        index_nodes(spare(v));
        changed = true;
        add_uses(spare(v), path, offset, -1, uses);
    }
    if changed { index_nodes(good(v)); }
    return true;
}
var package_directory_for_search: u8[>..] = [];

// Whether a token is inside braces: a declaration there is a local.
fn enclosed(p: const Program&, token: i64) -> bool {
    var depth = 0;
    for t in p.sources[p.tokens[token].source].token_start..token {
        let k = p.tokens[t].kind;
        if k == T_LCURLY { depth++; } else if k == T_RCURLY { depth--; }
    }
    return depth > 0;
}

fn put_use_range(uses: const Uses&, u: Use, out: u8[>..]&) {
    var text: u8[>..] = [];
    overlay_read(uses.text[u.path.start..u.path.end], text);
    var c = LineCursor { text: text };
    put_range(out, c, u.start, u.end);
}

fn references(v: Server&, place: Place&, declarations: bool, out: u8[>..]&) {
    var uses = Uses {};
    var library = false;
    if !find_uses(v, place, true, uses, library) { out.append("null"); return; }
    out.push('[');
    var first = true;
    for u in uses.list {
        if !u.sure || (u.declares && !declarations) { continue; }
        if !first { out.push(','); }
        first = false;
        out.append("{\"uri\":");
        put_uri(out, uses.text[u.path.start..u.path.end]);
        out.append(",\"range\":");
        put_use_range(uses, u, out);
        out.push('}');
    }
    out.push(']');
}

fn highlights(v: Server&, place: Place&, out: u8[>..]&) {
    var uses = Uses {};
    var library = false;
    if !find_uses(v, place, false, uses, library) { out.append("null"); return; }
    out.push('[');
    var first = true;
    for u in uses.list {
        if !u.sure { continue; }
        if !first { out.push(','); }
        first = false;
        out.append("{\"range\":");
        put_use_range(uses, u, out);
        out.push('}');
    }
    out.push(']');
}

// Refuses what it cannot do completely: a rename that misses a use breaks
// the program.
fn rename(v: Server&, id: json::Node?, place: Place&, name: const u8[:]) {
    if name.len == 0 || !syn::is_ident_start(name[0]) || syn::keyword(name) != syn::T_IDENT { refuse(id, E_PARAMS, "not a name"); return; }
    for c in name { if !syn::is_ident(c) { refuse(id, E_PARAMS, "not a name"); return; } }
    var uses = Uses {};
    var library = false;
    if !find_uses(v, place, true, uses, library) { refuse(id, E_FAILED, "nothing to rename here"); return; }
    if library { refuse(id, E_FAILED, "this name is the standard library's"); return; }
    if uses.partial { refuse(id, E_FAILED, "a program that has this file does not check, or the workspace is too large to search"); return; }
    for r in v.s.rows {
        if r.root == v.good_root && find(bytes_at(v.s, r.json), "\"severity\":1") >= 0 {
            refuse(id, E_FAILED, "the program has errors, so uses of this name could be missed");
            return;
        }
    }
    for u in uses.list {
        if u.sure { continue; }
        var text: u8[>..] = [];
        let path = uses.text[u.path.start..u.path.end];
        overlay_read(path, text);
        var line = 1;
        for c in text[..u.start] { if c == '\n' { line++; } }
        refuse(id, E_FAILED, str("cannot tell what the same name refers to at ", path, ":", line, ", in code no program calls"));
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
                if files > 0 { out.push(','); }
                files++;
                put_uri(out, uses.text[f.start..f.end]);
                out.append(":[");
            } else { out.push(','); }
            edits++;
            out.append("{\"range\":");
            put_use_range(uses, u, out);
            out.append(",\"newText\":");
            put_string(out, name);
            out.push('}');
        }
        if edits > 0 { out.push(']'); }
    }
    out.append("}}");
    answer(id, out);
}

fn prepare_rename(v: Server&, place: Place&, out: u8[>..]&) {
    let token = place_token(v, place);
    let target = if token < 0 { NO_TARGET } else { resolve_loosely(good(v), token) };
    if target.token < 0 || good(v).sources[target.source].library { out.append("null"); return; }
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

recursive fn put_symbols(text: const u8[:], l: const syn::Lexed&, t: const syn::Tree&, parent: i64, c: LineCursor&, out: u8[>..]&) {
    out.push('[');
    var first = true;
    for d, i in t.decls {
        if d.parent != parent || d.kind == syn::D_IMPORT || i <= parent { continue; }
        if !first { out.push(','); }
        first = false;
        let name = l.toks[d.name];
        out.append("{\"name\":");
        put_string(out, if name.end > name.start { text[name.start..name.end] } else { "?" });
        format(out, ",\"kind\":", symbol_kind(d.kind), ",\"range\":");
        put_range(out, c, min(l.toks[d.first].start, name.start), max(l.toks[d.last].end, name.end));
        out.append(",\"selectionRange\":");
        put_range(out, c, name.start, name.end);
        out.append(",\"children\":");
        put_symbols(text, l, t, i, c, out);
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
    put_symbols(text, l, t, -1, c, out);
}

fn folding(place: Place&, out: u8[>..]&) {
    let text = document_text(place.document);
    var l = syn::Lexed {};
    syn::lex(text, l);
    var open: i64[>..] = [];
    var first = true;
    out.push('[');
    for t, i in l.toks {
        if t.kind == syn::T_LCURLY || t.kind == syn::T_LPAREN || t.kind == syn::T_LBRACKET { open.push(i); }
        else if (t.kind == syn::T_RCURLY || t.kind == syn::T_RPAREN || t.kind == syn::T_RBRACKET) && open.len > 0 {
            let from = syn::line_of(l, l.toks[open.pop()].start);
            let to = syn::line_of(l, t.start) - 1;
            if to > from { put_fold(out, from, to, "", first); }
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
        if to > from { put_fold(out, from, to, "comment", first); }
        i++;
    }
    var from = -1;
    var to = -1;
    for t in l.toks {
        if t.kind == syn::T_IMPORT { to = syn::line_of(l, t.start); if from < 0 { from = to; } }
        else if t.kind == syn::T_FN || t.kind == syn::T_STRUCT || t.kind == syn::T_LCURLY { break; }
    }
    if to > from { put_fold(out, from, to, "imports", first); }
    out.push(']');
}
fn put_fold(out: u8[>..]&, from: i64, to: i64, kind: const u8[:], first: bool&) {
    if !first { out.push(','); }
    first = false;
    format(out, "{\"startLine\":", from, ",\"endLine\":", to);
    if kind.len > 0 { format(out, ",\"kind\":\"", kind, "\""); }
    out.push('}');
}

// Whether the letters of `query` are in `name` in order, whatever their case.
fn matches(name: const u8[:], query: const u8[:]) -> bool {
    var at = 0;
    for c in name { if at < query.len && (c | 0x20) == (query[at] | 0x20) { at++; } }
    return at == query.len;
}

fn workspace_symbols(v: Server&, query: const u8[:], out: u8[>..]&) {
    out.push('[');
    var count = 0;
    let p = good(v);
    if v.good_root >= 0 {
        for s in p.sources.len {
            if p.sources[s].library { continue; }
            each_declaration(p, s) { d =>
                let n = p.nodes[d];
                let kind = declaration_kind(n);
                if kind != 0 && n.token >= 0 && count < 500 && matches(token_text(p, n.token), query) {
                    if count > 0 { out.push(','); }
                    count++;
                    out.append("{\"name\":");
                    put_string(out, token_text(p, n.token));
                    format(out, ",\"kind\":", if kind == C_FUNCTION { 12 } else if kind == C_STRUCT { 23 } else if kind == C_ENUM { 10 } else { 13 });
                    out.append(",\"location\":");
                    put_location(p, Target { source: s, token: n.token }, out);
                    out.push('}');
                }
            };
        }
    }
    out.push(']');
}

// The edits that format a document, only those that touch lines from..to.
fn formatting(place: Place&, from: i64, to: i64, out: u8[>..]&) -> bool {
    let input = document_text(place.document);
    var text: u8[>..] = [];
    var lexed = syn::Lexed {};
    var tree = syn::Tree {};
    var layout = syn::Layout {};
    var result: u8[>..] = [];
    var again = syn::Lexed {};
    var why: u8[>..] = [];
    var w = FmtWork { text: text, lexed: lexed, tree: tree, layout: layout, out: result, again: again };
    if !format_text(w, input, why) { return false; }
    out.push('[');
    var c = LineCursor { text: input };
    var a = 0;
    var b = 0;
    var line = 0;
    var first = true;
    while a < input.len || b < result.len {
        let a1 = next_line(input, a);
        let b1 = next_line(result, b);
        if input[a..a1] == result[b..b1] { a = a1; b = b1; line++; continue; }
        // One line's spacing, or lines up to where three in a row (or the
        // ends) are alike again.
        var x = a;
        var y = b;
        if a < input.len && b < result.len && alike(input[a..a1], result[b..b1]) { x = a1; y = b1; }
        else { meet(input, result, x, y); }
        var lines = 0;
        for ch in input[a..x] { if ch == '\n' { lines++; } }
        if line <= to && line + max(lines, 1) > from {
            if !first { out.push(','); }
            first = false;
            out.append("{\"range\":");
            put_range(out, c, a, x);
            out.append(",\"newText\":");
            put_string(out, result[b..y]);
            out.push('}');
        }
        line += lines;
        a = x;
        b = y;
    }
    out.push(']');
    return true;
}
fn next_line(text: const u8[:], at: i64) -> i64 {
    var p = at;
    while p < text.len && text[p] != '\n' { p++; }
    return min(p + 1, text.len);
}
// Whether two lines differ in their spacing only.
fn alike(a: const u8[:], b: const u8[:]) -> bool {
    var i = 0;
    var j = 0;
    loop {
        while i < a.len && (a[i] == '\n' || syn::is_blank(a[i])) { i++; }
        while j < b.len && (b[j] == '\n' || syn::is_blank(b[j])) { j++; }
        if i == a.len || j == b.len { return i == a.len && j == b.len; }
        if a[i] != b[j] { return false; }
        i++;
        j++;
    }
}
fn agree(a: const u8[:], b: const u8[:], x: i64, y: i64) -> bool {
    var p = x;
    var q = y;
    for _ in 3 {
        if p >= a.len || q >= b.len { return p >= a.len && q >= b.len; }
        let p1 = next_line(a, p);
        let q1 = next_line(b, q);
        if !alike(a[p..p1], b[q..q1]) { return false; }
        p = p1;
        q = q1;
    }
    return true;
}
// Moves x and y on to the nearest lines from which the texts agree.
fn meet(a: const u8[:], b: const u8[:], x: i64&, y: i64&) {
    var from: i64[>..] = [];
    var to:   i64[>..] = [];
    from.push(x);
    to.push(y);
    for step in 1..200 {
        let p = from[from.len - 1];
        let q = to[to.len - 1];
        from.push(next_line(a, p));
        to.push(next_line(b, q));
        for i in 0..step + 1 {
            if agree(a, b, from[i], to[step]) { x = from[i]; y = to[step]; return; }
            if agree(a, b, from[step], to[i]) { x = from[step]; y = to[i]; return; }
        }
    }
    x = a.len;
    y = b.len;
}

// ---- Completion ----

// Sets the trial text to the document without the name being typed at
// `start`, and what it needs around that to parse.
fn completion(v: Server&, place: Place&, out: u8[>..]&) {
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    let start, _ = word_around(text, place.offset);
    let prefix = text[start..place.offset];
    var l = syn::Lexed {};
    var t = syn::Tree {};
    syn::lex(text, l);
    for c in l.comments { if c.start < place.offset && place.offset <= c.end && (!c.multi || place.offset < c.end) { out.append("null"); return; } }
    // The last token that ends before the name.
    var last = -1;
    for k, i in l.toks { if k.kind != syn::T_EOF && k.end <= start { last = i; } else if k.kind != syn::T_EOF && k.start < start && k.end > start { out.append("null"); return; } }
    let before = if last >= 0 { l.toks[last].kind as i64 } else { syn::T_EOF };
    if before == syn::T_INT { if l.toks[last].end == start && prefix.len > 0 { out.append("null"); return; } }
    var items = Items {};
    let source = program_source(v, place.document);
    if before == syn::T_DOT && last > 0 {
        let value = l.toks[last - 1];
        complete_member(v, place, value.start, value.end, l.toks[last].start, prefix, items);
    } else if before == syn::T_COLONCOLON && last > 0 {
        var space: u8[>..] = [];
        var first = last - 1;
        while first > 1 && l.toks[first - 1].kind == syn::T_COLONCOLON { first -= 2; }
        space.append(text[l.toks[first].start..l.toks[last].end]);
        if v.good_root >= 0 { put_declarations(good(v), items, space, prefix); }
    } else {
        syn::parse(text, l, t);
        var locals: Local[>..] = [];
        locals_at(l, t, last + 1, locals);
        var i = locals.len;
        while i > 0 {
            i--;
            let k = l.toks[locals[i].token];
            if k.start != start { put_item(items, text[k.start..k.end], prefix, C_VARIABLE, "", '0'); }
        }
        if source >= 0 {
            var own: u8[>..] = [];
            put_namespace(good(v), source, own);
            if own.len > 0 { put_declarations(good(v), items, own, prefix); }
            put_declarations(good(v), items, "", prefix);
            put_namespaces(good(v), items, prefix);
        } else {
            for d in t.decls {
                if d.parent < 0 && d.kind <= syn::D_GLOBAL {
                    let k = l.toks[d.name];
                    if k.start != start { put_item(items, text[k.start..k.end], prefix, if d.kind == syn::D_FUNCTION { C_FUNCTION } else { C_STRUCT }, "", '3'); }
                }
            }
        }
        put_keywords(items, prefix);
        for k in ["print", "format", "str", "assert", "abort"] { put_item(items, k, prefix, C_FUNCTION, "builtin", '5'); }
    }
    out.append("{\"isIncomplete\":false,\"items\":[");
    out.append(items.out);
    out.append("]}");
}

// Members of the value whose last token is value_start..value_end. The text
// does not parse with nothing after the dot, so the value's type comes from
// checking the text with the dot and what follows it left out.
fn complete_member(v: Server&, place: Place&, value_start: i64, value_end: i64, dot: i64, prefix: const u8[:], items: Items&) {
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    let word = text[value_start..value_end];
    // A type or enum by name: its variants.
    if v.good_root >= 0 {
        for s in good(v).sources.len {
            each_declaration(good(v), s) { d =>
                let n = good(v).nodes[d];
                if n.kind == N_ENUM && n.token >= 0 && token_text(good(v), n.token) == word { put_members(good(v), items, d, prefix); }
            };
        }
        if items.spans.len > 0 { return; }
    }
    trial_path.clear();
    trial_path.append(document_path(place.document));
    let r = v.s.roots[v.s.of_document[place.document]];
    package_directory.clear();
    package_directory.append(bytes_at(v.s, r.package));
    var root: u8[>..] = [];
    root.append(bytes_at(v.s, r.path));
    // As it is; as a statement of its own; as a condition or loop header.
    for tail in ["", ";", ")", ");", " {}", "])", "];", ") {}"] {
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
        put_value_members(spare(v), items, type_id, prefix);
        break;
    }
    trial_path.clear();
    trial_text.clear();
}

fn signature_help(v: Server&, place: Place&, out: u8[>..]&) {
    var text: u8[>..] = [];
    text.append(document_text(place.document));
    var l = syn::Lexed {};
    syn::lex(text, l);
    var last = -1;
    for k, i in l.toks { if k.kind != syn::T_EOF && k.end <= place.offset { last = i; } }
    var name, argument = call_around(l, last);
    if name < 0 || program_source(v, place.document) < 0 { out.append("null"); return; }
    let word = text[l.toks[name].start..l.toks[name].end];
    // value.f(a) passes the value first.
    let dotted = name > 0 && l.toks[name - 1].kind == syn::T_DOT;
    if dotted { argument++; }
    let p = good(v);
    var count = 0;
    var active = -1;
    var most = -1;
    out.append("{\"signatures\":[");
    for s in p.sources.len {
        each_declaration(p, s) { d =>
            let n = p.nodes[d];
            if n.kind == N_FUNCTION && n.token >= 0 && count < 50 && token_text(p, n.token) == word {
                if count > 0 { out.push(','); }
                let parameters = put_signature(p, n.token, out);
                // The first that has the argument.
                if active < 0 && parameters > argument { active = count; }
                if parameters > most { most = parameters; }
                count++;
            }
        };
    }
    if count == 0 { out.clear(); out.append("null"); return; }
    format(out, "],\"activeSignature\":", max(active, 0), ",\"activeParameter\":", argument, "}");
}

// ---- The conversation ----

const CAPABILITIES: const u8[:] = """
    "textDocumentSync":{"openClose":true,"change":2,"save":{"includeText":false}},
    "hoverProvider":true,"definitionProvider":true,"referencesProvider":true,"documentHighlightProvider":true,
    "renameProvider":{"prepareProvider":true},"documentSymbolProvider":true,"workspaceSymbolProvider":true,
    "foldingRangeProvider":true,"documentFormattingProvider":true,"documentRangeFormattingProvider":true,
    "completionProvider":{"triggerCharacters":[".",":"]},"signatureHelpProvider":{"triggerCharacters":["(",","]}
    """;

fn add_folder(uri: const u8[:]) {
    var path: u8[>..] = [];
    if !uri_path(uri, path) { return; }
    while path.len > 1 && path[path.len - 1] == '/' { path.pop(); }
    add_path(workspace_folders, path, "");
}

fn initialize(v: Server&, id: json::Node?, params: json::Node?) {
    let capabilities = json::member(params, "capabilities");
    let encodings = json::member(json::member(capabilities, "general"), "positionEncodings");
    if encodings {
        json::each(encodings) { e =>
            let name, _ = json::as_string(e);
            if name == "utf-8" { utf8_columns = true; }
        };
    }
    v.can_ask = bool_member(json::member(capabilities, "workspace"), "configuration");
    let folders = json::member(params, "workspaceFolders");
    if folders { json::each(folders) { f => add_folder(text_member(f, "uri")); }; }
    if workspace_folders.spans.len == 0 { add_folder(text_member(params, "rootUri")); }
    let entries = json::member(json::member(params, "initializationOptions"), "entryFiles");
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
    out.append("},\"serverInfo\":{\"name\":\"goose-tools\",\"version\":\"");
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
                let from = offset_at(text, int_member(a, "line", 0), int_member(a, "character", 0));
                let to = max(from, offset_at(text, int_member(b, "line", 0), int_member(b, "character", 0)));
                next.append(text[..from]);
                next.append(new);
                next.append(text[to..]);
            } else { next.append(new); }
            text.clear();
            text.append(next);
        };
    }
    set_document(path, "", text, int_member(json::member(params, "textDocument"), "version", 0));
}

fn notify(v: Server&, method: const u8[:], params: json::Node?) {
    let item = json::member(params, "textDocument");
    var path: u8[>..] = [];
    document_name(text_member(item, "uri"), path);
    if method == "textDocument/didOpen" {
        set_document(path, text_member(item, "uri"), text_member(item, "text"), int_member(item, "version", 0));
        place_documents(v);
        mark_stale(v, path);
        check_later(v);
    } else if method == "textDocument/didChange" {
        change_document(params, path);
        mark_stale(v, path);
        check_later(v);
    } else if method == "textDocument/didSave" {
        place_documents(v);
        check_later(v);
    } else if method == "textDocument/didClose" {
        // What others import is the disk's text again.
        mark_stale(v, path);
        close_document(path);
        place_documents(v);
        check_stale(v);
        publish(v);
    } else if method == "workspace/didChangeWatchedFiles" {
        place_documents(v);
        mark_stale(v, "");
        check_later(v);
    }
}

fn request(v: Server&, id: json::Node?, method: const u8[:], params: json::Node?) {
    var out: u8[>..] = [];
    var place = Place { document: -1, offset: 0 };
    if method == "shutdown" { v.done = true; answer(id, "null"); return; }
    if method == "workspace/symbol" {
        check_stale(v);
        workspace_symbols(v, text_member(params, "query"), out);
        answer(id, out);
        return;
    }
    if !starts_with(method, "textDocument/") { refuse(id, E_METHOD, str("unknown method ", method)); return; }
    let known = find_place(params, place);
    let what = method[13..];
    let range = json::member(params, "range");
    for name in ["hover", "definition", "references", "documentHighlight", "rename", "prepareRename", "documentSymbol",
                 "foldingRange", "formatting", "rangeFormatting", "completion", "signatureHelp"] {
        if name == what && !known { refuse(id, E_PARAMS, "the document is not open"); return; }
    }
    if what == "hover" { hover(v, place, out); }
    else if what == "definition" { definition(v, place, out); }
    else if what == "references" { references(v, place, bool_member(json::member(params, "context"), "includeDeclaration"), out); }
    else if what == "documentHighlight" { highlights(v, place, out); }
    else if what == "rename" { rename(v, id, place, text_member(params, "newName")); return; }
    else if what == "prepareRename" { prepare_rename(v, place, out); }
    else if what == "documentSymbol" { document_symbols(place, out); }
    else if what == "foldingRange" { folding(place, out); }
    else if what == "completion" { completion(v, place, out); }
    else if what == "signatureHelp" { signature_help(v, place, out); }
    else if what == "formatting" || what == "rangeFormatting" {
        var from = 0;
        var to = 1 << 40;
        if what == "rangeFormatting" {
            from = int_member(json::member(range, "start"), "line", 0);
            to = int_member(json::member(range, "end"), "line", 0);
        }
        if !formatting(place, from, to, out) { refuse(id, E_FAILED, "the file does not parse, so it cannot be formatted"); return; }
    } else { refuse(id, E_METHOD, str("unknown method ", method)); return; }
    answer(id, out);
}

fn serve(v: Server&) -> i64 {
    var body: u8[>..] = [];
    while read_message(body) {
        var nodes:   json::Node[>..] = [];
        var decoded: u8[>..]         = [];
        let message, why = json::parse(body, nodes, decoded);
        if why.len > 0 { refuse(null, E_PARSE, why); continue; }
        let method, has_method = json::as_string(json::member(message, "method"));
        let id = json::member(message, "id");
        let params = json::member(message, "params");
        if !has_method {
            // An answer, to the one kind of question there is.
            let which, _ = json::as_string(id);
            if v.waiting && which == str("edits-", v.asked) { v.waiting = false; check_stale(v); }
            continue;
        }
        if method == "exit" { return if v.done { 0 } else { 1 }; }
        if !id {
            if v.ready && !v.done { notify(v, method, params); }
            continue;
        }
        if method == "initialize" && !v.ready { initialize(v, id, params); }
        else if !v.ready { refuse(id, E_NOT_READY, "not initialized"); }
        else if v.done { refuse(id, E_REQUEST, "the server is shutting down"); }
        else if method == "initialize" { refuse(id, E_REQUEST, "initialized already"); }
        else { request(v, id, method, params); }
    }
    return if v.done { 0 } else { 1 };
}
