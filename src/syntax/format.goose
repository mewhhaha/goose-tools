// Layout for human review. Keep changes local to a statement or list.
// The token spacing and lexical safety rules are derived from aardappel/goose
// src/format.h (Apache-2.0, see THIRD_PARTY.md).
namespace syn;
import std;
import syntax.tokens;
import syntax.lexer;
import syntax.parser;

const I_TOKEN: u8 = 0;
const I_LINE: u8 = 1; // A `//` comment.
const I_BLOCK: u8 = 2; // A `/* */` comment.

// Lines nested deeper than this many columns move no farther right, so that
// the output stays linear in the input.
const MAX_INDENT: i64 = 256;

// Tokens and comments are immutable anchors. Only their gaps are formatted.
struct Item {
    start: i64,
    end: i64,
    nl: i32 = 0,
    kind: u8 = I_TOKEN,
    tok: u8 = 0,
    roles: u16 = 0,
    closes: u8 = 0,
    space: bool = false,
}

root struct Layout {
    items: Item[>..] = [],
    scratch: u8[>..] = [],
}

// The column `text` ends at, starting at `col`: tabs stop every four columns
// and a UTF-8 character is one column.
fn width(text: const u8[:], from: i64 = 0) -> i64 {
    var col = from;
    for c in text {
        if c == '\t' {
            col = (col / 4 + 1) * 4;
        }
        else if (c & 0xC0) != 0x80 {
            col++;
        }
    }
    return col;
}

// The column after `text`, which starts at `col` and may span lines.
fn end_col(text: const u8[:], col: i64) -> i64 {
    var p = text.len;
    while p > 0 {
        if text[p - 1] == '\n' {
            return width(text[p..]);
        }
        p--;
    }
    return width(text, col);
}

fn is_tok(it: const Item&, kind: i64) -> bool {
    return it.kind == I_TOKEN && it.tok == kind;
}

fn is_opener(it: const Item&) -> bool {
    return it.kind == I_TOKEN &&
        (it.tok == T_LPAREN ||
            it.tok == T_LBRACKET ||
            it.tok == T_LCURLY ||
            (it.roles & R_ANGLE_OPEN) != 0);
}

// A `{` that opens a block, not a list.
fn is_block(it: const Item&) -> bool {
    return is_tok(it, T_LCURLY) && (it.roles & R_LIST) == 0;
}

// The `yield` of a coroutine, a prefix operator spelled as a word.
fn prefix_word(it: const Item&) -> bool {
    return is_tok(it, T_IDENT) && (it.roles & R_UNARY) != 0;
}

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
        T_COMMA, T_SEMI, T_RPAREN, T_RBRACKET, T_INC, T_DEC, T_QUESTION => {
            return false;
        },
        _ => {},
    }
    if (b.roles & (R_TYPE_POSTFIX | R_ANGLE_CLOSE | R_GLUE_LEFT | R_GLUE)) != 0 {
        return false;
    }
    if (a.roles & (R_GLUE | R_ANGLE_OPEN | R_UNARY)) != 0 && !prefix_word(a) {
        return false;
    }
    match a.tok {
        T_LPAREN, T_LBRACKET, T_DOT, T_COLONCOLON => {
            return false;
        },
        _ => {},
    }
    if b.tok == T_LCURLY { return true; }
    if a.tok == T_LCURLY {
        return b.tok != T_RCURLY;
    }
    if b.tok == T_RCURLY { return true; }
    if b.tok == T_DOT {
        return !operand_end(a);
    }
    if b.tok == T_COLONCOLON {
        return a.tok != T_IDENT;
    }
    if b.tok == T_DOTDOT {
        return !operand_end(a);
    }
    if a.tok == T_DOTDOT && (a.roles & (R_TYPE_POSTFIX | R_GLUE)) == 0 { return false; }
    if b.tok == T_COLON { return false; }
    if b.tok == T_LPAREN {
        return !operand_end(a) && a.tok != T_FN;
    }
    if b.tok == T_LBRACKET {
        return !operand_end(a) && a.tok != T_REUSABLE;
    }
    if (b.roles & R_ANGLE_OPEN) != 0 {
        return !operand_end(a);
    }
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
fn glues(
    a: const u8[:],
    b: const u8[:],
    tail: const u8[:],
    s: u8[>..]&
) -> bool {
    s.clear();
    s.append(a);
    s.append(b);
    s.append(tail);
    fn token_len(at: i64) -> i64 {
        if at >= s.len { return -1; }
        if s[at] == '/' && (peek(s, at + 1) == '/' || peek(s, at + 1) == '*') {
            return -1;
        }
        let t = scan(s, at);
        return if t.kind == T_BAD { -1 } else { t.end - at };
    }
    if token_len(0) != a.len { return true; }
    return token_len(a.len) != b.len;
}

// The shared lexer excludes trailing blanks from line comments.
fn style_end(
    src: const u8[:],
    end: i64,
    line: bool
) -> i64 {
    var at = end;
    if line {
        while at < src.len && is_blank(src[at]) {
            at++;
        }
    }
    return at;
}

fn collect(
    src: const u8[:],
    l: const Lexed&,
    y: Layout&
) {
    y.items.clear();
    var prevend = 0;
    fn add(it: Item) {
        var item = it;
        for c in src[prevend..it.start] {
            if c == '\n' {
                item.nl++;
            }
        }
        y.items.push(item);
        prevend = it.end;
    }
    var c = 0;
    for i in 0..l.toks.len {
        while c < l.comments.len && l.comments[c].before == i {
            let m = l.comments[c];
            add(Item {
                start: m.start,
                end: style_end(src, m.end, !m.multi),
                kind: if m.multi { I_BLOCK } else { I_LINE }
            });
            c++;
        }
        let t = l.toks[i];
        if t.kind == T_EOF { break; }
        let bracket = t.kind == T_RPAREN ||
            t.kind == T_RBRACKET ||
            t.kind == T_RCURLY;
        add(Item {
            start: t.start,
            end: t.end,
            tok: t.kind,
            roles: t.roles,
            closes: if bracket { 1 } else { t.closes },
        });
    }
}

const STYLE_WIDTH: i64 = 100;
const TABLE_ROW: i64 = 8;
// Breaking a tiny group at the end of a long expression strands the
// argument or branch on a line of its own without shortening the prefix.
const MIN_WRAP: i64 = 16;

struct Group {
    width: i64 = 0,
    commas: i64 = 0,
    indent: i64 = 0,
    vertical: bool = false,
    nested: bool = false,
    statements: i64 = 0,
    table: bool = false,
    arrow: bool = false,
}

fn style_space(
    src: const u8[:],
    y: Layout&,
    i: i64
) -> bool {
    if i == 0 { return false; }
    let a = y.items[i - 1];
    let b = y.items[i];
    if a.kind != I_TOKEN || b.kind != I_TOKEN {
        if is_tok(a, T_LPAREN) || is_tok(a, T_LBRACKET) { return false; }
        return !(is_tok(b, T_RPAREN) ||
            is_tok(b, T_RBRACKET) ||
            is_tok(b, T_COMMA) ||
            is_tok(
                b,
                T_SEMI
            ));
    }
    if spaced(a, b) { return true; }
    var tail: const u8[:] = src[..0];
    if i + 1 < y.items.len {
        let z = y.items[i + 1];
        if z.kind == I_TOKEN && !spaced(b, z) {
            tail = src[z.start..z.end];
        }
    }
    if joins(a, b) && tail.len == 0 { return false; }
    return glues(
        src[a.start..a.end],
        src[b.start..b.end],
        tail,
        y.scratch
    );
}

// `input` without a byte order mark, and with LF for CRLF. A carriage return
// that is not part of a line break stays, for the lexer to reject.
fn normalize(input: const u8[:], out: u8[>..]&) {
    let start = if starts_with(input, "\xEF\xBB\xBF") { 3 } else { 0 };
    for i in start..input.len {
        if input[i] == '\r' &&
            peek(input, i + 1) == '\n' &&
            (i == start || input[i - 1] != '\r') {
            continue;
        }
        out.push(input[i]);
    }
}

// Track logical connectors in the current expression only. Each opener
// saves its parent's pending operators, so a comma inside a call cannot
// split the enclosing chain. A short parenthesized alternative stays local.
struct Clause {
    first: i64 = 0,
    column: i64 = -1,
}

fn finish_clause(
    y: Layout&,
    pending: i64[>..]&,
    clause: Clause,
    column: i64
) {
    let split = pending.len - clause.first >= 4 ||
        column - clause.column > 88;
    while pending.len > clause.first {
        let j = pending.pop();
        if split &&
            y.items[j].nl == 0 &&
            j + 1 < y.items.len &&
            y.items[j + 1].kind == I_TOKEN {
            y.items[j + 1].nl = max(y.items[j + 1].nl, 1) as i32;
        }
    }
}

// One flat width counter and two stacks keep nested conditions linear.
// Count canonical spaces so reindentation cannot affect a break decision.
fn clauses(src: const u8[:], y: Layout&) {
    var stack: Clause[>..] = [];
    var pending: i64[>..] = [];
    stack.push(Clause {});
    var flat = 0;
    for i in y.items.len {
        let space = style_space(src, y, i);
        y.items[i].space = space;
        let it = y.items[i];
        if it.kind != I_TOKEN { continue; }
        for _ in it.closes as i64 {
            if stack.len <= 1 { break; }
            finish_clause(
                y,
                pending,
                stack.pop(),
                flat
            );
        }
        let top = stack.len - 1;
        let before = flat;
        if space {
            flat++;
        }
        if stack[top].column < 0 {
            stack[top].column = flat;
        }
        if it.tok == T_SEMI ||
            it.tok == T_COMMA ||
            it.tok == T_LCURLY ||
            it.tok == T_RCURLY ||
            it.tok == T_FATARROW {
            finish_clause(
                y,
                pending,
                stack[top],
                before
            );
            stack[top] = Clause { first: pending.len };
        } else if it.tok == T_ANDAND || it.tok == T_OROR {
            pending.push(i);
        }
        flat += width(src[it.start..it.end]);
        if is_opener(it) {
            stack.push(Clause { first: pending.len });
        }
    }
    while stack.len > 0 {
        finish_clause(
            y,
            pending,
            stack.pop(),
            flat
        );
    }
}

// Dense numeric tables keep up to eight values on a row. Check only
// the list's own items. A comment, operator or nested expression opts
// the whole list out at its first nonliteral token.
fn plain_numbers(y: const Layout&, start: i64, end: i64) -> bool {
    var count = 0;
    for i in start + 1..end {
        let it = y.items[i];
        if is_tok(it, T_COMMA) { continue; }
        if !is_tok(it, T_INT) && !is_tok(it, T_FLT) { return false; }
        count++;
    }
    return count >= TABLE_ROW;
}

// Measure each list once. Count only its own separators. A single argument
// can hug a multiline child, e.g. draw(Rect { ... }), without extra lines.
fn measure(
    src: const u8[:],
    y: Layout&,
    groups: Group[>..]&
) {
    var stack: i64[>..] = [];
    var flat = 0;
    groups.resize(y.items.len, Group {});
    clauses(src, y);
    for i in y.items.len {
        let it = y.items[i];
        let text = src[it.start..it.end];
        if it.space {
            flat++;
        }
        let start = flat;
        flat += width(text);
        if stack.len > 0 {
            let top = stack[stack.len - 1];
            if it.nl > 0 || is_multiline(text) {
                groups[top].vertical = true;
            }
            if is_tok(it, T_COMMA) {
                groups[top].commas++;
            }
            if is_tok(it, T_FATARROW) {
                groups[top].arrow = true;
            }
            if (it.roles & R_STATEMENT) != 0 {
                groups[top].statements++;
            }
        }
        for _ in it.closes as i64 {
            if stack.len == 0 { break; }
            let o = stack.pop();
            let open = y.items[o];
            var g = groups[o];
            let list = (open.roles & R_LIST) != 0;
            let body = is_block(open);
            var last = i - 1;
            while last > o && y.items[last].kind != I_TOKEN {
                last--;
            }
            let trailing = is_tok(y.items[last], T_COMMA);
            let short_body = (open.roles & R_CONTROL) != 0 &&
                g.statements == 1 &&
                !g.nested &&
                flat - g.width <= 36;
            // Put a short call or literal on one line. Keep declarations
            // easier to scan by limiting the number of named parameters.
            let many = g.commas >= (if (open.roles & R_PARAMS) != 0 { 5 } else { 8 });
            let fields = (open.roles & R_FIELDS) != 0;
            g.table = open.tok == T_LBRACKET &&
                list &&
                g.commas >= TABLE_ROW - 1 &&
                plain_numbers(y, o, i);
            if i > o + 1 &&
                (body &&
                    !short_body ||
                    (open.roles & R_ARMS) != 0 ||
                    list &&
                    (g.table ||
                        many ||
                        fields ||
                        trailing ||
                        g.nested &&
                        g.commas > 0)) {
                g.vertical = true;
            }
            if stack.len > 0 && (g.vertical || g.nested) {
                groups[stack[stack.len - 1]].nested = true;
            }
            if !list && !body {
                g.vertical = false;
            }
            g.width = if (list ||
                short_body) &&
                !g.nested &&
                i > o + 1 { flat - g.width } else { 0 };
            groups[o] = g;
        }
        if is_opener(it) {
            groups[i].width = start;
            stack.push(i);
        }
    }
}

fn major_decl(t: i64) -> bool {
    return t == T_FN ||
        t == T_STRUCT ||
        t == T_ENUM ||
        t == T_THREAD_FN ||
        t == T_RECURSIVE ||
        t == T_EXPORT ||
        t == T_SIMD ||
        t == T_EXTERN ||
        t == T_IDENT;
}

// Keep source line breaks except for a detached global terminator.
// No padding depends on neighboring identifiers, type widths or comments.
fn layout(
    src: const u8[:],
    l: const Lexed&,
    y: Layout&,
    out: u8[>..]&
) {
    collect(src, l, y);
    var groups: Group[>..] = [];
    measure(src, y, groups);
    var stack: i64[>..] = [];
    var col = 0;
    var indent = 0;
    var last = -1;
    var declaration = -1;
    var row = 0;
    for it, i in y.items {
        var close = -1;
        for _ in it.closes as i64 {
            if stack.len > 0 {
                close = stack.pop();
            }
        }
        let top = if stack.len > 0 { stack[stack.len - 1] } else { -1 };
        let base = if top >= 0 {
            groups[top].indent + 4
        } else { 0 };
        var lines = min(it.nl, 2);
        var continuation = false;
        if last >= 0 && it.kind == I_TOKEN {
            let prev = y.items[last];
            let vertical = top >= 0 && groups[top].vertical;
            let list = top >= 0 &&
                (y.items[top].roles & (R_LIST | R_ARMS)) == R_LIST;
            let header = top >= 0 &&
                (y.items[top].roles & R_FUNVAL) != 0 &&
                groups[top].arrow;
            let first = top == last && !header;
            let entry = list &&
                prev.tok == T_COMMA ||
                (it.roles & (R_ARM | R_STATEMENT)) != 0;
            // The closing brace of a global initializer may be followed
            // by a field, operator, else or semicolon in the same expression.
            let boundary = (it.roles & R_DECLARATION) != 0;
            // A plain table cannot contain a group, so one counter
            // suffices. Honor existing row breaks without shifting later
            // values when an earlier row gains a member.
            if close < 0 && vertical && groups[top].table && it.tok != T_COMMA {
                if first || row >= TABLE_ROW || col + 2 + width(src[it.start..it.end]) > STYLE_WIDTH {
                    lines = max(lines, 1);
                }
                row = if lines > 0 { 1 } else { row + 1 };
            }
            else if close >= 0 && groups[close].vertical {
                lines = 1;
            }
            else if close < 0 && vertical && first {
                lines = 1;
            }
            else if boundary ||
                close < 0 &&
                vertical &&
                (entry ||
                    prev.tok == T_SEMI) {
                lines = max(lines, 1);
            }
            else if lines > 0 &&
                close < 0 &&
                !is_opener(prev) &&
                prev.tok != T_COMMA &&
                prev.tok != T_RCURLY &&
                prev.tok != T_FATARROW &&
                !is_block(it) &&
                it.tok != T_ELSE {
                // A grouping parenthesis already contributed one level.
                // A list item or a block condition still needs its own.
                let grouped = top >= 0 && is_tok(y.items[top], T_LPAREN) && !list;
                continuation = !grouped;
            }
            // Contiguous host imports form one list. Do not insert a
            // spacer for every symbol, or remove an intentional group break.
            let adjacent_externs = declaration == T_EXTERN &&
                it.tok == T_EXTERN &&
                prev.tok == T_SEMI;
            if boundary &&
                !adjacent_externs &&
                last == i - 1 &&
                (major_decl(it.tok) ||
                    prev.tok == T_RCURLY) {
                lines = 2;
            }
            if boundary {
                declaration = it.tok;
            }
            // Reattach a lone terminator without crossing or moving a comment.
            if top < 0 &&
                prev.tok == T_RCURLY &&
                it.tok == T_SEMI &&
                last == i - 1 &&
                (i + 1 == y.items.len || y.items[i + 1].kind == I_TOKEN || y.items[i + 1].nl > 0) {
                lines = 0;
            }
            // Preserve documentation adjacency and blank lines around comments.
            if last < i - 1 && it.nl > 0 {
                lines = min(it.nl, 2);
            }
        }
        if i > 0 &&
            top < 0 &&
            it.kind == I_LINE &&
            lines == 1 &&
            is_tok(y.items[i - 1], T_RCURLY) {
            lines = 2;
        }
        if i > 0 && lines > 0 {
            for _ in lines {
                out.push('\n');
            }
            indent = if close >= 0 { groups[close].indent } else {
                base + (if continuation { 4 } else { 0 })
            };
            indent = min(indent, MAX_INDENT);
            for _ in indent {
                out.push(' ');
            }
            col = indent;
        } else if i > 0 && it.space {
            out.push(' ');
            col++;
        }
        if is_opener(it) {
            groups[i].indent = if is_block(it) {
                min(base, MAX_INDENT)
            } else { indent };
            if groups[i].width > MIN_WRAP && col + groups[i].width > STYLE_WIDTH {
                groups[i].vertical = true;
            }
            stack.push(i);
        }
        let token = src[it.start..it.end];
        out.append(token);
        col = end_col(token, col);
        if it.kind == I_TOKEN {
            if last < 0 {
                declaration = it.tok;
            }
            last = i;
        }
    }
    if out.len > 0 {
        out.push('\n');
    }
}

// Reparse before any write. Every token, comment, structural role and
// matched closing bracket must survive, including multiline string bytes.
fn check_same(
    src: const u8[:],
    a: const Lexed&,
    out: const u8[:],
    b: Lexed&,
    t: Tree&,
    why: u8[>..]&
) {
    lex(out, b);
    parse(out, b, t);
    if b.diags.len > 0 {
        format(why, "output does not parse at byte ", b.diags[0].start);
        return;
    }
    if a.toks.len != b.toks.len {
        why.append("layout changed token count");
        return;
    }
    if a.comments.len != b.comments.len {
        why.append("layout changed comment count");
        return;
    }
    for x, i in a.toks {
        let z = b.toks[i];
        if x.kind != z.kind ||
            x.roles != z.roles ||
            x.closes != z.closes ||
            src[x.start..x.end] != out[z.start..z.end] {
            format(why, "layout changed token or role at input byte ", x.start);
            return;
        }
    }
    for x, i in a.comments {
        let z = b.comments[i];
        let original = src[x.start..style_end(src, x.end, !x.multi)];
        let rendered = out[z.start..style_end(out, z.end, !z.multi)];
        if x.before != z.before || original != rendered {
            format(why, "layout changed comment at input byte ", x.start);
            return;
        }
    }
}
