// The standard layout of a Goose file, as upstream `goose format` writes it.
// The algorithm is a port of aardappel/goose src/format.h (Apache-2.0; see
// THIRD_PARTY.md), and its output is meant to match byte for byte.
//
// The author's line breaks stay. Indentation, the spaces between tokens,
// blank lines, trailing whitespace and the final newline are normalized; a
// list whose closing bracket starts a line gets a trailing comma; the types
// and `=`s of a run of declarations line up.
namespace syn;
import std;
import syntax.tokens;
import syntax.lexer;
import syntax.parser;

const I_TOKEN: u8 = 0;
const I_LINE:  u8 = 1;    // A `//` comment.
const I_BLOCK: u8 = 2;    // A `/* */` comment.

// Lines nested deeper than this many columns move no farther right, so that
// the output stays linear in the input.
const MAX_INDENT: i64 = 256;

// A token or comment, in order.
struct Item {
    start:      i64, end: i64,
    pair:       i32  = -1,    // An opening bracket's closing one, and back.
    nl:         i32  = 0,     // Line breaks between it and the item before.
    oldcol:     i32  = 0,     // Its column in the input.
    oldcodeend: i32  = 0,     // A line comment's: the column after what precedes it.
    kind:       u8   = I_TOKEN,
    tok:        u8   = 0,
    roles:      u8   = 0,
    closes:     u8   = 0,     // How many brackets it closes.
    space:      bool = false, // Whitespace before it on its line.
    comma:      bool = false, // A trailing comma goes after it.
}

// A line of the output, before its trailing comment is placed.
struct Line {
    blank:   i64 = 0,         // Blank lines before it.
    orignl:  i64 = 0,         // Line breaks before it in the input.
    start:   i64 = 0,         // Its text in Layout.text, multi-line tokens included.
    end:     i64 = 0,
    comment: i64 = -1,        // The item of its trailing line comment.
    delta:   i64 = 0,         // How far the end of the line moved.
    codeend: i64 = 0,         // The column after the code.
    depth:   i64 = 0,         // Brackets open at its start,
    indent:  i64 = 0,         // and its indentation.
    // The type and the `=` of a line that declares a name with its type, as
    // items, and their columns; -1 where it has none. The keywords before
    // the name are the items [first, prefix).
    typed:     i64 = -1,
    typedcol:  i64 = 0,
    assign:    i64 = -1,
    assigncol: i64 = 0,
    first:     i64 = 0,
    prefix:    i64 = 0,
}

// An open bracket: where its line is indented, where it is, and the first
// line of the statement or element inside it (its anchor), which a
// continuation line keeps its offset from.
struct Open {
    item:       i64  = -1,
    body:       bool = true,
    hanging:    bool = true,
    anchored:   bool = false,
    lineindent: i64  = 0,
    oldcol:     i64  = 0,
    newcol:     i64  = 0,
    aold:       i64  = 0,
    anew:       i64  = 0,
}

root struct Layout {
    items:   Item[>..]  = [],
    lines:   Line[>..]  = [],
    text:    u8[>..]    = [],
    extra:   i32[>..]   = [], // Extra spaces before each item.
    open:    Open[>..<] = [], // Open[0] is the file's level.
    scratch: u8[>..]    = [],
}

// The column `text` ends at, starting at `col`: tabs stop every four columns
// and a UTF-8 character is one column.
fn width(text: const u8[:], from: i64 = 0) -> i64 {
    var col = from;
    for c in text {
        if c == '\t' { col = (col / 4 + 1) * 4; }
        else if (c & 0xC0) != 0x80 { col++; }
    }
    return col;
}

// The column after `text`, which starts at `col` and may span lines.
fn end_col(text: const u8[:], col: i64) -> i64 {
    var p = text.len;
    while p > 0 {
        if text[p - 1] == '\n' { return width(text[p..]); }
        p--;
    }
    return width(text, col);
}

fn is_tok(it: const Item&, kind: i64) -> bool { return it.kind == I_TOKEN && it.tok == kind; }
fn is_opener(it: const Item&) -> bool {
    return it.kind == I_TOKEN && (it.tok == T_LPAREN || it.tok == T_LBRACKET || it.tok == T_LCURLY ||
                                  (it.roles & R_ANGLE_OPEN) != 0);
}
// A `{` that opens a block, not a list.
fn is_block(it: const Item&) -> bool { return is_tok(it, T_LCURLY) && (it.roles & R_LIST) == 0; }
// The `yield` of a coroutine, a prefix operator spelled as a word.
fn prefix_word(it: const Item&) -> bool { return is_tok(it, T_IDENT) && (it.roles & R_UNARY) != 0; }

// What may end an operand. A `(`, `[` or `<` after one belongs to it.
fn operand_end(it: const Item&) -> bool {
    if prefix_word(it) { return false; }
    match it.tok {
        T_IDENT, T_INT, T_FLT, T_STR, T_TRUE, T_FALSE, T_NULL, T_SELF, T_RPAREN, T_RBRACKET, T_RCURLY,
        T_INC, T_DEC => true,
        _ => is_prim(it.tok) || (it.roles & (R_ANGLE_CLOSE | R_TYPE_POSTFIX)) != 0,
    }
}

// Whether a space goes between two tokens on one line. The first rule that
// applies decides.
fn spaced(a: const Item&, b: const Item&) -> bool {
    match b.tok {
        T_COMMA, T_SEMI, T_RPAREN, T_RBRACKET, T_INC, T_DEC, T_QUESTION => { return false; },
        _ => {},
    }
    if (b.roles & (R_TYPE_POSTFIX | R_ANGLE_CLOSE | R_GLUE_LEFT | R_GLUE)) != 0 { return false; }
    if (a.roles & (R_GLUE | R_ANGLE_OPEN | R_UNARY)) != 0 && !prefix_word(a) { return false; }
    match a.tok {
        T_LPAREN, T_LBRACKET, T_DOT, T_COLONCOLON => { return false; },
        _ => {},
    }
    if b.tok == T_LCURLY { return true; }
    if a.tok == T_LCURLY { return b.tok != T_RCURLY; }
    if b.tok == T_RCURLY { return true; }
    if b.tok == T_DOT { return !operand_end(a); }
    if b.tok == T_COLONCOLON { return a.tok != T_IDENT; }
    if b.tok == T_DOTDOT { return !operand_end(a); }
    if a.tok == T_DOTDOT && (a.roles & (R_TYPE_POSTFIX | R_GLUE)) == 0 { return false; }
    if b.tok == T_COLON { return false; }
    if b.tok == T_LPAREN { return !operand_end(a) && a.tok != T_FN; }
    if b.tok == T_LBRACKET { return !operand_end(a) && a.tok != T_REUSABLE; }
    if (b.roles & R_ANGLE_OPEN) != 0 { return !operand_end(a); }
    return true;
}

fn alone(kind: i64) -> bool {
    match kind {
        T_LPAREN, T_RPAREN, T_LBRACKET, T_RBRACKET, T_LCURLY, T_RCURLY, T_COMMA, T_SEMI, T_QUESTION,
        T_BITNOT => true,
        _ => false,
    }
}
// Whether it is plain that `a` directly before `b` still lexes as itself.
fn joins(a: const Item&, b: const Item&) -> bool {
    if alone(a.tok) || alone(b.tok) { return true; }
    return a.tok == T_IDENT && b.tok >= T_COMMA && b.tok < T_IMPORT;
}

// Whether two tokens with nothing between them, followed by `tail` where the
// next token touches `b` too, would lex as something else: `- -x` as `--x`.
fn glues(a: const u8[:], b: const u8[:], tail: const u8[:], s: u8[>..]&) -> bool {
    s.clear();
    s.append(a);
    s.append(b);
    s.append(tail);
    fn token_len(at: i64) -> i64 {
        if at >= s.len { return -1; }
        if s[at] == '/' && (peek(s, at + 1) == '/' || peek(s, at + 1) == '*') { return -1; }
        let t = scan(s, at);
        return if t.kind == T_BAD { -1 } else { t.end - at };
    }
    if token_len(0) != a.len { return true; }
    return token_len(a.len) != b.len;
}

// The tokens and comments of the text in order, brackets matched and
// trailing commas marked.
fn collect(src: const u8[:], l: const Lexed&, y: Layout&) {
    y.items.clear();
    var linestart = 0;
    // Columns are counted on from the last one asked for, since one line can
    // hold a whole table.
    var colfrom = 0;
    var colat = 0;
    var prevend = 0;
    if starts_with(src, "\xEF\xBB\xBF") { prevend = 3; linestart = 3; }
    fn column(at: i64) -> i64 {
        if colfrom < linestart || colfrom > at { colfrom = linestart; colat = 0; }
        colat = width(src[colfrom..at], colat);
        colfrom = at;
        return colat;
    }
    fn add(it: Item) {
        var item = it;
        let gap = src[prevend..it.start];
        for c, i in gap {
            if c == '\n' {
                item.nl++;
                item.space = false;
                linestart = prevend + i + 1;
            } else {
                item.space = true;
            }
        }
        if it.kind == I_LINE {
            var code = it.start;
            while code > linestart && is_blank(src[code - 1]) { code--; }
            item.oldcodeend = column(code) as i32;
        }
        item.oldcol = column(it.start) as i32;
        for i in it.start..it.end { if src[i] == '\n' { linestart = i + 1; } }
        y.items.push(item);
        prevend = it.end;
    }
    var c = 0;
    for i in 0..l.toks.len {
        while c < l.comments.len && l.comments[c].before == i {
            let m = l.comments[c];
            add(Item { start: m.start, end: m.end, kind: if m.multi { I_BLOCK } else { I_LINE } });
            c++;
        }
        let t = l.toks[i];
        if t.kind == T_EOF { break; }
        let bracket = t.kind == T_RPAREN || t.kind == T_RBRACKET || t.kind == T_RCURLY;
        add(Item {
            start:  t.start, end: t.end, tok: t.kind, roles: t.roles,
            closes: if bracket { 1 } else { t.closes },
        });
    }
    var open: i64[>..] = [];
    for i in 0..y.items.len {
        for _n in 0..y.items[i].closes as i64 {
            if open.len == 0 { break; }
            let o = open.pop();
            y.items[o].pair = i as i32;
            if y.items[i].pair < 0 { y.items[i].pair = o as i32; }
        }
        if is_opener(y.items[i]) { open.push(i); }
    }
    for o in 0..y.items.len {
        if (y.items[o].roles & R_LIST) != 0 && is_opener(y.items[o]) { trailing_comma(y, o); }
    }
}

// Marks the last element of the list `o` opens for a comma, where the closing
// bracket starts a line and the element can take one.
fn trailing_comma(y: Layout&, o: i64) {
    let c = y.items[o].pair as i64;
    if c < 0 || y.items[c].nl == 0 { return; }
    var t = c - 1;
    while t > o && y.items[t].kind != I_TOKEN { t--; }
    if t == o || is_tok(y.items[t], T_COMMA) || is_tok(y.items[t], T_BREAK) { return; }
    // The `..` that ends an initializer list takes none.
    if is_tok(y.items[t], T_DOTDOT) && (y.items[t].roles & R_TYPE_POSTFIX) == 0 && is_tok(y.items[o], T_LCURLY) {
        return;
    }
    // After a bare `return` it would announce another value.
    var k = t;
    while k > o {
        let it = y.items[k];
        if it.kind == I_TOKEN {
            if it.closes > 0 && it.pair >= o { k = it.pair as i64 - 1; continue; }
            if it.tok == T_COMMA { break; }
            if it.tok == T_RETURN { return; }
        }
        k--;
    }
    y.items[t].comma = true;
}

// Appends the multi-line string or block comment `text` with the lines after
// its first moved `delta` columns, and returns the move made: 0 where a line
// does not start with that many spaces, or a string's value would change. A
// comment's lines lose their trailing whitespace.
fn shift(text: const u8[:], delta: i64, comment: bool, out: u8[>..]&) -> i64 {
    fn copy(by: i64) -> bool {
        var at = 0;
        var first = true;
        while at <= text.len {
            var e = at;
            while e < text.len && text[e] != '\n' { e++; }
            var line = text[at..e];
            if comment { while line.len > 0 && is_blank(line[line.len - 1]) { line .= line[..line.len - 1]; } }
            if !first {
                out.push('\n');
                if line.len > 0 && by > 0 {
                    for _i in 0..by { out.push(' '); }
                } else if line.len > 0 && by < 0 {
                    var lead = 0;
                    var blank = true;
                    while lead < line.len && line[lead] == ' ' { lead++; }
                    for ch in line { if ch != ' ' && ch != '\t' { blank = false; } }
                    if lead >= -by { line .= line[-by..]; }
                    else if blank { line .= line[min(-by, line.len)..]; }
                    else { return false; }
                }
            }
            out.append(line);
            first = false;
            at = e + 1;
        }
        return true;
    }
    let before = out.len;
    if delta != 0 && copy(delta) {
        if comment || same_value(text, out[before..]) { return delta; }
    }
    out.resize(before, 0);
    copy(0);
    return 0;
}

// Whether two spellings of a multi-line string have one value.
fn same_value(a: const u8[:], b: const u8[:]) -> bool {
    let s = scan(b, 0);
    if s.kind != T_STR || s.end != b.len { return false; }
    var va: u8[>..] = [];
    var vb: u8[>..] = [];
    raw_value(a, va);
    raw_value(b, vb);
    return va == vb;
}

fn declares(it: const Item&) -> bool {
    if it.kind != I_TOKEN { return false; }
    match it.tok {
        T_EXPORT, T_LET, T_VAR, T_CONST, T_EXTERN, T_PAD => true,
        _ => false,
    }
}

// Finds the type and `=` of a line that starts at item `first`, ends before
// `end` and declares a name with its type.
fn find_cells(y: const Layout&, first: i64, end: i64, line: Line&) {
    var prefix = first;
    while prefix < end && declares(y.items[prefix]) { prefix++; }
    line.first = first;
    line.prefix = prefix;
    if prefix + 2 >= end || !is_tok(y.items[prefix], T_IDENT) || !is_tok(y.items[prefix + 1], T_COLON) ||
       y.items[prefix + 2].kind != I_TOKEN {
        return;
    }
    line.typed = prefix + 2;
    var depth = 0;
    for q in prefix + 2..end {
        let it = y.items[q];
        if it.kind != I_TOKEN { return; }
        depth -= it.closes;
        if depth < 0 || it.tok == T_SEMI { return; }
        if depth == 0 && it.tok == T_ASSIGN { line.assign = q; return; }
        if is_opener(it) { depth++; }
    }
}

// Fills y.lines and y.text with the lines of the output, y.extra[k] spaces more
// before item k.
fn lay_lines(src: const u8[:], y: Layout&) {
    y.lines.clear();
    y.text.clear();
    y.open.clear();
    y.open.push(Open {});
    var havecode = false;     // A line with code came before.
    var ended = true;         // That line ended a statement or an element.
    var prevhang = false;     // The line before ended in a hanging bracket.
    var i = 0;
    while i < y.items.len {
        var j = i + 1;
        while j < y.items.len && y.items[j].nl == 0 { j++; }
        let first = y.items[i];
        var line = Line { orignl: first.nl, start: y.text.len, depth: y.open.len - 1 };
        let closer = first.closes > 0;
        if y.lines.len > 0 && !closer && !prevhang && first.nl > 1 { line.blank = 1; }
        var last = -1;        // The line's last token.
        for k in i..j { if y.items[k].kind == I_TOKEN { last = k; } }
        let hascode = last >= 0;
        let oldindent = first.oldcol as i64;
        var indent = 0;
        // An `else` continues the statement its `if` began.
        let iselse = is_tok(first, T_ELSE);
        let cont = havecode && (!ended || iselse);
        if closer {
            indent = oldindent;
            var s = y.open.len - 1;
            while s > 0 {
                if y.open[s].item == first.pair { indent = y.open[s].lineindent; break; }
                s--;
            }
        } else {
            let top = y.open.len - 1;
            let c = y.open[top];
            if cont && c.anchored && (is_block(first) || iselse) {
                // A body's `{` or an `else` on a line of its own stays where
                // it was relative to its statement.
                indent = max(0, oldindent + c.anew - c.aold);
            } else if cont && c.anchored {
                // As does a continuation, but no further left than the
                // statement.
                indent = max(oldindent + c.anew - c.aold, c.anew);
            } else if top > 0 {
                if c.hanging {
                    indent = c.lineindent + 4;
                } else {
                    // Aligned in its bracket while right of its line.
                    indent = oldindent + c.newcol - c.oldcol;
                    if indent <= c.lineindent { indent = c.lineindent + 4; }
                }
            }
            if !cont && hascode {
                y.open[top].anchored = true;
                y.open[top].aold = oldindent;
                y.open[top].anew = indent;
            }
        }
        indent = min(indent, MAX_INDENT);
        line.indent = indent;
        if !cont && hascode { find_cells(y, i, j, line); }
        for _s in 0..indent { y.text.push(' '); }
        var col = indent;
        var delta = indent - oldindent;
        var lowest = y.open.len;
        // A bracket opened here after one from an earlier line closed is
        // indented from where that one's line was; a body's `{` on a line
        // that continues its statement, from where the statement starts.
        var depth0 = y.open.len;
        var openindent = indent;
        let anchor = y.open[y.open.len - 1];
        let bodyindent = if !closer && cont && anchor.anchored { anchor.anew } else { indent };
        var k = i;
        while k < j {
            let it = y.items[k];
            let text = src[it.start..it.end];
            if it.kind == I_LINE && k != i { line.comment = k; break; }
            if k > i {
                let prev = y.items[k - 1];
                let both = it.kind == I_TOKEN && prev.kind == I_TOKEN;
                let wants = if both { spaced(prev, it) } else { it.space };
                var spaces = if wants { 1 } else { 0 };
                if spaces == 0 && both {
                    let tailed = k + 1 < j && y.items[k + 1].kind == I_TOKEN && !spaced(it, y.items[k + 1]);
                    if !(prev.comma || joins(prev, it)) || (tailed && !joins(it, y.items[k + 1])) {
                        let tail:   const u8[:] = if tailed { src[y.items[k + 1].start..y.items[k + 1].end] } else { "" };
                        let before: const u8[:] = if prev.comma { "," } else { src[prev.start..prev.end] };
                        if glues(before, text, tail, y.scratch) { spaces = 1; }
                    }
                }
                // A statement set off from the `;` before it by more than a
                // space keeps its column: a table of declarations.
                if it.kind == I_TOKEN && is_tok(prev, T_SEMI) && it.oldcol > prev.oldcol + 2 {
                    spaces = max(spaces, it.oldcol + delta - col);
                }
                spaces += y.extra[k];
                for _s in 0..spaces { y.text.push(' '); }
                col += spaces;
            }
            let startcol = col;
            if line.typed == k { line.typedcol = col; }
            if line.assign == k { line.assigncol = col; }
            if is_multiline(text) {
                let before = y.text.len;
                delta = shift(text, delta, it.kind != I_TOKEN, y.text);
                col = end_col(y.text[before..], col);
            } else {
                y.text.append(text);
                col = width(text, col);
            }
            if it.comma { y.text.push(','); col++; }
            if it.kind == I_TOKEN {
                for _n in 0..it.closes as i64 {
                    if y.open.len == 1 { break; }
                    if y.open.len <= depth0 {
                        openindent = y.open[y.open.len - 1].lineindent;
                        depth0 = y.open.len - 1;
                    }
                    y.open.pop();
                }
                lowest = min(lowest, y.open.len);
                if is_opener(it) {
                    let body = is_block(it);
                    y.open.push(Open {
                        item:       k, body: body, hanging: body || k == last,
                        lineindent: if body && (it.roles & R_FUNVAL) == 0 { min(openindent, bodyindent) } else { openindent },
                        oldcol:     it.oldcol, newcol: startcol,
                    });
                }
            }
            k++;
        }
        line.delta = delta;
        line.codeend = col;
        line.end = y.text.len;
        // A table's line is whole: it closes and leaves open no bracket, and
        // has no line break inside.
        if lowest < line.depth + 1 || y.open.len != line.depth + 1 || is_multiline(y.text[line.start..line.end]) {
            line.typed = -1;
            line.assign = -1;
        }
        prevhang = false;
        if hascode {
            let it = y.items[last];
            let c = y.open[y.open.len - 1];
            let nested = y.open.len > 1;
            havecode = true;
            ended = it.tok == T_SEMI || it.tok == T_RCURLY || is_opener(it) ||
                    ((it.comma || it.tok == T_COMMA) && !c.body) ||
                    (it.tok == T_FATARROW && c.body && nested);
            prevhang = is_opener(it) && nested && c.item == last && c.hanging;
        }
        y.lines.push(line);
        i = j;
    }
}

// Whether two lines of a table have one depth, indentation and keywords.
fn same_table(src: const u8[:], y: const Layout&, a: Line, b: Line) -> bool {
    if a.depth != b.depth || a.indent != b.indent || a.prefix - a.first != b.prefix - b.first { return false; }
    for n in 0..a.prefix - a.first {
        if y.items[a.first + n].tok != y.items[b.first + n].tok { return false; }
    }
    return true;
}

// Sets y.extra to line up tables: consecutive lines that declare names with
// their types put each type a space past the longest name, and each `=` in a
// run of them a space past the longest type. Returns whether any moved.
fn line_up(src: const u8[:], y: Layout&) -> bool {
    var moved = false;
    var a = 0;
    while a < y.lines.len {
        if y.lines[a].typed < 0 { a++; continue; }
        var b = a + 1;
        while b < y.lines.len && y.lines[b].typed >= 0 && y.lines[b].orignl == 1 &&
              same_table(src, y, y.lines[a], y.lines[b]) {
            b++;
        }
        if b - a >= 2 {
            var at = 0;
            for k in a..b { at = max(at, y.lines[k].typedcol); }
            for k in a..b {
                let line = y.lines[k];
                if at > line.typedcol { y.extra[line.typed] = (at - line.typedcol) as i32; moved = true; }
            }
            var c = a;
            while c < b {
                if y.lines[c].assign < 0 { c++; continue; }
                var e = c + 1;
                while e < b && y.lines[e].assign >= 0 { e++; }
                if e - c >= 2 {
                    var eq = 0;
                    for k in c..e { eq = max(eq, y.lines[k].assigncol + y.extra[y.lines[k].typed]); }
                    for k in c..e {
                        let line = y.lines[k];
                        let col = line.assigncol + y.extra[line.typed];
                        if eq > col { y.extra[line.assign] = (eq - col) as i32; moved = true; }
                    }
                }
                c = e;
            }
        }
        a = b;
    }
    return moved;
}

// Appends the formatted text of `src` to `out`: `l` holds its tokens, parsed.
fn layout(src: const u8[:], l: const Lexed&, y: Layout&, out: u8[>..]&) {
    collect(src, l, y);
    y.extra.clear();
    for _i in 0..y.items.len { y.extra.push(0); }
    lay_lines(src, y);
    if line_up(src, y) { lay_lines(src, y); }
    // A run of trailing comments that shared a column shares one still; any
    // other keeps its column, moved with its line, or one space after the
    // code where it had that.
    var a = 0;
    while a < y.lines.len {
        var b = a + 1;
        var shared = 0;
        if y.lines[a].comment >= 0 {
            let old = y.items[y.lines[a].comment].oldcol;
            while b < y.lines.len && y.lines[b].comment >= 0 && y.lines[b].orignl == 1 &&
                  y.lines[b].depth == y.lines[a].depth && y.items[y.lines[b].comment].oldcol == old {
                b++;
            }
            if b - a >= 2 {
                for k in a..b { shared = max(shared, max(old + y.lines[k].delta, y.lines[k].codeend + 1)); }
            }
        }
        for k in a..b {
            let line = y.lines[k];
            for _n in 0..line.blank { out.push('\n'); }
            out.append(y.text[line.start..line.end]);
            if line.comment >= 0 {
                let c = y.items[line.comment];
                var col = shared;
                if b - a < 2 {
                    col = if c.oldcol == c.oldcodeend + 1 { line.codeend + 1 }
                          else { max(c.oldcol + line.delta, line.codeend + 1) };
                }
                for _n in 0..max(col - line.codeend, 1) { out.push(' '); }
                out.append(src[c.start..c.end]);
            }
            out.push('\n');
        }
        a = b;
    }
}

// Whether two comments are the same but for whitespace around their lines.
fn same_comment(a: const u8[:], b: const u8[:]) -> bool {
    var p = 0;
    var q = 0;
    fn next_line(text: const u8[:], at: i64&) -> const u8[:] {
        let start = at;
        while at < text.len && text[at] != '\n' { at++; }
        let line = text[start..at];
        at++;
        var s = 0;
        var e = line.len;
        while s < e && is_blank(line[s]) { s++; }
        while e > s && is_blank(line[e - 1]) { e--; }
        return line[s..e];
    }
    while p < a.len && q < b.len {
        if next_line(a, p) != next_line(b, q) { return false; }
    }
    return p >= a.len && q >= b.len;
}

// Why `out` is not `src` formatted, or "": its tokens differ other than by a
// comma before a closing bracket, its comments other than in whitespace, or
// it parses differently.
fn check_same(src: const u8[:], a: const Lexed&, out: const u8[:], b: Lexed&, t: Tree&) -> const u8[:] {
    lex(out, b);
    parse(out, b, t);
    if b.diags.len > 0 { return "the formatted text does not parse"; }
    var i = 0;
    var j = 0;
    while i < a.toks.len && j < b.toks.len {
        let x = a.toks[i];
        let z = b.toks[j];
        let tx = src[x.start..x.end];
        let tz = out[z.start..z.end];
        let same = x.kind == z.kind && x.roles == z.roles && x.closes == z.closes &&
                   (tx == tz || (x.kind == T_STR && is_multiline(tx) && is_multiline(tz) && same_value(tx, tz)));
        if same { i++; j++; continue; }
        if z.kind == T_COMMA && j + 1 < b.toks.len && b.toks[j + 1].kind == x.kind &&
           (x.kind == T_RPAREN || x.kind == T_RBRACKET || x.kind == T_RCURLY) {
            j++;
            continue;
        }
        return "the formatted text's tokens differ from the input's";
    }
    if i < a.toks.len || j < b.toks.len { return "the formatted text's tokens differ from the input's"; }
    if a.comments.len != b.comments.len { return "the formatted text's comments differ from the input's"; }
    for n in 0..a.comments.len {
        let x = a.comments[n];
        let z = b.comments[n];
        if !same_comment(src[x.start..x.end], out[z.start..z.end]) {
            return "the formatted text's comments differ from the input's";
        }
    }
    return "";
}

// `input` without a byte order mark, and with LF for CRLF. A carriage return
// that is not part of a line break stays, for the lexer to reject.
fn normalize(input: const u8[:], out: u8[>..]&) {
    let start = if starts_with(input, "\xEF\xBB\xBF") { 3 } else { 0 };
    for i in start..input.len {
        if input[i] == '\r' && peek(input, i + 1) == '\n' && (i == start || input[i - 1] != '\r') { continue; }
        out.push(input[i]);
    }
}
