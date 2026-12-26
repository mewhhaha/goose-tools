// The lexer: the tokens of a file and the comments between them. The rules
// are the reference lexer's (aardappel/goose src/lexer.h). It never stops at
// an error: rejected text becomes a T_BAD token and a diagnostic, so an
// editor's unfinished text still has tokens.
namespace syn;
import std;
import syntax.tokens;

struct Tok {
    start: i32,
    end: i32,
    kind: u8,
    roles: u16 = 0,
    closes: u8 = 0
}

// A comment and the token it comes before. The end of a line comment leaves
// out trailing whitespace.
struct Comment {
    start: i32,
    end: i32,
    before: i32,
    multi: bool
}

struct Diag {
    start: i64,
    end: i64,
    text: i64,
    len: i64
}

root struct Lexed {
    toks: Tok[>..] = [], // The last is T_EOF.
    comments: Comment[>..] = [],
    lines: i32[>..] = [], // Where each line starts.
    diags: Diag[>..] = [],
    messages: u8[>..] = [],
}

fn report(
    l: Lexed&,
    start: i64,
    end: i64,
    message: const u8[:]
) {
    if l.diags.len >= 100 { return; } // Enough to act on; the rest is mostly fallout.
    let at = l.messages.len;
    l.messages.append(message);
    l.diags.push(Diag {
        start: start,
        end: max(end, start),
        text: at,
        len: message.len
    });
}

fn is_digit(c: u8) -> bool {
    return c >= '0' && c <= '9';
}

fn is_hex(c: u8) -> bool {
    return is_digit(c) ||
        (c >= 'a' &&
            c <= 'f') ||
        (c >= 'A' &&
            c <= 'F');
}

fn is_ident_start(c: u8) -> bool {
    return (c >= 'a' &&
        c <= 'z') ||
        (c >= 'A' &&
            c <= 'Z') ||
        c == '_';
}

fn is_ident(c: u8) -> bool {
    return is_ident_start(c) || is_digit(c);
}

fn is_blank(c: u8) -> bool {
    return c == ' ' || c == '\t' || c == '\r';
}

// The byte at `at`, or 0 past the end.
inline fn peek(src: const u8[:], at: i64) -> u8 {
    if at < src.len { return src[at]; }
    return 0;
}

// A token's scan: its kind, where it ends, and for T_BAD the reason.
struct Scan {
    kind: i64,
    end: i64,
    error: const u8[:]
}

fn good(kind: i64, end: i64) -> Scan {
    return Scan {
        kind: kind,
        end: end,
        error: ""
    };
}

fn bad(end: i64, error: const u8[:]) -> Scan {
    return Scan {
        kind: T_BAD,
        end: end,
        error: error
    };
}

const BARE_CR: const u8[:] = "a carriage return without a line feed after it: line endings are LF or CRLF";

fn line_end(src: const u8[:], at: i64) -> i64 {
    var p = at;
    while p < src.len && src[p] != '\n' && src[p] != '\r' {
        p++;
    }
    return p;
}

// A run of digits and the underscores between them; false for a separator
// that does not stand between two digits.
fn scan_digits(
    src: const u8[:],
    at: i64,
    hex: bool
) -> i64, bool {
    var p = at;
    var ok = true;
    loop {
        let c = peek(src, p);
        if c == '_' {
            let before = src[p - 1];
            let after = peek(src, p + 1);
            if hex {
                ok = ok && is_hex(before) && is_hex(after);
            }
            else {
                ok = ok && is_digit(before) && is_digit(after);
            }
        } else if !(if hex { is_hex(c) } else { is_digit(c) }) {
            return p, ok;
        }
        p++;
    }
}

fn scan_number(src: const u8[:], start: i64) -> Scan {
    let separator = "invalid numeric separator";
    if src[start] == '0' &&
        (peek(src, start + 1) == 'x' || peek(src, start + 1) == 'X') {
        let first = start + 2;
        if !is_hex(peek(src, first)) {
            return bad(first, "hex digits expected after 0x");
        }
        let digits_end, ok = scan_digits(src, first, true);
        var p = digits_end;
        if !ok {
            return bad(p, separator);
        }
        var isfloat = false;
        if peek(src, p) == '.' && is_hex(peek(src, p + 1)) {
            isfloat = true;
            let fraction, fok = scan_digits(src, p + 1, true);
            p = fraction;
            if !fok {
                return bad(p, separator);
            }
        }
        if peek(src, p) == 'p' || peek(src, p) == 'P' {
            p++;
            if peek(src, p) == '+' || peek(src, p) == '-' {
                p++;
            }
            if !is_digit(peek(src, p)) {
                return bad(p, "exponent digits expected in hex float");
            }
            let exponent, eok = scan_digits(src, p, false);
            if !eok {
                return bad(exponent, separator);
            }
            return good(T_FLT, exponent);
        }
        if isfloat {
            return bad(p, "hex float requires a p exponent");
        }
        var significant = 0;
        for c in src[first..p] {
            if c != '_' && (significant > 0 || c != '0') {
                significant++;
            }
        }
        if significant > 16 {
            return bad(p, "hex literal too large for 64 bits");
        }
        return good(T_INT, p);
    }
    let whole, ok = scan_digits(src, start, false);
    var p = whole;
    if !ok {
        return bad(p, separator);
    }
    var isfloat = false;
    // A `.` makes a float only before a digit: `1..2` is a range.
    if peek(src, p) == '.' && is_digit(peek(src, p + 1)) {
        isfloat = true;
        let fraction, fok = scan_digits(src, p + 1, false);
        p = fraction;
        if !fok {
            return bad(p, separator);
        }
    }
    let e = peek(src, p);
    if e == 'e' || e == 'E' {
        let sign = peek(src, p + 1);
        let signed = sign == '+' || sign == '-';
        let digit = p + (if signed { 2 } else { 1 });
        if is_digit(peek(src, digit)) {
            isfloat = true;
            let exponent, eok = scan_digits(src, digit, false);
            p = exponent;
            if !eok {
                return bad(p, separator);
            }
        }
    }
    if isfloat {
        return good(T_FLT, p);
    }
    var value: u64 = 0;
    for c in src[start..p] {
        if c == '_' { continue; }
        let d = (c - '0') as u64;
        if value > (0xffffffffffffffff - d) / 10 {
            return bad(p, "integer literal too large for 64 bits");
        }
        value = value * 10 + d;
    }
    return good(T_INT, p);
}

// One possibly escaped character of a literal: where it ends, or -1 with
// the reason.
fn scan_char(src: const u8[:], at: i64) -> i64, const u8[:] {
    let c = peek(src, at);
    if at >= src.len || c == '\n' || c == '\r' {
        return -1, "unterminated literal";
    }
    if c == 0 {
        return -1, "NUL character in source";
    }
    if c != '\\' { return at + 1, ""; }
    match peek(src, at + 1) {
        'n', 't', 'r', '0', '\\', '"', '\'' => {
            return at + 2, "";
        },
        'x' => {
            if is_hex(peek(src, at + 2)) && is_hex(peek(src, at + 3)) {
                return at + 4, "";
            }
            return -1, "\\x escape requires two hex digits";
        },
        _ => {
            return -1, "unknown escape sequence";
        },
    }
}

// Where the line holding a multi-line string's closing quotes starts.
fn closing_line(src: const u8[:], close: i64) -> i64 {
    var p = close;
    while p > 0 && src[p - 1] != '\n' {
        p--;
    }
    return p;
}

// The rest of a """ string, `at` just past the opening quotes. On one line
// its text lies between the quotes. Otherwise the text starts on the next
// line and each line starts with the indentation of the closing quotes.
fn scan_raw(src: const u8[:], at: i64) -> Scan {
    var close = at;
    var lines = 0;
    while !(peek(src, close) == '"' &&
        peek(src, close + 1) == '"' &&
        peek(
            src,
            close + 2
        ) == '"') {
        if close >= src.len {
            return bad(line_end(src, at), "unterminated \"\"\" string");
        }
        let c = src[close];
        if c == 0 {
            return bad(close + 1, "NUL character in source");
        }
        if c == '\r' && peek(src, close + 1) != '\n' {
            return bad(src.len, BARE_CR);
        }
        if c == '\n' {
            lines++;
        }
        close++;
    }
    let end = close + 3;
    if lines == 0 {
        return good(T_STR, end);
    }
    var first = at;
    while is_blank(src[first]) {
        first++;
    }
    if src[first] != '\n' {
        return bad(
            end,
            "a multi-line string's text starts on the line after its opening \"\"\""
        );
    }
    first++;
    let last = closing_line(src, close);
    let margin = src[last..close];
    for c in margin {
        if c != ' ' && c != '\t' {
            return bad(
                end,
                "only indentation may come before the closing \"\"\" of a multi-line string"
            );
        }
    }
    var line = first;
    while line < last {
        var e = line;
        while src[e] != '\n' {
            e++;
        }
        if !starts_with(src[line..e], margin) {
            for c in src[line..e] {
                if !is_blank(c) {
                    return bad(
                        end,
                        "a line of a multi-line string must start with the indentation of its closing \"\"\""
                    );
                }
            }
        }
        line = e + 1;
    }
    return good(T_STR, end);
}

// Appends the value of the multi-line string `text`, quotes included.
fn raw_value(text: const u8[:], out: u8[>..]&) {
    var line = 3;
    while text[line] != '\n' {
        line++;
    }
    line++;
    let first = line;
    let close = text.len - 3;
    let last = closing_line(text, close);
    let margin = text[last..close];
    while line < last {
        var e = line;
        while text[e] != '\n' {
            e++;
        }
        if line != first {
            out.push('\n');
        }
        var body = text[line..e];
        if body.len > 0 && body[body.len - 1] == '\r' {
            body .= body[..body.len - 1];
        }
        if starts_with(body, margin) {
            out.append(body[margin.len..]);
        }
        line = e + 1;
    }
}

fn is_multiline(text: const u8[:]) -> bool {
    for c in text {
        if c == '\n' { return true; }
    }
    return false;
}

// The token that starts at `start`, where no whitespace or comment does.
fn scan(src: const u8[:], start: i64) -> Scan {
    let c = src[start];
    let a = peek(src, start + 1);
    let b = peek(src, start + 2);
    if is_ident_start(c) {
        var p = start + 1;
        while p < src.len && is_ident(src[p]) {
            p++;
        }
        return good(keyword(src[start..p]), p);
    }
    if is_digit(c) {
        return scan_number(src, start);
    }
    // One, two or three characters of punctuation.
    fn one(kind: i64) {
        return good(kind, start + 1) from scan;
    }
    fn two(kind: i64) {
        return good(kind, start + 2) from scan;
    }
    fn three(kind: i64) {
        return good(kind, start + 3) from scan;
    }
    match c {
        '(' => one(T_LPAREN),
        ')' => one(T_RPAREN),
        '[' => one(T_LBRACKET),
        ']' => one(T_RBRACKET),
        '{' => one(T_LCURLY),
        '}' => one(T_RCURLY),
        ',' => one(T_COMMA),
        ';' => one(T_SEMI),
        '?' => one(T_QUESTION),
        '~' => one(T_BITNOT),
        ':' => {
            if a == ':' {
                two(T_COLONCOLON);
            }
            one(T_COLON);
        },
        '.' => {
            if a == '.' {
                two(T_DOTDOT);
            }
            if a == '=' && b == '=' {
                three(T_DOTEQ);
            }
            if a == '!' && b == '=' {
                three(T_DOTNEQ);
            }
            if a == '=' {
                two(T_DOTASSIGN);
            }
            one(T_DOT);
        },
        '+' => {
            if a == '+' {
                two(T_INC);
            }
            if a == '=' {
                two(T_PLUSEQ);
            }
            one(T_PLUS);
        },
        '-' => {
            if a == '-' {
                two(T_DEC);
            }
            if a == '=' {
                two(T_MINUSEQ);
            }
            if a == '>' {
                two(T_ARROW);
            }
            one(T_MINUS);
        },
        '*' => {
            if a == '=' {
                two(T_MULEQ);
            }
            one(T_MUL);
        },
        '/' => {
            if a == '=' {
                two(T_DIVEQ);
            }
            one(T_DIV);
        },
        '%' => {
            if a == '=' {
                two(T_MODEQ);
            }
            one(T_MOD);
        },
        '=' => {
            if a == '=' {
                two(T_EQ);
            }
            if a == '>' {
                two(T_FATARROW);
            }
            one(T_ASSIGN);
        },
        '!' => {
            if a == '=' {
                two(T_NEQ);
            }
            one(T_NOT);
        },
        '<' => {
            if a == '=' {
                two(T_LTEQ);
            }
            if a == '<' && b == '=' {
                three(T_SHLEQ);
            }
            if a == '<' {
                two(T_SHL);
            }
            one(T_LT);
        },
        '>' => {
            if a == '=' {
                two(T_GTEQ);
            }
            if a == '>' && b == '=' {
                three(T_SHREQ);
            }
            if a == '>' {
                two(T_SHR);
            }
            one(T_GT);
        },
        '&' => {
            if a == '&' {
                two(T_ANDAND);
            }
            if a == '=' {
                two(T_ANDEQ);
            }
            one(T_BITAND);
        },
        '|' => {
            if a == '|' {
                two(T_OROR);
            }
            if a == '=' {
                two(T_OREQ);
            }
            one(T_BITOR);
        },
        '^' => {
            if a == '=' {
                two(T_XOREQ);
            }
            one(T_XOR);
        },
        _ => {},
    }
    if c == '\'' {
        let end, error = scan_char(src, start + 1);
        if end < 0 {
            return bad(line_end(src, start), error);
        }
        if peek(src, end) != '\'' {
            return bad(line_end(src, start), "expected closing ' of character literal");
        }
        return good(T_INT, end + 1);
    }
    if c == '"' {
        if a == '"' && b == '"' {
            return scan_raw(src, start + 3);
        }
        var p = start + 1;
        while peek(src, p) != '"' {
            let end, error = scan_char(src, p);
            if end < 0 {
                return bad(line_end(src, start), error);
            }
            p = end;
        }
        return good(T_STR, p + 1);
    }
    if c == 0 {
        return bad(start + 1, "NUL character in source");
    }
    // A whole UTF-8 sequence, so that a message never splits a character.
    var p = start + 1;
    while p < src.len && (src[p] & 0xC0) == 0x80 {
        p++;
    }
    return bad(p, "illegal character");
}

// Where the block comment at `start` ends, or -1 where nothing closes it.
fn block_comment_end(src: const u8[:], start: i64) -> i64 {
    var p = start + 2;
    var nesting = 1;
    while p < src.len {
        if src[p] == '*' && peek(src, p + 1) == '/' {
            p += 2;
            nesting--;
            if nesting == 0 { return p; }
        } else if src[p] == '/' && peek(src, p + 1) == '*' {
            p += 2;
            nesting++;
        } else {
            p++;
        }
    }
    return -1;
}

// Checks the bytes of a comment, which may hold neither a NUL nor a
// carriage return outside a line break.
fn check_comment(
    src: const u8[:],
    start: i64,
    end: i64,
    l: Lexed&
) {
    for p in start..end {
        if src[p] == 0 {
            report(
                l,
                p,
                p + 1,
                "NUL character in source"
            );
        }
        if src[p] == '\r' && peek(src, p + 1) != '\n' {
            report(
                l,
                p,
                p + 1,
                BARE_CR
            );
        }
    }
}

fn lex(src: const u8[:], l: Lexed&) {
    l.toks.clear();
    l.comments.clear();
    l.lines.clear();
    l.diags.clear();
    l.messages.clear();
    l.lines.push(0);
    for c, i in src {
        if c == '\n' {
            l.lines.push((i + 1) as i32);
        }
    }
    var p = 0;
    while p < src.len {
        let c = src[p];
        if c == ' ' || c == '\t' || c == '\n' {
            p++;
        } else if c == '\r' {
            if peek(src, p + 1) != '\n' {
                report(
                    l,
                    p,
                    p + 1,
                    BARE_CR
                );
            }
            p++;
        } else if c == '/' && peek(src, p + 1) == '/' {
            var end = p;
            while end < src.len && src[end] != '\n' {
                end++;
            }
            check_comment(
                src,
                p,
                end,
                l
            );
            var trimmed = end;
            while is_blank(src[trimmed - 1]) {
                trimmed--;
            }
            l.comments.push(Comment {
                start: p as i32,
                end: trimmed as i32,
                before: l.toks.len as i32,
                multi: false
            });
            p = end;
        } else if c == '/' && peek(src, p + 1) == '*' {
            var end = block_comment_end(src, p);
            if end < 0 {
                report(
                    l,
                    p,
                    p + 2,
                    "unterminated /* comment"
                );
                end = src.len;
            }
            check_comment(
                src,
                p,
                end,
                l
            );
            l.comments.push(Comment {
                start: p as i32,
                end: end as i32,
                before: l.toks.len as i32,
                multi: true
            });
            p = end;
        } else {
            let s = scan(src, p);
            if s.kind == T_BAD {
                report(
                    l,
                    p,
                    s.end,
                    s.error
                );
            }
            l.toks.push(Tok {
                start: p as i32,
                end: s.end as i32,
                kind: s.kind as u8
            });
            p = max(s.end, p + 1);
        }
    }
    l.toks.push(Tok {
        start: src.len as i32,
        end: src.len as i32,
        kind: T_EOF as u8
    });
}

// The line, from 0, that holds the byte at `at`.
fn line_of(l: const Lexed&, at: i64) -> i64 {
    var lo = 0;
    var hi = l.lines.len;
    while hi - lo > 1 {
        let mid = (lo + hi) / 2;
        if l.lines[mid] <= at {
            lo = mid;
        } else {
            hi = mid;
        }
    }
    return lo;
}
