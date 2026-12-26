// The parser: what a token's kind does not say about it, which the formatter
// needs (its roles), and the declarations of a file, which an editor lists.
// It follows the reference parser (aardappel/goose src/parser.h) construct by
// construct and builds no tree. Checks that need names or types are the
// compiler's.
//
// An error ends the statement or declaration it is in: from there every token
// reads as T_EOF, which ends each loop below, until resync finds the next one.
namespace syn;
import std;
import syntax.tokens;
import syntax.lexer;

// Roles of a token (Tok.roles).
const R_ANGLE_OPEN: u16 = 1; // `<` opening a generic list.
const R_ANGLE_CLOSE: u16 = 2; // `>` closing one; twice for a `>>` closing two.
const R_GLUE: u16 = 4; // `>`, `..` and `<` inside `[>..<]`.
const R_TYPE_POSTFIX: u16 = 8; // `&`, `?` and `..` after a type.
const R_UNARY: u16 = 16; // A prefix operator, `yield` among them.
const R_GLUE_LEFT: u16 = 32; // The `!` of `as!`.
const R_LIST: u16 = 64; // A bracket whose list may end in a comma.
const R_FUNVAL: u16 = 128; // The `{` of a trailing block.

// Layout boundaries are recorded by the parser, including during tentative
// parses. Backtracking discards them along with the other roles.
const R_STATEMENT: u16 = 256;
const R_ARMS: u16 = 512;
const R_ARM: u16 = 1024;
const R_FIELDS: u16 = 2048;
const R_PARAMS: u16 = 4096;
const R_CONTROL: u16 = 8192; // The body of an if, else or loop.
const R_DECLARATION: u16 = 16384; // First token of a top-level declaration.

const D_FUNCTION: u8 = 0;
const D_STRUCT: u8 = 1;
const D_ENUM: u8 = 2;
const D_ALIAS: u8 = 3;
const D_GLOBAL: u8 = 4;
const D_NAMESPACE: u8 = 5;
const D_FIELD: u8 = 6;
const D_VARIANT: u8 = 7;
const D_IMPORT: u8 = 8;

// A declaration, by its tokens: its name, its first and last, and the last
// of its header (what comes before a body or an initializer). `parent` is the
// declaration it is a member of, or -1.
struct Decl {
    kind: u8,
    name: i32,
    first: i32,
    last: i32,
    header: i32,
    parent: i32
}

struct Role {
    tok: i32,
    role: u16
}

root struct Tree {
    roles: Role[>..] = [],
    decls: Decl[>..] = [],
}

struct Parser {
    l: Lexed&,
    src: const u8[:],
    t: Tree&,
    at: i64 = 0,
    half: bool = false, // The first `>` of the current `>>` is taken.
    failed: bool = false,
    errat: i64 = 0, // The token the error is at.
    tentative: i64 = 0, // Errors backtrack and are not reported.
    ended: bool = false, // Recovery reached the end of the file.
    // No struct literal or trailing block here: a condition's `{` is a body.
    nostruct: bool = false,
    constcond: bool = false, // In a `const if` or `const assert` condition.
    onspine: bool = false, // On the spine of a statement's expression,
    blockend: bool = false, // which a construct ending in a block ends.
    coro: bool = false, // In the body of a `coro fn`.
    yieldvalue: bool = false, // In a `yield`'s value, where `as` is its own.
    forbind: bool = false, // In a `for` binding's type, where `in` is the loop's.
    parent: i32 = -1,
    depth: i64 = 0, // Of the calls that `deeper` counts.
}

// What an expression was, for the few rules that ask.
const E_PLAIN: i64 = 0;
const E_NAME: i64 = 1; // A name alone.
const E_OPEN: i64 = 2; // Ends in a `return` or `break` that would take a comma's value.

inline fn tok(p: const Parser&) -> i64 {
    if p.failed { return T_EOF; }
    if p.half { return T_GT; }
    return p.l.toks[p.at].kind;
}

inline fn ahead(p: const Parser&, n: i64) -> i64 {
    if p.failed || p.at + n >= p.l.toks.len { return T_EOF; }
    return p.l.toks[p.at + n].kind;
}

fn text_at(p: const Parser&, i: i64) -> const u8[:] {
    if i >= p.l.toks.len { return ""; }
    let t = p.l.toks[i];
    return p.src[t.start..t.end];
}

fn at_word(p: const Parser&, word: const u8[:]) -> bool {
    return tok(p) == T_IDENT && text_at(p, p.at) == word;
}

inline fn advance(p: Parser&) {
    if p.failed { return; }
    p.half = false;
    if p.at + 1 < p.l.toks.len {
        p.at++;
    }
}

fn role(p: Parser&, r: u16) {
    if !p.failed {
        p.t.roles.push(Role {
            tok: p.at as i32,
            role: r
        });
    }
}

fn role_at(
    p: Parser&,
    i: i64,
    r: u16
) {
    if !p.failed {
        p.t.roles.push(Role {
            tok: i as i32,
            role: r
        });
    }
}

fn fail(p: Parser&, message: const u8[:]) {
    if p.failed { return; }
    p.failed = true;
    p.errat = p.at;
    // The lexer reported the text it rejected.
    if p.tentative > 0 || p.l.toks[p.at].kind == T_BAD { return; }
    let t = p.l.toks[p.at];
    report(
        p.l,
        t.start,
        t.end,
        message
    );
}

fn expected(
    p: Parser&,
    what: const u8[:],
    context: const u8[:]
) {
    if p.failed { return; }
    var m: u8[>..] = [];
    m.append("expected ");
    m.append(what);
    m.append(" in ");
    m.append(context);
    m.append(", found ");
    let k = tok(p);
    if k == T_IDENT || k == T_INT || k == T_FLT {
        m.push('\'');
        m.append(text_at(p, p.at));
        m.push('\'');
    } else if k == T_EOF || k == T_STR {
        m.append(token_name(k));
    } else {
        m.push('\'');
        m.append(token_name(k));
        m.push('\'');
    }
    fail(p, m);
}

fn accept(p: Parser&, kind: i64) -> bool {
    if tok(p) != kind || p.failed { return false; }
    advance(p);
    return true;
}

fn expect(
    p: Parser&,
    kind: i64,
    context: const u8[:]
) {
    if p.failed { return; }
    if tok(p) != kind {
        var quoted: u8[>..] = [];
        quoted.push('\'');
        quoted.append(token_name(kind));
        quoted.push('\'');
        expected(p, quoted, context);
        return;
    }
    advance(p);
}

fn name(p: Parser&, context: const u8[:]) {
    if tok(p) != T_IDENT {
        expected(p, "a name", context);
        return;
    }
    advance(p);
}

// A bracket of a list that may end in a comma.
fn open_list(
    p: Parser&,
    kind: i64,
    context: const u8[:]
) {
    if tok(p) == kind {
        role(p, R_LIST);
    }
    expect(p, kind, context);
}

fn open_angle(p: Parser&, context: const u8[:]) {
    if tok(p) == T_LT {
        role(p, R_ANGLE_OPEN);
    }
    expect(p, T_LT, context);
}

fn at_close_angle(p: const Parser&) -> bool {
    return tok(p) == T_GT || tok(p) == T_SHR;
}

fn close_angle(p: Parser&, context: const u8[:]) {
    if at_close_angle(p) {
        role(p, R_ANGLE_CLOSE);
    }
    if tok(p) == T_SHR {
        p.half = true;
        return;
    }
    expect(p, T_GT, context);
}

// Where to return to from a tentative parse.
struct Mark {
    at: i64,
    half: bool,
    roles: i64,
    decls: i64,
    failed: bool
}

fn mark(p: const Parser&) -> Mark {
    return Mark {
        at: p.at,
        half: p.half,
        roles: p.t.roles.len,
        decls: p.t.decls.len,
        failed: p.failed
    };
}

fn backtrack(p: Parser&, m: Mark) {
    p.at = m.at;
    p.half = m.half;
    p.failed = m.failed;
    p.t.roles.resize(
        m.roles,
        Role {
            tok: 0,
            role: 0
        }
    );
    p.t.decls.resize(
        m.decls,
        Decl {
            kind: 0,
            name: 0,
            first: 0,
            last: 0,
            header: 0,
            parent: 0
        }
    );
}

// The state of an expression's surroundings. Operands, arguments and
// bracketed positions leave a statement's spine.
struct Context {
    nostruct: bool,
    onspine: bool,
    blockend: bool,
    yieldvalue: bool,
    constcond: bool
}

fn enter(p: Parser&, nostruct: bool) -> Context {
    let c = Context {
        nostruct: p.nostruct,
        onspine: p.onspine,
        blockend: p.blockend,
        yieldvalue: p.yieldvalue,
        constcond: p.constcond,
    };
    p.nostruct = nostruct;
    p.onspine = false;
    p.blockend = false;
    return c;
}

// As enter, inside a bracket.
fn enter_bracket(p: Parser&) -> Context {
    let c = enter(p, false);
    p.yieldvalue = false;
    return c;
}

fn leave(p: Parser&, c: Context) {
    p.nostruct = c.nostruct;
    p.onspine = c.onspine;
    p.blockend = c.blockend;
    p.yieldvalue = c.yieldvalue;
    p.constcond = c.constcond;
}

// How deep the calls below may nest. It keeps their stack use, at most 700
// bytes a level, well inside the usual 8 MB.
const DEPTH_LIMIT: i64 = 4000;

fn deeper(p: Parser&) -> bool {
    if p.depth >= DEPTH_LIMIT {
        fail(p, "nested too deeply");
        return false;
    }
    p.depth++;
    return true;
}

// ---- Declarations found ----

fn add_decl(
    p: Parser&,
    kind: u8,
    first: i64,
    named: i64
) -> i64 {
    if p.failed { return -1; }
    p.t.decls.push(Decl {
        kind: kind,
        name: named as i32,
        first: first as i32,
        last: named as i32,
        header: named as i32,
        parent: p.parent,
    });
    return p.t.decls.len - 1;
}

// The last token parsed.
fn last_token(p: const Parser&) -> i64 {
    let at = if p.failed { p.errat } else { p.at };
    return max(at - 1, 0);
}

fn end_header(p: Parser&, d: i64) {
    if d >= 0 {
        p.t.decls[d].header = last_token(p) as i32;
    }
}

fn end_decl(p: Parser&, d: i64) {
    if d >= 0 {
        p.t.decls[d].last = max(last_token(p), p.t.decls[d].name) as i32;
    }
}

// ---- Contextual keywords ----

fn starts_fn(kind: i64) -> bool {
    return kind == T_FN ||
        kind == T_RECURSIVE ||
        kind == T_THREAD_FN ||
        kind == T_SIMD ||
        kind == T_EXTERN ||
        kind == T_EXPORT ||
        kind == T_IDENT;
}

fn starts_type(kind: i64) -> bool {
    return kind == T_IDENT ||
        kind == T_CONST ||
        kind == T_COLONCOLON ||
        is_prim(kind);
}

fn at_inline(p: const Parser&) -> bool {
    if !at_word(p, "inline") { return false; }
    let next = ahead(p, 1);
    return next == T_FN ||
        next == T_RECURSIVE ||
        next == T_THREAD_FN ||
        next == T_IDENT;
}

fn at_checkfree(p: const Parser&) -> bool {
    return at_word(p, "checkfree") && starts_fn(ahead(p, 1));
}

fn at_trusted(p: const Parser&) -> bool {
    return at_word(p, "trusted") && starts_fn(ahead(p, 1));
}

fn at_coro(p: const Parser&) -> bool {
    return at_word(p, "coro") && ahead(p, 1) == T_FN;
}

fn at_pure(p: const Parser&) -> bool {
    return at_word(p, "pure") && ahead(p, 1) == T_FN;
}

fn at_deprecated(p: const Parser&) -> bool {
    if !at_word(p, "deprecated") { return false; }
    let i = if ahead(p, 1) == T_STR { 2 } else { 1 };
    let kind = ahead(p, i);
    if kind != T_IDENT {
        return starts_fn(kind);
    }
    let word = text_at(p, p.at + i);
    return word == "inline" ||
        word == "checkfree" ||
        word == "trusted" ||
        word == "coro";
}

fn at_modifier(p: const Parser&) -> bool {
    if tok(p) != T_IDENT { return false; }
    return at_inline(p) ||
        at_checkfree(p) ||
        at_deprecated(p) ||
        at_trusted(p) ||
        at_coro(p) ||
        at_pure(p);
}

fn at_par(p: const Parser&) -> bool {
    return at_word(p, "par") &&
        (ahead(p, 1) == T_FOR || ahead(p, 1) == T_SIMD);
}

fn at_reduce(p: const Parser&) -> bool {
    if !at_word(p, "reduce") { return false; }
    let next = ahead(p, 1);
    return next == T_VAR || next == T_LET || next == T_CONST;
}

fn at_yield(p: const Parser&) -> bool {
    return p.coro && at_word(p, "yield");
}

fn at_return_from(p: const Parser&) -> bool {
    return at_word(p, "from") &&
        (ahead(p, 1) == T_IDENT || ahead(p, 1) == T_COLONCOLON);
}

// ---- Recovery ----

// Whether the token can only begin a statement, or at the top level a
// declaration.
fn starts_next(p: const Parser&, declaration: bool) -> bool {
    match tok(p) {
        T_LET, T_VAR, T_CONST, T_REUSABLE, T_RECURSIVE, T_THREAD_FN, T_EXTERN, T_EXPORT, T_SIMD => true,
        T_FN => ahead(p, 1) == T_IDENT || ahead(p, 1) == T_COLONCOLON,
        T_IMPORT, T_NAMESPACE, T_STRUCT, T_ENUM, T_TYPE => declaration,
        T_IF, T_MATCH, T_LOOP, T_WHILE, T_FOR, T_GUARD, T_DEFER, T_RETURN, T_BREAK, T_CONTINUE => !declaration,
        _ => at_modifier(p) || at_par(p) || at_reduce(p),
    }
}

// Skips the rest of the statement or declaration that began at token `first`
// and failed. Returns whether the block around it ended too.
fn resync(
    p: Parser&,
    declaration: bool,
    first: i64
) -> bool {
    p.failed = false;
    p.half = false;
    p.at = p.errat;
    // The braces open, those the statement opened before its error included.
    var depth = 0;
    for i in first..p.at {
        let k = p.l.toks[i].kind;
        if k == T_LCURLY {
            depth++;
        }
        if k == T_RCURLY && depth > 0 {
            depth--;
        }
    }
    loop {
        let k = tok(p);
        if k == T_EOF {
            p.ended = true;
            return true;
        }
        if k == T_SEMI && depth == 0 {
            advance(p);
            return false;
        }
        if k == T_LCURLY {
            depth++;
        }
        if k == T_RCURLY {
            if depth == 0 {
                advance(p);
                if !declaration { return true; }
                continue;
            }
            depth--;
            if depth == 0 {
                advance(p);
                return false;
            }
        }
        if depth == 0 && p.at != first && starts_next(p, declaration) { return false; }
        advance(p);
    }
}

// ---- Names and types ----

fn qualified_name(p: Parser&, context: const u8[:]) {
    if accept(p, T_COLONCOLON) {
        name(p, context);
        return;
    }
    name(p, context);
    if accept(p, T_COLONCOLON) {
        name(p, context);
    }
}

fn storage_name(p: Parser&, context: const u8[:]) {
    qualified_name(p, context);
    while accept(p, T_DOT) {
        name(p, context);
    }
}

// A declaration's name, which may place it in a namespace. Returns the token
// of the name itself.
fn decl_name(p: Parser&, context: const u8[:]) -> i64 {
    qualified_name(p, context);
    return last_token(p);
}

fn length_storage(p: Parser&, context: const u8[:]) {
    match tok(p) {
        T_U8, T_U16, T_U32, T_U64, T_VARINT => advance(p),
        _ => expected(p, "an unsigned integer type or varint", context),
    }
}

recursive fn parse_type(p: Parser&) {
    if !deeper(p) { return; }
    type_inner(p);
    p.depth--;
}

recursive fn type_inner(p: Parser&) {
    if at_word(p, "linear") &&
        (starts_type(ahead(p, 1)) || ahead(p, 1) == T_LPAREN) {
        advance(p);
    }
    accept(p, T_CONST);
    // Only a named type has a variable mode; `x as i64..n` is a range.
    var named = tok(p) == T_IDENT || tok(p) == T_COLONCOLON;
    type_primary(p);
    loop {
        if tok(p) == T_DOTDOT && !named { return; }
        named = false;
        match tok(p) {
            T_LBRACKET => {
                advance(p);
                if accept(p, T_COLON) {
                    expect(p, T_RBRACKET, "slice type");
                    continue;
                }
                if accept(p, T_RBRACKET) { continue; }
                if accept(p, T_DOTDOT) {
                    if tok(p) != T_RBRACKET {
                        type_size(p);
                    }
                } else if tok(p) == T_GT {
                    role(p, R_GLUE);
                    advance(p);
                    if tok(p) == T_DOTDOT {
                        role(p, R_GLUE);
                    }
                    expect(p, T_DOTDOT, "resizable array type");
                    if tok(p) == T_LT {
                        role(p, R_GLUE);
                    }
                    accept(p, T_LT);
                } else if is_prim(tok(p)) {
                    length_storage(p, "array length type");
                } else {
                    type_size(p);
                }
                expect(p, T_RBRACKET, "array type");
            },
            T_BITAND => {
                role(p, R_TYPE_POSTFIX);
                advance(p);
                if tok(p) == T_LT {
                    open_angle(p, "relative reference width");
                    length_storage(p, "relative reference width");
                    if accept(p, T_IN) {
                        storage_name(p, "relative reference pool");
                    }
                    close_angle(p, "relative reference width");
                }
            },
            T_QUESTION, T_DOTDOT => {
                role(p, R_TYPE_POSTFIX);
                advance(p);
            },
            T_DOT => {
                advance(p);
                name(p, "variant type");
            },
            _ => {
                return;
            },
        }
    }
}

recursive fn type_size(p: Parser&) {
    let c = enter(p, false);
    parse_expr(p);
    leave(p, c);
}

recursive fn type_primary(p: Parser&) {
    let kind = tok(p);
    if is_prim(kind) {
        advance(p);
        let upto = at_word(p, "upto");
        if kind >= T_I8 &&
            kind <= T_U64 &&
            !p.forbind &&
            (tok(p) == T_IN ||
                upto) {
            advance(p);
            storage_name(p, if upto { "bound type" } else { "index type" });
            let next = tok(p);
            if next == T_LBRACKET ||
                next == T_BITAND ||
                next == T_QUESTION ||
                next == T_DOTDOT ||
                next == T_DOT {
                fail(p, "an index type takes no postfix: put it in parentheses");
            }
        }
        return;
    }
    match kind {
        T_IDENT, T_COLONCOLON => {
            qualified_name(p, "type");
            if tok(p) == T_LT {
                open_angle(p, "type argument list");
                loop {
                    parse_type(p);
                    if !accept(p, T_COMMA) || at_close_angle(p) { break; }
                }
                close_angle(p, "type argument list");
            }
        },
        T_FN => {
            advance(p);
            if tok(p) != T_LPAREN { return; }
            type_list(p, "function type");
            if accept(p, T_ARROW) {
                if tok(p) == T_LPAREN {
                    type_list(p, "function type return list");
                }
                else {
                    parse_type(p);
                }
            }
        },
        T_LPAREN => {
            advance(p);
            let was = p.forbind;
            p.forbind = false;
            parse_type(p);
            p.forbind = was;
            expect(p, T_RPAREN, "parenthesized type");
        },
        _ => expected(p, "a type", "this position"),
    }
}

recursive fn type_list(p: Parser&, context: const u8[:]) {
    open_list(p, T_LPAREN, context);
    while tok(p) != T_RPAREN && !p.failed {
        parse_type(p);
        if !accept(p, T_COMMA) { break; }
    }
    expect(p, T_RPAREN, context);
}

// ---- Expressions ----

recursive fn parse_expr(p: Parser&) -> i64 {
    if !deeper(p) { return E_PLAIN; }
    let result = expr_inner(p);
    p.depth--;
    return result;
}

recursive fn expr_inner(p: Parser&) -> i64 {
    if at_yield(p) {
        parse_yield(p);
        return E_PLAIN;
    }
    if at_par(p) || (tok(p) == T_SIMD && ahead(p, 1) == T_FOR) {
        if at_par(p) {
            advance(p);
        }
        accept(p, T_SIMD);
        if tok(p) != T_FOR {
            expected(p, "'for'", "a simd loop");
            return E_PLAIN;
        }
        parse_for(p);
        if p.onspine {
            p.blockend = true;
        }
        return E_PLAIN;
    }
    match tok(p) {
        T_IF => parse_if(p),
        T_MATCH => parse_match(p),
        T_BLOCK => {
            advance(p);
            parse_block(p, "block expression");
        },
        T_LCURLY => parse_block(p, "block"),
        T_WHILE => {
            advance(p);
            scrutinee(p);
            role(p, R_CONTROL);
            parse_block(p, "while body");
        },
        T_LOOP => {
            advance(p);
            role(p, R_CONTROL);
            parse_block(p, "loop body");
        },
        T_FOR => parse_for(p),
        T_GUARD => {
            fail(p, "guard is a statement: it guards the rest of the block it is in");
        },
        T_DEFER => {
            fail(
                p,
                "defer is a statement: it runs its body when the block it is in ends"
            );
        },
        T_RETURN => {
            advance(p);
            let c = enter(p, p.nostruct);
            if tok(p) != T_SEMI && tok(p) != T_RCURLY && !at_return_from(p) {
                loop {
                    parse_expr(p);
                    if !accept(p, T_COMMA) { break; }
                }
            }
            var kind = E_OPEN;
            if at_return_from(p) {
                advance(p);
                qualified_name(p, "return from");
                kind = E_PLAIN;
            }
            leave(p, c);
            return kind;
        },
        T_BREAK => {
            advance(p);
            let c = enter(p, p.nostruct);
            let kind = if tok(p) != T_SEMI && tok(p) != T_RCURLY { parse_expr(p) } else {
                E_OPEN
            };
            leave(p, c);
            return kind & E_OPEN;
        },
        T_CONTINUE => {
            advance(p);
            return E_PLAIN;
        },
        _ => {
            return parse_binary(p, 1);
        },
    }
    if p.onspine {
        p.blockend = true;
    }
    return E_PLAIN;
}

recursive fn parse_yield(p: Parser&) {
    role(p, R_UNARY);
    advance(p);
    let c = enter(p, p.nostruct);
    match tok(p) {
        T_SEMI, T_RCURLY, T_RPAREN, T_RBRACKET, T_COMMA, T_AS => {},
        _ => {
            let was = p.yieldvalue;
            p.yieldvalue = true;
            parse_expr(p);
            p.yieldvalue = was;
        },
    }
    if accept(p, T_AS) {
        let context = "the variants a yield accepts";
        if tok(p) == T_LPAREN {
            open_list(p, T_LPAREN, context);
            loop {
                name(p, context);
                if !accept(p, T_COMMA) || tok(p) == T_RPAREN { break; }
            }
            expect(p, T_RPAREN, context);
        } else {
            name(p, context);
        }
    }
    leave(p, c);
}

// A header's expression, whose following `{` is a body.
recursive fn scrutinee(p: Parser&) {
    let c = enter(p, true);
    p.yieldvalue = false;
    parse_expr(p);
    leave(p, c);
}

recursive fn parse_if(p: Parser&) {
    if !deeper(p) { return; }
    if_inner(p);
    p.depth--;
}

recursive fn if_inner(p: Parser&) {
    loop {
        advance(p);
        scrutinee(p);
        role(p, R_CONTROL);
        parse_block(p, "if body");
        if !accept(p, T_ELSE) { return; }
        if tok(p) != T_IF { break; }
    }
    role(p, R_CONTROL);
    parse_block(p, "else body");
}

recursive fn parse_for(p: Parser&) {
    advance(p);
    if tok(p) == T_BITAND {
        role(p, R_UNARY);
    }
    accept(p, T_BITAND);
    name(p, "for binding");
    let was = p.forbind;
    p.forbind = true;
    if accept(p, T_COLON) {
        parse_type(p);
    }
    if accept(p, T_COMMA) {
        name(p, "for index binding");
        if accept(p, T_COLON) {
            parse_type(p);
        }
    }
    p.forbind = was;
    expect(p, T_IN, "for statement");
    let c = enter(p, true);
    parse_expr(p);
    if accept(p, T_DOTDOT) {
        parse_expr(p);
    }
    leave(p, c);
    role(p, R_CONTROL);
    parse_block(p, "for body");
}

recursive fn parse_match(p: Parser&) {
    advance(p);
    scrutinee(p);
    arm_list(p, "match expression");
}

// The arms of a match, or of a `const for` or `const if` in one. A comma may
// follow the last unless it ends in a `return` or `break` that would read
// what follows as a value.
recursive fn arm_list(p: Parser&, context: const u8[:]) {
    let open = p.at;
    expect(p, T_LCURLY, context);
    let c = enter_bracket(p);
    role_at(p, open, R_ARMS);
    var last = E_PLAIN;
    while tok(p) != T_RCURLY && !p.failed {
        role(p, R_ARM);
        last = E_PLAIN;
        if tok(p) == T_CONST && ahead(p, 1) == T_FOR {
            const_for(p, 2);
        }
        else if tok(p) == T_CONST && ahead(p, 1) == T_IF {
            const_if(p, 2);
        }
        else {
            pattern(p);
            expect(p, T_FATARROW, "match arm");
            last = parse_expr(p);
        }
        if !accept(p, T_COMMA) { break; }
    }
    leave(p, c);
    if last != E_OPEN {
        role_at(p, open, R_LIST);
    }
    expect(p, T_RCURLY, context);
}

fn pattern(p: Parser&) {
    if at_word(p, "_") {
        advance(p);
        return;
    }
    loop {
        let first = p.at;
        pattern_bound(p);
        var range = false;
        if accept(p, T_DOTDOT) {
            range = true;
            pattern_bound(p);
        }
        let single = !range &&
            p.at == first + 1 &&
            p.l.toks[first].kind == T_IDENT;
        if single && (tok(p) == T_BITAND || tok(p) == T_IDENT) {
            if tok(p) == T_BITAND {
                role(p, R_UNARY);
            }
            accept(p, T_BITAND);
            name(p, "match binding");
            return;
        }
        if !accept(p, T_COMMA) { return; }
    }
}

fn pattern_bound(p: Parser&) {
    if tok(p) == T_MINUS {
        role(p, R_UNARY);
    }
    accept(p, T_MINUS);
    if tok(p) == T_IDENT || tok(p) == T_COLONCOLON {
        qualified_name(p, "match pattern");
        return;
    }
    if tok(p) != T_INT {
        expected(p, "an integer constant", "match pattern");
        return;
    }
    advance(p);
}

// Bitwise operators bind tighter than comparisons.
fn precedence(kind: i64) -> i64 {
    match kind {
        T_MUL, T_DIV, T_MOD => 10,
        T_PLUS, T_MINUS => 9,
        T_SHL, T_SHR => 8,
        T_BITAND => 7,
        T_XOR => 6,
        T_BITOR => 5,
        T_LT, T_GT, T_LTEQ, T_GTEQ => 4,
        T_EQ, T_NEQ, T_DOTEQ, T_DOTNEQ => 3,
        T_ANDAND => 2,
        T_OROR => 1,
        _ => 0,
    }
}

recursive fn parse_binary(p: Parser&, least: i64) -> i64 {
    var kind = parse_unary(p);
    loop {
        if p.blockend { return kind; }
        let prec = precedence(tok(p));
        if prec < least || prec == 0 { return kind; }
        advance(p);
        let c = enter(p, p.nostruct);
        parse_binary(p, prec + 1);
        leave(p, c);
        kind = E_PLAIN;
    }
}

recursive fn parse_unary(p: Parser&) -> i64 {
    if !deeper(p) { return E_PLAIN; }
    let result = unary_inner(p);
    p.depth--;
    return result;
}

recursive fn unary_inner(p: Parser&) -> i64 {
    match tok(p) {
        T_MINUS, T_NOT, T_BITNOT, T_BITAND => {
            role(p, R_UNARY);
            advance(p);
            let c = enter(p, p.nostruct);
            parse_unary(p);
            leave(p, c);
            return E_PLAIN;
        },
        _ => {
            return parse_postfix(p);
        },
    }
}

recursive fn parse_postfix(p: Parser&) -> i64 {
    var kind = parse_primary(p);
    loop {
        if p.blockend { return kind; }
        match tok(p) {
            T_LPAREN => call_rest(p),
            T_LBRACKET => index_or_slice(p),
            T_DOT => {
                advance(p);
                name(p, "field access");
                if tok(p) == T_LT {
                    let m = mark(p);
                    if type_arguments(p) {
                        if tok(p) == T_LPAREN {
                            call_rest(p);
                            kind = E_PLAIN;
                            continue;
                        }
                        backtrack(p, m);
                    }
                }
                if tok(p) == T_LCURLY && !p.nostruct && kind == E_NAME {
                    init_list(p);
                }
            },
            T_AS => {
                if p.yieldvalue { return kind; }
                advance(p);
                if tok(p) == T_NOT {
                    role(p, R_GLUE_LEFT);
                }
                accept(p, T_NOT);
                parse_type(p);
            },
            _ => {
                return kind;
            },
        }
        kind = E_PLAIN;
    }
}

// A call's arguments, from its `(`, and the block that may trail it.
recursive fn call_rest(p: Parser&) {
    open_list(p, T_LPAREN, "call arguments");
    let c = enter_bracket(p);
    while tok(p) != T_RPAREN && !p.failed {
        parse_expr(p);
        if !accept(p, T_COMMA) { break; }
    }
    expect(p, T_RPAREN, "call arguments");
    leave(p, c);
    if tok(p) == T_LCURLY && !p.nostruct {
        function_value(p);
        if p.onspine {
            p.blockend = true;
        }
    }
}

recursive fn index_or_slice(p: Parser&) {
    advance(p);
    let c = enter_bracket(p);
    var fromend = false;
    if tok(p) != T_DOTDOT {
        if tok(p) == T_XOR {
            role(p, R_UNARY);
        }
        fromend = accept(p, T_XOR);
        parse_expr(p);
    }
    if accept(p, T_DOTDOT) {
        if tok(p) != T_RBRACKET {
            if tok(p) == T_XOR {
                role(p, R_UNARY);
            }
            accept(p, T_XOR);
            parse_expr(p);
        }
    } else if fromend {
        fail(p, "'^' bounds are only valid in slices");
    }
    expect(p, T_RBRACKET, "indexing");
    leave(p, c);
}

recursive fn parse_primary(p: Parser&) -> i64 {
    match tok(p) {
        T_INT, T_FLT, T_STR, T_TRUE, T_FALSE, T_NULL, T_SELF => {
            advance(p);
            return E_PLAIN;
        },
        T_LPAREN => {
            advance(p);
            let c = enter_bracket(p);
            let kind = parse_expr(p);
            expect(p, T_RPAREN, "parenthesized expression");
            leave(p, c);
            return kind;
        },
        T_LBRACKET => {
            array_literal(p);
            return E_PLAIN;
        },
        T_IDENT, T_COLONCOLON => {},
        _ => {
            expected(p, "an expression", "this position");
            return E_PLAIN;
        },
    }
    if p.constcond &&
        ahead(p, 1) == T_LT &&
        (at_word(p, "has_default") ||
            at_word(p, "same") ||
            at_word(p, "holds_linear")) {
        const_query(p);
        return E_PLAIN;
    }
    if at_yield(p) {
        fail(
            p,
            "a yield inside a larger expression is written in parentheses: (yield ...)"
        );
        return E_PLAIN;
    }
    qualified_name(p, "expression");
    // f<T>(...), Name<T> { ... }, Name<T>.Variant, or a comparison.
    if tok(p) == T_LT && type_arguments(p) {
        if tok(p) == T_LPAREN {
            call_rest(p);
            return E_PLAIN;
        }
        if accept(p, T_DOT) {
            name(p, "variant literal");
            if tok(p) != T_LCURLY || p.nostruct { return E_PLAIN; }
        }
        init_list(p);
        return E_PLAIN;
    }
    if tok(p) == T_LCURLY && !p.nostruct {
        init_list(p);
        return E_PLAIN;
    }
    return E_NAME;
}

// Tries `<types>` followed by `(`, `{` or `.name`; else leaves the parser
// where it was and returns false, the `<` being a comparison.
recursive fn type_arguments(p: Parser&) -> bool {
    if p.failed { return false; }
    let m = mark(p);
    p.tentative++;
    open_angle(p, "type arguments");
    loop {
        parse_type(p);
        if !accept(p, T_COMMA) || at_close_angle(p) { break; }
    }
    close_angle(p, "type arguments");
    p.tentative--;
    let next = tok(p);
    if !p.failed &&
        (next == T_LPAREN ||
            (next == T_LCURLY &&
                !p.nostruct) ||
            (next == T_DOT &&
                ahead(p, 1) == T_IDENT)) {
        return true;
    }
    backtrack(p, m);
    return false;
}

recursive fn array_literal(p: Parser&) {
    let open = p.at;
    advance(p);
    let c = enter_bracket(p);
    if accept(p, T_DOTDOT) {
        parse_expr(p);
    } else if tok(p) != T_RBRACKET {
        parse_expr(p);
        if accept(p, T_SEMI) {
            parse_expr(p);
        } else {
            role_at(p, open, R_LIST);
            while accept(p, T_COMMA) && tok(p) != T_RBRACKET {
                parse_expr(p);
            }
        }
    }
    expect(p, T_RBRACKET, "array literal");
    leave(p, c);
}

// The initializers of a struct literal, from its `{`.
recursive fn init_list(p: Parser&) {
    open_list(p, T_LCURLY, "constructor initializers");
    let c = enter_bracket(p);
    while tok(p) != T_RCURLY && !p.failed {
        if accept(p, T_DOTDOT) { break; }
        if tok(p) == T_CONST && ahead(p, 1) == T_FOR {
            const_for(p, 1);
        }
        else if tok(p) == T_CONST && ahead(p, 1) == T_IF {
            const_if(p, 1);
        }
        else {
            if tok(p) == T_IDENT && ahead(p, 1) == T_COLON {
                advance(p);
                advance(p);
            }
            parse_expr(p);
        }
        if !accept(p, T_COMMA) { break; }
    }
    expect(p, T_RCURLY, "struct literal");
    leave(p, c);
}

// The body of a `const for` or `const if`, by where it stands: 0 among
// statements, 1 among initializers, 2 among match arms.
recursive fn const_body(
    p: Parser&,
    place: i64,
    context: const u8[:]
) {
    if place == 1 {
        init_list(p);
    }
    else if place == 2 {
        arm_list(p, context);
    }
    else {
        parse_block(p, context);
    }
}

recursive fn const_for(p: Parser&, place: i64) {
    advance(p);
    expect(p, T_FOR, "const for");
    open_angle(p, "const for bindings");
    loop {
        name(p, "const for bindings");
        if !accept(p, T_COMMA) || tok(p) == T_GT { break; }
    }
    close_angle(p, "const for bindings");
    expect(p, T_IN, "const for");
    if tok(p) == T_LBRACKET {
        open_list(p, T_LBRACKET, "const for constant list");
        let c = enter(p, false);
        while tok(p) != T_RBRACKET && !p.failed {
            parse_expr(p);
            if !accept(p, T_COMMA) { break; }
        }
        leave(p, c);
        expect(p, T_RBRACKET, "const for constant list");
    } else {
        if !at_word(p, "fields") &&
            !at_word(p, "types") &&
            !at_word(p, "variants") {
            fail(
                p,
                "const for source must be fields<T>, variants<E>, types<...>, or [constants]"
            );
        }
        advance(p);
        open_angle(p, "const for source");
        while !at_close_angle(p) && !p.failed {
            parse_type(p);
            if !accept(p, T_COMMA) { break; }
        }
        close_angle(p, "const for source");
    }
    const_body(p, place, "const for body");
}

recursive fn const_if(p: Parser&, place: i64) {
    advance(p);
    loop {
        expect(p, T_IF, "const if");
        let was = p.constcond;
        p.constcond = true;
        scrutinee(p);
        p.constcond = was;
        const_body(p, place, "const if body");
        if !accept(p, T_ELSE) { return; }
        if tok(p) == T_IF {
            fail(
                p,
                "else if after const if: write else const if for a compile-time condition, or else { if ... } for a runtime one"
            );
        }
        if !accept(p, T_CONST) { break; }
    }
    const_body(p, place, "const if body");
}

recursive fn const_query(p: Parser&) {
    let pair = at_word(p, "same");
    let named = at_word(p, "has_default");
    advance(p);
    open_angle(p, "const if query");
    if named {
        name(p, "has_default");
    } else {
        parse_type(p);
    }
    if pair {
        expect(p, T_COMMA, "same, which takes two types");
        parse_type(p);
    }
    close_angle(p, "const if query");
}

// `const assert c, "message";`, unless it declares a constant `assert`.
fn at_const_assert(p: const Parser&) -> bool {
    if tok(p) != T_CONST ||
        ahead(p, 1) != T_IDENT ||
        text_at(p, p.at + 1) != "assert" {
        return false;
    }
    let after = ahead(p, 2);
    return after != T_ASSIGN &&
        after != T_DOTASSIGN &&
        after != T_COLON &&
        after != T_COMMA;
}

recursive fn const_assert(p: Parser&) {
    advance(p);
    advance(p);
    let was = p.constcond;
    p.constcond = true;
    parse_expr(p);
    p.constcond = was;
    expect(p, T_COMMA, "const assert, which takes a message after its condition");
    expect(p, T_STR, "const assert");
    expect(p, T_SEMI, "const assert");
}

// A trailing block: `{ a, b => ... }`, or `{ ... }` with an implicit `it`.
recursive fn function_value(p: Parser&) {
    role(p, R_FUNVAL);
    advance(p);
    if tok(p) == T_IDENT || tok(p) == T_VAR {
        let m = mark(p);
        p.tentative++;
        loop {
            accept(p, T_VAR);
            name(p, "parameter list");
            if accept(p, T_COLON) {
                parse_type(p);
            }
            if !accept(p, T_COMMA) { break; }
        }
        expect(p, T_FATARROW, "function value");
        p.tentative--;
        if p.failed {
            backtrack(p, m);
        }
    }
    block_body(p);
}

// ---- Statements ----

recursive fn parse_block(p: Parser&, context: const u8[:]) {
    expect(p, T_LCURLY, context);
    if !p.failed {
        block_body(p);
    }
}

// The statements of a block whose `{` is taken, through its `}`.
recursive fn block_body(p: Parser&) {
    if !deeper(p) { return; }
    block_body_inner(p);
    p.depth--;
}

recursive fn block_body_inner(p: Parser&) {
    let c = enter_bracket(p);
    p.constcond = false;
    loop {
        p.onspine = false;
        p.blockend = false;
        if accept(p, T_RCURLY) { break; }
        if p.ended { break; }
        let first = p.at;
        role(p, R_STATEMENT);
        let more = statement(p);
        if p.failed {
            // A tentative parse backtracks over the whole block.
            if p.tentative > 0 { break; }
            if resync(p, false, first) { break; }
            continue;
        }
        if !more { break; }
    }
    leave(p, c);
}

// One statement; false where it was the block's value, whose `}` it took.
recursive fn statement(p: Parser&) -> bool {
    if at_modifier(p) {
        parse_fn(p, true, false);
        return true;
    }
    if at_reduce(p) {
        parse_var(p, false);
        expect(p, T_SEMI, "variable declaration");
        return true;
    }
    match tok(p) {
        T_LET, T_VAR, T_CONST, T_REUSABLE => {
            if tok(p) == T_CONST && ahead(p, 1) == T_FOR {
                const_for(p, 0);
                return true;
            }
            if tok(p) == T_CONST && ahead(p, 1) == T_IF {
                const_if(p, 0);
                return true;
            }
            if at_const_assert(p) {
                const_assert(p);
                return true;
            }
            parse_var(p, false);
            expect(p, T_SEMI, "variable declaration");
            return true;
        },
        T_SIMD => {
            if ahead(p, 1) != T_FOR {
                parse_fn(p, true, false);
                return true;
            }
        },
        T_RECURSIVE, T_FN, T_THREAD_FN, T_EXTERN, T_EXPORT => {
            parse_fn(p, true, false);
            return true;
        },
        T_GUARD => {
            // The rest of the block is parsed as any other statements are:
            // only where the parse stands matters here.
            advance(p);
            scrutinee(p);
            if accept(p, T_ELSE) {
                parse_block(p, "guard else");
                accept(p, T_SEMI);
            } else {
                expect(p, T_SEMI, "guard");
            }
            return true;
        },
        T_DEFER => {
            advance(p);
            if tok(p) == T_LCURLY {
                parse_block(p, "defer body");
                accept(p, T_SEMI);
                return true;
            }
            p.blockend = false;
            expr_statement(p, false);
            return true;
        },
        _ => {},
    }
    return expr_statement(p, true);
}

fn is_assignment(kind: i64) -> bool {
    match kind {
        T_ASSIGN, T_DOTASSIGN, T_PLUSEQ, T_MINUSEQ, T_MULEQ, T_DIVEQ, T_MODEQ, T_ANDEQ, T_OREQ,
        T_XOREQ, T_SHLEQ, T_SHREQ => true,
        _ => false,
    }
}

recursive fn expr_statement(p: Parser&, tail: bool) -> bool {
    p.onspine = true;
    parse_expr(p);
    p.onspine = false;
    if !p.blockend {
        if is_assignment(tok(p)) {
            advance(p);
            parse_expr(p);
            expect(p, T_SEMI, "assignment statement");
            return true;
        }
        if tok(p) == T_INC || tok(p) == T_DEC {
            advance(p);
            expect(p, T_SEMI, "increment statement");
            return true;
        }
        if tok(p) == T_COMMA {
            while accept(p, T_COMMA) {
                parse_expr(p);
            }
            expect(p, T_ASSIGN, "assignment to several targets");
            parse_expr(p);
            expect(p, T_SEMI, "assignment statement");
            return true;
        }
    }
    if accept(p, T_SEMI) { return true; }
    if tail && accept(p, T_RCURLY) { return false; }
    if p.blockend { return true; }
    expected(p, "';'", "a statement, after its expression");
    return true;
}

// ---- Declarations ----

recursive fn parse_var(p: Parser&, global: bool) {
    let first = p.at;
    if accept(p, T_REUSABLE) && accept(p, T_LBRACKET) {
        expect(p, T_RBRACKET, "reusable[]");
    }
    if at_reduce(p) {
        advance(p);
    }
    match tok(p) {
        T_VAR, T_LET, T_CONST => advance(p),
        _ => expected(p, "let, var or const", "a declaration"),
    }
    var d = -1;
    if global {
        let named = decl_name(p, "global declaration");
        d = add_decl(
            p,
            D_GLOBAL,
            first,
            named
        );
        if tok(p) == T_COMMA {
            fail(p, "global declarations declare a single name");
        }
    } else {
        loop {
            name(p, "variable declaration");
            if !accept(p, T_COMMA) { break; }
        }
    }
    if accept(p, T_COLON) {
        parse_type(p);
    }
    end_header(p, d);
    if accept(p, T_DOTASSIGN) || accept(p, T_ASSIGN) {
        loop {
            parse_expr(p);
            if !accept(p, T_COMMA) { break; }
        }
    }
    end_decl(p, d);
}

recursive fn generics(p: Parser&) {
    if tok(p) != T_LT { return; }
    open_angle(p, "generic parameter list");
    loop {
        accept(p, T_I64);
        name(p, "generic parameter list");
        if accept(p, T_COLON) {
            parse_type(p);
        }
        if !accept(p, T_COMMA) || at_close_angle(p) { break; }
    }
    close_angle(p, "generic parameter list");
}

recursive fn field_list(p: Parser&, context: const u8[:]) {
    while tok(p) != T_RCURLY && !p.failed {
        let first = p.at;
        if accept(p, T_PAD) {
            accept(p, T_INT);
        } else {
            if !accept(p, T_CONST) {
                accept(p, T_LET);
            }
            name(p, context);
            let d = add_decl(
                p,
                D_FIELD,
                first,
                last_token(p)
            );
            expect(p, T_COLON, context);
            parse_type(p);
            end_header(p, d);
            if accept(p, T_ASSIGN) {
                parse_expr(p);
            }
            end_decl(p, d);
        }
        if !accept(p, T_COMMA) { break; }
    }
}

recursive fn parse_struct(p: Parser&) {
    let first = p.at;
    if at_word(p, "root") {
        advance(p);
    }
    expect(p, T_STRUCT, "struct declaration");
    let named = decl_name(p, "struct declaration");
    let d = add_decl(
        p,
        D_STRUCT,
        first,
        named
    );
    generics(p);
    end_header(p, d);
    role(p, R_FIELDS);
    open_list(p, T_LCURLY, "struct declaration");
    p.parent = d as i32;
    field_list(p, "struct body");
    p.parent = -1;
    expect(p, T_RCURLY, "struct declaration");
    end_decl(p, d);
}

recursive fn parse_enum(p: Parser&) {
    let first = p.at;
    advance(p);
    let named = decl_name(p, "enum declaration");
    let d = add_decl(
        p,
        D_ENUM,
        first,
        named
    );
    generics(p);
    end_header(p, d);
    role(p, R_FIELDS);
    open_list(p, T_LCURLY, "enum declaration");
    while tok(p) != T_RCURLY && !p.failed {
        p.parent = d as i32;
        let vfirst = p.at;
        name(p, "enum variant");
        let v = add_decl(
            p,
            D_VARIANT,
            vfirst,
            vfirst
        );
        if tok(p) == T_LCURLY {
            open_list(p, T_LCURLY, "enum variant");
            p.parent = v as i32;
            field_list(p, "variant body");
            expect(p, T_RCURLY, "enum variant");
        }
        end_header(p, v);
        end_decl(p, v);
        if !accept(p, T_COMMA) { break; }
    }
    p.parent = -1;
    expect(p, T_RCURLY, "enum declaration");
    end_decl(p, d);
}

// A function. `isextern` where its `extern` is an enclosing block's.
recursive fn parse_fn(
    p: Parser&,
    nested: bool,
    isextern: bool
) {
    let first = p.at;
    var external = isextern;
    if at_deprecated(p) {
        advance(p);
        accept(p, T_STR);
    }
    while at_checkfree(p) || at_trusted(p) {
        advance(p);
    }
    if accept(p, T_EXPORT) {
        accept(p, T_STR);
    }
    if accept(p, T_EXTERN) {
        external = true;
        accept(p, T_STR);
    }
    while at_checkfree(p) || at_trusted(p) {
        advance(p);
    }
    accept(p, T_SIMD);
    if at_inline(p) {
        advance(p);
    }
    accept(p, T_RECURSIVE);
    let iscoro = at_coro(p);
    if iscoro || at_pure(p) {
        advance(p);
    }
    if !accept(p, T_THREAD_FN) {
        expect(p, T_FN, "function declaration");
    }
    let named = if nested {
        name(p, "function declaration");
        last_token(p)
    }
    else {
        decl_name(p, "function declaration")
    };
    let d = add_decl(
        p,
        D_FUNCTION,
        first,
        named
    );
    let parent = p.parent;
    p.parent = d as i32;
    generics(p);
    role(p, R_PARAMS);
    open_list(p, T_LPAREN, "function declaration");
    while tok(p) != T_RPAREN && !p.failed {
        accept(p, T_VAR);
        name(p, "parameter list");
        if accept(p, T_COLON) {
            if at_word(p, "distinct") && starts_type(ahead(p, 1)) {
                advance(p);
            }
            parse_type(p);
        }
        if accept(p, T_ASSIGN) {
            parse_expr(p);
        }
        if !accept(p, T_COMMA) { break; }
    }
    expect(p, T_RPAREN, "function declaration");
    if accept(p, T_ARROW) {
        loop {
            parse_type(p);
            if !accept(p, T_COMMA) { break; }
        }
    }
    if iscoro {
        if at_word(p, "yield") {
            advance(p);
            parse_type(p);
        }
        if at_word(p, "resume") {
            advance(p);
            parse_type(p);
        }
    }
    end_header(p, d);
    if external {
        if accept(p, T_ASSIGN) {
            expect(p, T_STR, "an extern fn's symbol");
        }
        expect(p, T_SEMI, "extern declaration");
    } else {
        // A function nested in a `coro fn` counts as part of it.
        let was = p.coro;
        p.coro = p.coro || iscoro;
        parse_block(p, "function body");
        p.coro = was;
    }
    end_decl(p, d);
    p.parent = parent;
}

fn declaration(p: Parser&) {
    let first = p.at;
    if at_word(p, "root") && ahead(p, 1) == T_STRUCT {
        parse_struct(p);
        return;
    }
    if at_modifier(p) {
        parse_fn(p, false, false);
        return;
    }
    match tok(p) {
        T_NAMESPACE => {
            advance(p);
            name(p, "namespace declaration");
            let named = last_token(p);
            if accept(p, T_ASSIGN) {
                name(p, "namespace alias");
            }
            else {
                add_decl(
                    p,
                    D_NAMESPACE,
                    first,
                    named
                );
            }
            expect(p, T_SEMI, "namespace declaration");
        },
        T_IMPORT => {
            advance(p);
            accept(p, T_DOT);
            let named = p.at;
            name(p, "import");
            while accept(p, T_DOT) {
                name(p, "import");
            }
            let d = add_decl(
                p,
                D_IMPORT,
                first,
                named
            );
            end_header(p, d);
            if at_word(p, "from") {
                advance(p);
                expect(p, T_STR, "a sourced import");
            }
            expect(p, T_SEMI, "import");
            end_decl(p, d);
        },
        T_STRUCT => parse_struct(p),
        T_ENUM => parse_enum(p),
        T_TYPE => {
            advance(p);
            let named = decl_name(p, "type alias");
            let d = add_decl(
                p,
                D_ALIAS,
                first,
                named
            );
            expect(p, T_ASSIGN, "type alias");
            parse_type(p);
            end_header(p, d);
            expect(p, T_SEMI, "type alias");
            end_decl(p, d);
        },
        T_EXTERN => {
            let i = if ahead(p, 1) == T_STR { 2 } else { 1 };
            if ahead(p, i) != T_LCURLY {
                parse_fn(p, false, false);
                return;
            }
            for _i in 0..i + 1 {
                advance(p);
            }
            while tok(p) != T_RCURLY && !p.failed {
                parse_fn(p, false, true);
            }
            expect(p, T_RCURLY, "extern block");
        },
        T_RECURSIVE, T_FN, T_THREAD_FN, T_EXPORT, T_SIMD => parse_fn(p, false, false),
        T_REUSABLE, T_LET, T_VAR, T_CONST => {
            parse_var(p, true);
            expect(p, T_SEMI, "global declaration");
        },
        _ => expected(p, "a declaration", "this file's top level"),
    }
}

// Parses the lexed text: fills `t`, sets the tokens' roles, and adds what is
// wrong to the diagnostics.
fn parse(
    src: const u8[:],
    l: Lexed&,
    t: Tree&
) {
    t.roles.clear();
    t.decls.clear();
    var p = Parser {
        l: l,
        src: src,
        t: t
    };
    while tok(p) != T_EOF && !p.ended {
        let first = p.at;
        p.parent = -1;
        p.coro = false;
        p.nostruct = false;
        p.constcond = false;
        p.yieldvalue = false;
        p.forbind = false;
        p.onspine = false;
        p.blockend = false;
        role(p, R_DECLARATION);
        declaration(p);
        if p.failed {
            resync(p, true, first);
        }
    }
    for r in t.roles {
        l.toks[r.tok].roles |= r.role;
        if r.role == R_ANGLE_CLOSE {
            l.toks[r.tok].closes++;
        }
    }
}
