// Tokens of Goose source text. The kinds follow the reference lexer
// (aardappel/goose src/lexer.h, Apache-2.0; see THIRD_PARTY.md).
namespace syn;

const T_EOF:        i64 = 0;
const T_IDENT:      i64 = 1;
const T_INT:        i64 = 2;
const T_FLT:        i64 = 3;
const T_STR:        i64 = 4;
const T_LPAREN:     i64 = 5;
const T_RPAREN:     i64 = 6;
const T_LBRACKET:   i64 = 7;
const T_RBRACKET:   i64 = 8;
const T_LCURLY:     i64 = 9;
const T_RCURLY:     i64 = 10;
const T_COMMA:      i64 = 11;
const T_SEMI:       i64 = 12;
const T_COLON:      i64 = 13;
const T_QUESTION:   i64 = 14;
const T_COLONCOLON: i64 = 15;
const T_DOT:        i64 = 16;
const T_DOTDOT:     i64 = 17;
const T_DOTASSIGN:  i64 = 18;
const T_DOTEQ:      i64 = 19;
const T_DOTNEQ:     i64 = 20;
const T_PLUS:       i64 = 21;
const T_MINUS:      i64 = 22;
const T_MUL:        i64 = 23;
const T_DIV:        i64 = 24;
const T_MOD:        i64 = 25;
const T_PLUSEQ:     i64 = 26;
const T_MINUSEQ:    i64 = 27;
const T_MULEQ:      i64 = 28;
const T_DIVEQ:      i64 = 29;
const T_MODEQ:      i64 = 30;
const T_ANDEQ:      i64 = 31;
const T_OREQ:       i64 = 32;
const T_XOREQ:      i64 = 33;
const T_INC:        i64 = 34;
const T_DEC:        i64 = 35;
const T_ASSIGN:     i64 = 36;
const T_EQ:         i64 = 37;
const T_NEQ:        i64 = 38;
const T_LT:         i64 = 39;
const T_GT:         i64 = 40;
const T_LTEQ:       i64 = 41;
const T_GTEQ:       i64 = 42;
const T_SHL:        i64 = 43;
const T_SHR:        i64 = 44;
const T_SHLEQ:      i64 = 45;
const T_SHREQ:      i64 = 46;
const T_NOT:        i64 = 47;
const T_BITNOT:     i64 = 48;
const T_BITAND:     i64 = 49;
const T_BITOR:      i64 = 50;
const T_XOR:        i64 = 51;
const T_ANDAND:     i64 = 52;
const T_OROR:       i64 = 53;
const T_ARROW:      i64 = 54;
const T_FATARROW:   i64 = 55;
const T_IMPORT:     i64 = 56;
const T_NAMESPACE:  i64 = 57;
const T_STRUCT:     i64 = 58;
const T_ENUM:       i64 = 59;
const T_TYPE:       i64 = 60;
const T_FN:         i64 = 61;
const T_THREAD_FN:  i64 = 62;
const T_EXPORT:     i64 = 63;
const T_SIMD:       i64 = 64;
const T_RECURSIVE:  i64 = 65;
const T_LET:        i64 = 66;
const T_VAR:        i64 = 67;
const T_EXTERN:     i64 = 68;
const T_CONST:      i64 = 69;
const T_PAD:        i64 = 70;
const T_REUSABLE:   i64 = 71;
const T_IF:         i64 = 72;
const T_ELSE:       i64 = 73;
const T_WHILE:      i64 = 74;
const T_FOR:        i64 = 75;
const T_IN:         i64 = 76;
const T_LOOP:       i64 = 77;
const T_BLOCK:      i64 = 78;
const T_GUARD:      i64 = 79;
const T_MATCH:      i64 = 80;
const T_DEFER:      i64 = 81;
const T_RETURN:     i64 = 82;
const T_BREAK:      i64 = 83;
const T_CONTINUE:   i64 = 84;
const T_AS:         i64 = 85;
const T_TRUE:       i64 = 86;
const T_FALSE:      i64 = 87;
const T_NULL:       i64 = 88;
const T_SELF:       i64 = 89;
const T_BOOL:       i64 = 90;
const T_VARINT:     i64 = 91;
const T_I8:         i64 = 92;
const T_I16:        i64 = 93;
const T_I32:        i64 = 94;
const T_I64:        i64 = 95;
const T_U8:         i64 = 96;
const T_U16:        i64 = 97;
const T_U32:        i64 = 98;
const T_U64:        i64 = 99;
const T_F32:        i64 = 100;
const T_F64:        i64 = 101;
// Text the lexer rejected.
const T_BAD: i64 = 102;

// The spelling of each kind, for messages.
fn token_name(kind: i64) -> const u8[:] {
    match kind {
        T_EOF => "end of file",
        T_IDENT => "identifier",
        T_INT => "integer literal",
        T_FLT => "float literal",
        T_STR => "string literal",
        T_LPAREN => "(",
        T_RPAREN => ")",
        T_LBRACKET => "[",
        T_RBRACKET => "]",
        T_LCURLY => "{",
        T_RCURLY => "}",
        T_COMMA => ",",
        T_SEMI => ";",
        T_COLON => ":",
        T_QUESTION => "?",
        T_COLONCOLON => "::",
        T_DOT => ".",
        T_DOTDOT => "..",
        T_DOTASSIGN => ".=",
        T_DOTEQ => ".==",
        T_DOTNEQ => ".!=",
        T_PLUS => "+",
        T_MINUS => "-",
        T_MUL => "*",
        T_DIV => "/",
        T_MOD => "%",
        T_PLUSEQ => "+=",
        T_MINUSEQ => "-=",
        T_MULEQ => "*=",
        T_DIVEQ => "/=",
        T_MODEQ => "%=",
        T_ANDEQ => "&=",
        T_OREQ => "|=",
        T_XOREQ => "^=",
        T_INC => "++",
        T_DEC => "--",
        T_ASSIGN => "=",
        T_EQ => "==",
        T_NEQ => "!=",
        T_LT => "<",
        T_GT => ">",
        T_LTEQ => "<=",
        T_GTEQ => ">=",
        T_SHL => "<<",
        T_SHR => ">>",
        T_SHLEQ => "<<=",
        T_SHREQ => ">>=",
        T_NOT => "!",
        T_BITNOT => "~",
        T_BITAND => "&",
        T_BITOR => "|",
        T_XOR => "^",
        T_ANDAND => "&&",
        T_OROR => "||",
        T_ARROW => "->",
        T_FATARROW => "=>",
        T_IMPORT => "import",
        T_NAMESPACE => "namespace",
        T_STRUCT => "struct",
        T_ENUM => "enum",
        T_TYPE => "type",
        T_FN => "fn",
        T_THREAD_FN => "thread_fn",
        T_EXPORT => "export",
        T_SIMD => "simd",
        T_RECURSIVE => "recursive",
        T_LET => "let",
        T_VAR => "var",
        T_EXTERN => "extern",
        T_CONST => "const",
        T_PAD => "pad",
        T_REUSABLE => "reusable",
        T_IF => "if",
        T_ELSE => "else",
        T_WHILE => "while",
        T_FOR => "for",
        T_IN => "in",
        T_LOOP => "loop",
        T_BLOCK => "block",
        T_GUARD => "guard",
        T_MATCH => "match",
        T_DEFER => "defer",
        T_RETURN => "return",
        T_BREAK => "break",
        T_CONTINUE => "continue",
        T_AS => "as",
        T_TRUE => "true",
        T_FALSE => "false",
        T_NULL => "null",
        T_SELF => "self",
        T_BOOL => "bool",
        T_VARINT => "varint",
        T_I8 => "i8",
        T_I16 => "i16",
        T_I32 => "i32",
        T_I64 => "i64",
        T_U8 => "u8",
        T_U16 => "u16",
        T_U32 => "u32",
        T_U64 => "u64",
        T_F32 => "f32",
        T_F64 => "f64",
        _ => "invalid text",
    }
}

fn is_prim(kind: i64) -> bool { return kind >= T_BOOL && kind <= T_F64; }

// The keyword spelled `s`, or T_IDENT.
fn keyword(s: const u8[:]) -> i64 {
    if s.len < 2 || s.len > 9 { return T_IDENT; }
    match s[0] {
        'a' => {
            if s == "as" { return T_AS; }
        },
        'b' => {
            if s == "block" { return T_BLOCK; }
            if s == "break" { return T_BREAK; }
            if s == "bool" { return T_BOOL; }
        },
        'c' => {
            if s == "const" { return T_CONST; }
            if s == "continue" { return T_CONTINUE; }
        },
        'd' => {
            if s == "defer" { return T_DEFER; }
        },
        'e' => {
            if s == "enum" { return T_ENUM; }
            if s == "export" { return T_EXPORT; }
            if s == "extern" { return T_EXTERN; }
            if s == "else" { return T_ELSE; }
        },
        'f' => {
            if s == "fn" { return T_FN; }
            if s == "for" { return T_FOR; }
            if s == "false" { return T_FALSE; }
            if s == "f32" { return T_F32; }
            if s == "f64" { return T_F64; }
        },
        'g' => {
            if s == "guard" { return T_GUARD; }
        },
        'i' => {
            if s == "import" { return T_IMPORT; }
            if s == "if" { return T_IF; }
            if s == "in" { return T_IN; }
            if s == "i8" { return T_I8; }
            if s == "i16" { return T_I16; }
            if s == "i32" { return T_I32; }
            if s == "i64" { return T_I64; }
        },
        'l' => {
            if s == "let" { return T_LET; }
            if s == "loop" { return T_LOOP; }
        },
        'm' => {
            if s == "match" { return T_MATCH; }
        },
        'n' => {
            if s == "namespace" { return T_NAMESPACE; }
            if s == "null" { return T_NULL; }
        },
        'p' => {
            if s == "pad" { return T_PAD; }
        },
        'r' => {
            if s == "recursive" { return T_RECURSIVE; }
            if s == "reusable" { return T_REUSABLE; }
            if s == "return" { return T_RETURN; }
        },
        's' => {
            if s == "struct" { return T_STRUCT; }
            if s == "simd" { return T_SIMD; }
            if s == "self" { return T_SELF; }
        },
        't' => {
            if s == "type" { return T_TYPE; }
            if s == "thread_fn" { return T_THREAD_FN; }
            if s == "true" { return T_TRUE; }
        },
        'u' => {
            if s == "u8" { return T_U8; }
            if s == "u16" { return T_U16; }
            if s == "u32" { return T_U32; }
            if s == "u64" { return T_U64; }
        },
        'v' => {
            if s == "var" { return T_VAR; }
            if s == "varint" { return T_VARINT; }
        },
        'w' => {
            if s == "while" { return T_WHILE; }
        },
        _ => {},
    }
    return T_IDENT;
}
