// The files the editor has open, whose text stands in for the disk's.
import std;
import os;
import paths;

struct Document {
    path: PathSpan,
    uri: PathSpan, // As the client spells it.
    text: PathSpan, // As the editor has it, CRLF and all.
    version: i64,
    open: bool,
}

// Every document's path and text, one after the other.
var documents: Document[>..] = [];
var document_bytes: u8[>..] = [];

fn document_path(i: i64) -> const u8[:] {
    return document_bytes[documents[i].path.start..documents[i].path.end];
}

fn document_text(i: i64) -> const u8[:] {
    return document_bytes[documents[i].text.start..documents[i].text.end];
}

fn document_uri(i: i64) -> const u8[:] {
    return document_bytes[documents[i].uri.start..documents[i].uri.end];
}

fn find_document(path: const u8[:]) -> i64 {
    for d, i in documents {
        if d.open && document_bytes[d.path.start..d.path.end] == path { return i; }
    }
    return -1;
}

fn push_bytes(bytes: const u8[:]) -> PathSpan {
    let start = document_bytes.len;
    document_bytes.append(bytes);
    return PathSpan {
        start: start,
        end: document_bytes.len
    };
}

// Gives the document its new text, opening it if it is not open.
fn set_document(
    path: const u8[:],
    uri: const u8[:],
    text: const u8[:],
    version: i64
) {
    let at = find_document(path);
    if at < 0 {
        let name = push_bytes(path);
        let spelled = push_bytes(uri);
        let body = push_bytes(text);
        documents.push(Document {
            path: name,
            uri: spelled,
            text: body,
            version: version,
            open: true
        });
    } else {
        documents[at].text = push_bytes(text);
        documents[at].version = version;
    }
    drop_old_texts();
}

fn close_document(path: const u8[:]) {
    let at = find_document(path);
    if at < 0 { return; }
    remove_at(documents, at);
    drop_old_texts();
}

// Texts replaced or closed stay in document_bytes until they are most of it.
fn drop_old_texts() {
    var used = 0;
    for d in documents {
        used += d.path.end - d.path.start + d.uri.end - d.uri.start + d.text.end - d.text.start;
    }
    if document_bytes.len < 2 * used + 1048576 { return; }
    var kept: u8[>..] = [];
    for i in documents.len {
        var d = documents[i];
        d.path = keep_bytes(kept, d.path);
        d.uri = keep_bytes(kept, d.uri);
        d.text = keep_bytes(kept, d.text);
        documents[i] = d;
    }
    document_bytes.clear();
    document_bytes.append(kept);
}

fn keep_bytes(kept: u8[>..]&, at: PathSpan) -> PathSpan {
    let start = kept.len;
    kept.append(document_bytes[at.start..at.end]);
    return PathSpan {
        start: start,
        end: kept.len
    };
}

// ---- What the front end sees ----

// While a completion is worked out, the text the file at trial_path has.
var trial_path: u8[>..] = [];
var trial_text: u8[>..] = [];

// The directory whose files `import name;` names. Empty for the root's own.
var package_directory: u8[>..] = [];

// The host ends the program over a path with a NUL, which a string in an
// import can have.
fn openable(path: const u8[:]) -> bool {
    for c in path {
        if c == 0 { return false; }
    }
    return true;
}

fn overlay_read(path: const u8[:], out: u8[>..]&) -> bool {
    if trial_path.len > 0 && path == trial_path {
        out.append(trial_text);
        return true;
    }
    let at = find_document(path);
    if at >= 0 {
        out.append(document_text(at));
        return true;
    }
    return openable(path) && read_file(path, out);
}

fn overlay_exists(path: const u8[:]) -> bool {
    return find_document(path) >= 0 || (openable(path) && file_exists(path));
}

fn overlay_is_dir(path: const u8[:]) -> bool {
    return openable(path) && is_dir(path);
}

fn overlay_package_root(root: const u8[:], out: u8[>..]&) {
    if package_directory.len > 0 {
        out.append(package_directory);
        return;
    }
    out.append(directory_of(root));
    out.push('/');
}
