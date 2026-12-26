// Positions and paths as the protocol writes them, and JSON output.
import std;
import json;

// Set when the client counts columns in bytes. It is UTF-16 units otherwise.
var utf8_columns: bool = false;

fn line_start(text: const u8[:], line: i64) -> i64 {
    var left = line;
    if left <= 0 { return 0; }
    for c, i in text {
        if c == '\n' {
            left--;
            if left == 0 { return i + 1; }
        }
    }
    return text.len;
}

fn char_bytes(first: u8) -> i64 {
    if first < 0xC0 { return 1; }
    if first < 0xE0 { return 2; }
    return if first < 0xF0 { 3 } else { 4 };
}

// The byte offset of a position. One past its line's end is that end.
fn offset_at(
    text: const u8[:],
    line: i64,
    column: i64
) -> i64 {
    var at = line_start(text, line);
    var left = column;
    while left > 0 &&
        at < text.len &&
        text[at] != '\n' &&
        !(text[at] == '\r' &&
                at + 1 < text.len &&
                text[at + 1] == '\n') {
        let size = char_bytes(text[at]);
        left -= if utf8_columns { size } else if size == 4 { 2 } else { 1 };
        at += size;
    }
    return min(at, text.len);
}

fn column_of(line: const u8[:]) -> i64 {
    if utf8_columns { return line.len; }
    var n = 0;
    for c in line {
        if (c & 0xC0) != 0x80 {
            n += if c >= 0xF0 { 2 } else { 1 };
        }
    }
    return n;
}

// Move from the last position given:
// ranges mostly come in order, and a file can hold thousands.
struct LineCursor {
    text: const u8[:],
    at: i64 = 0,
    line: i64 = 0,
    start: i64 = 0
}

fn seek_column(c: LineCursor&, offset: i64) -> i64 {
    let to = max(0, min(offset, c.text.len));
    // Back over the lines between, which for a diagnostic are often few.
    if to < c.start {
        var at = c.start;
        while at > to || (at > 0 && c.text[at - 1] != '\n') {
            at--;
            if c.text[at] == '\n' {
                c.line--;
            }
        }
        c.start = at;
        c.at = at;
    }
    while c.at < to {
        if c.text[c.at] == '\n' {
            c.line++;
            c.start = c.at + 1;
        }
        c.at++;
    }
    c.at = to;
    return column_of(c.text[c.start..to]);
}

fn put_position(
    out: u8[>..]&,
    c: LineCursor&,
    offset: i64
) {
    let column = seek_column(c, offset);
    format(
        out,
        "{\"line\":",
        c.line,
        ",\"character\":",
        column,
        "}"
    );
}

fn put_range(
    out: u8[>..]&,
    c: LineCursor&,
    start: i64,
    end: i64
) {
    out.append("{\"start\":");
    put_position(out, c, start);
    out.append(",\"end\":");
    put_position(out, c, end);
    out.push('}');
}

// A string that may hold broken UTF-8, which JSON must not.
fn put_string(out: u8[>..]&, s: const u8[:]) {
    var clean: u8[>..] = [];
    var at = 0;
    while at < s.len {
        let c = s[at];
        let size = char_bytes(c);
        var good = c < 0x80 ||
            (c >= 0xC2 &&
                    c < 0xF5 &&
                    at + size <= s.len);
        for i in 1..size {
            if good && (s[at + i] & 0xC0) != 0x80 {
                good = false;
            }
        }
        if good {
            clean.append(s[at..at + size]);
            at += size;
        }
        else {
            clean.append("\xEF\xBF\xBD");
            at++;
        }
    }
    json::format_string(out, clean);
}

fn hex_value(c: u8) -> i64 {
    if c >= '0' && c <= '9' { return c - '0'; }
    if c >= 'a' && c <= 'f' { return c - 'a' + 10; }
    if c >= 'A' && c <= 'F' { return c - 'A' + 10; }
    return -1;
}

// The path of a file: URI. False for any other kind, such as an unsaved file.
fn uri_path(uri: const u8[:], out: u8[>..]&) -> bool {
    if !starts_with(uri, "file://") { return false; }
    var at = 7;
    while at < uri.len && uri[at] != '/' {
        at++;
    } // The host.
    while at < uri.len {
        if uri[at] == '%' &&
            at + 2 < uri.len &&
            hex_value(uri[at + 1]) >= 0 &&
            hex_value(uri[at + 2]) >= 0 {
            out.push((hex_value(uri[at + 1]) * 16 + hex_value(uri[at + 2])) as! u8);
            at += 3;
        } else {
            out.push(uri[at]);
            at++;
        }
    }
    for c in out {
        if c == 0 { return false; }
    }
    return out.len > 0;
}

fn path_uri(path: const u8[:], out: u8[>..]&) {
    out.append("file://");
    for c in path {
        if (c >= 'a' &&
                c <= 'z') ||
            (c >= 'A' &&
                    c <= 'Z') ||
            (c >= '0' &&
                    c <= '9') ||
            c == '/' ||
            c == '-' ||
            c == '.' ||
            c == '_' ||
            c == '~' {
            out.push(c);
        } else {
            out.push('%');
            out.push("0123456789ABCDEF"[c >> 4]);
            out.push("0123456789ABCDEF"[c & 15]);
        }
    }
}
