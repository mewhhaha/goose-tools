"""Shared compiler analysis layer for `goose-tools inspect` and `goose-tools bloat`.

Invokes `goosew` (--dump-ir, --wasm-names, --wasm-stats) and `wtime-aot`
(--backend x64 --function-map), decodes Wasm via `wasm_decode.py`, parses ELF64
segments/sections and `.elf.map`, runs targeted `objdump` x64 disassembly, and
reconciles functions, generic `origin` chains, `const for`/`inline` expansions,
and `embed_file`/`embed_shader` data payloads.
"""

from __future__ import annotations

from dataclasses import dataclass, field
import json
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import time
from typing import Any, Dict, Iterable, List, Optional, Sequence, Set, Tuple

from tools import wasm_decode as wd


class CompileError(RuntimeError):
    """Raised when goosew or wtime-aot fails."""

    def __init__(self, tool: str, returncode: int, stderr: str) -> None:
        self.tool = tool
        self.returncode = returncode
        self.stderr = stderr
        super().__init__(f"{tool} exited with status {returncode}:\n{stderr.strip()}")


# Constants matching src/frontend/model.goose
N_MODULE = 0
N_IMPORT = 1
N_NAMESPACE = 2
N_FUNCTION = 3
N_PARAM = 4
N_STRUCT = 5
N_FIELD = 6
N_ENUM = 7
N_VARIANT = 8
N_ALIAS = 9
N_VARIABLE = 10
N_BLOCK = 11
N_INTEGER = 12
N_FLOAT = 13
N_STRING = 14
N_BOOL = 15
N_NULL = 16
N_NAME = 17
N_UNARY = 18
N_BINARY = 19
N_CALL = 20
N_MEMBER = 21
N_INDEX = 22
N_SLICE = 23
N_ARRAY = 24
N_FILL = 25
N_RECORD = 26
N_IF = 27
N_WHILE = 28
N_FOR = 29
N_LOOP = 30
N_MATCH = 31
N_ARM = 32
N_RETURN = 33
N_BREAK = 34
N_CONTINUE = 35
N_ASSIGN = 36
N_EXPR_STMT = 37
N_TYPE_NAME = 38
N_TYPE_ARRAY = 39
N_TYPE_REF = 40
N_TYPE_FN = 41
N_TYPE_PARAM = 42
N_FUNCTION_VALUE = 43
N_GUARD = 44
N_CAST = 45
N_RANGE = 46
N_EMPTY = 47
N_BINDING = 48
N_TYPE_ARG = 49
N_EXTERN = 50
N_MULTI_ASSIGN = 51
N_PATTERN = 52
N_CONST_FOR = 53
N_TUPLE = 54
N_TYPEOF = 55
N_TYPE_DEDUCED = 56
N_SELF = 57
N_RESULT = 58
N_DEFER = 59
N_CONST_IF = 60
N_CONST_ASSERT = 61
N_YIELD = 62

NODE_KIND_NAMES: Dict[int, str] = {
    0: "MODULE",
    1: "IMPORT",
    2: "NAMESPACE",
    3: "FUNCTION",
    4: "PARAM",
    5: "STRUCT",
    6: "FIELD",
    7: "ENUM",
    8: "VARIANT",
    9: "ALIAS",
    10: "VARIABLE",
    11: "BLOCK",
    12: "INTEGER",
    13: "FLOAT",
    14: "STRING",
    15: "BOOL",
    16: "NULL",
    17: "NAME",
    18: "UNARY",
    19: "BINARY",
    20: "CALL",
    21: "MEMBER",
    22: "INDEX",
    23: "SLICE",
    24: "ARRAY",
    25: "FILL",
    26: "RECORD",
    27: "IF",
    28: "WHILE",
    29: "FOR",
    30: "LOOP",
    31: "MATCH",
    32: "ARM",
    33: "RETURN",
    34: "BREAK",
    35: "CONTINUE",
    36: "ASSIGN",
    37: "EXPR_STMT",
    38: "TYPE_NAME",
    39: "TYPE_ARRAY",
    40: "TYPE_REF",
    41: "TYPE_FN",
    42: "TYPE_PARAM",
    43: "FN_VALUE",
    44: "GUARD",
    45: "CAST",
    46: "RANGE",
    47: "EMPTY",
    48: "BINDING",
    49: "TYPE_ARG",
    50: "EXTERN",
    51: "MULTI_ASSIGN",
    52: "PATTERN",
    53: "CONST_FOR",
    54: "TUPLE",
    55: "TYPEOF",
    56: "TYPE_DEDUCED",
    57: "SELF",
    58: "RESULT",
    59: "DEFER",
    60: "CONST_IF",
    61: "CONST_ASSERT",
    62: "YIELD",
}

TY_UNKNOWN = 0
TY_VOID = 1
TY_BOOL = 2
TY_INT = 3
TY_FLOAT = 4
TY_ARRAY = 5
TY_SLICE = 6
TY_REF = 7
TY_STRUCT = 8
TY_ENUM = 9
TY_FN = 10
TY_GENERIC = 11
TY_NAME = 12
TY_TUPLE = 13
TY_EXTENT = 14

TF_UNSIGNED = 1
TF_OPTIONAL = 2
TF_CONST = 4
TF_LINEAR = 8

A_FIXED = 0
A_VAR = 1
A_LIMITED = 2
A_GROW = 3
A_GROWSHRINK = 4
A_SLICE = 5

F_VAR = 1
F_CONST = 2
F_EXPORT = 4
F_EXTERN = 8
F_RECURSIVE = 16
F_REFERENCE = 32
F_GENERIC = 128
F_REACHABLE = 8192
F_SIMD = 32768
F_THREAD = 65536
F_CHECKFREE = 1048576
F_INLINE = 2097152
F_NONLOCAL = 4194304
F_INLINED_PARAM = 1 << 42
F_CORO = 1 << 54
S_GLOBAL = 2
S_MUTABLE = 8


def normalize_cli_argv(argv: Sequence[str], value_flags: Set[str]) -> List[str]:
    """Rewrite `--flag -val` into `--flag=-val` for flags accepting dash-prefixed values."""
    out: List[str] = []
    i = 0
    n = len(argv)
    while i < n:
        arg = argv[i]
        if arg == "--":
            out.extend(argv[i:])
            break
        if arg in value_flags and i + 1 < n:
            out.append(f"{arg}={argv[i + 1]}")
            i += 2
        else:
            out.append(arg)
            i += 1
    return out


def compiler_paths() -> Tuple[str, str]:
    return os.environ.get("GOOSEW", "goosew"), os.environ.get("WTIME_AOT", "wtime-aot")


def _norm_path(path: str) -> str:
    if not path or path == "prelude":
        return path
    try:
        return str(Path(path).resolve())
    except OSError:
        return path


def classify_source(source: str, stdlib_dir: Optional[str] = None) -> Tuple[str, str]:
    """Return (category, display_path) where category is user|stdlib|prelude|runtime."""
    if not source:
        return "runtime", "<runtime>"
    if source == "prelude":
        return "prelude", "prelude"
    norm = _norm_path(source)
    if stdlib_dir and norm.startswith(stdlib_dir.rstrip("/") + "/"):
        rel = norm[len(stdlib_dir.rstrip("/")) + 1 :]
        return "stdlib", f"stdlib/{rel}"
    parts = Path(norm).parts
    for idx in range(len(parts) - 1, -1, -1):
        if parts[idx] in ("stdlib", "stdlib-web"):
            rel = "/".join(parts[idx:])
            return "stdlib", rel
    try:
        rel = os.path.relpath(norm, os.getcwd())
        if not rel.startswith(".."):
            return "user", rel
    except ValueError:
        pass
    return "user", source


# ---------------------------------------------------------------------------
# IR parsing and formatting
# ---------------------------------------------------------------------------


@dataclass
class IrFunction:
    node_id: int
    name: str
    source: str
    source_norm: str
    line: int
    flags: int
    type_id: int
    origin_node_id: int
    root_origin_id: int
    origin_name: str
    origin_source: str
    origin_line: int
    generic_params: Tuple[str, ...]
    type_args: Tuple[str, ...]
    param_names: Tuple[str, ...]
    param_types: Tuple[str, ...]
    param_type_ids: Tuple[int, ...]
    return_type: str
    return_type_id: int
    ir_node_count: int
    const_for_count: int
    const_for_iterations: int
    const_for_nodes: int
    inline_calls: Tuple[str, ...]

    @property
    def is_generic(self) -> bool:
        return bool(self.flags & F_GENERIC)

    @property
    def is_inline(self) -> bool:
        return bool(self.flags & F_INLINE)

    @property
    def is_specialization(self) -> bool:
        return self.root_origin_id >= 0

    @property
    def specialized_name(self) -> str:
        if self.type_args:
            return f"{self.name}<{', '.join(self.type_args)}>"
        return self.name

    @property
    def type_signature(self) -> str:
        params = ", ".join(self.param_types)
        ret = self.return_type if self.return_type else "void"
        return f"({params}) -> {ret}"

    @property
    def signature(self) -> str:
        prefix = []
        if self.flags & F_INLINE:
            prefix.append("inline")
        if self.flags & F_EXPORT:
            prefix.append("export")
        if self.flags & F_RECURSIVE:
            prefix.append("recursive")
        if self.flags & F_SIMD:
            prefix.append("simd")
        if self.flags & F_CORO:
            prefix.append("coro")
        head = (" ".join(prefix) + " " if prefix else "") + "fn " + self.specialized_name
        if self.is_generic and self.generic_params and not self.type_args:
            head += f"<{', '.join(self.generic_params)}>"
        params = ", ".join(f"{n}: {t}" for n, t in zip(self.param_names, self.param_types))
        ret = "" if self.return_type in ("", "void") else f" -> {self.return_type}"
        return f"{head}({params}){ret}"


@dataclass
class EmbedSpec:
    kind: str  # "embed_file" or "embed_shader"
    binding: str
    path: str
    resolved_path: str
    source: str
    line: int
    size: int
    data: Optional[bytes] = None
    inline_stage: str = ""


_SHADER_STAGES = ("vert", "frag", "comp")


def _decode_goose_string_literal_bytes(src: bytes, pos: int) -> Optional[Tuple[bytes, int]]:
    """Parse a Goose string literal ("..." or \"\"\"...\"\"\") from raw UTF-8 bytes starting at pos.

    Matches src/frontend/lexer.goose (lex_escape & lex_raw_string) byte-for-byte:
    - \\xHH produces a single raw byte (not a UTF-8 encoded Unicode code point).
    - Multiline triple-quoted strings strip the newline before the closing delimiter
      even when the closing delimiter is at column 1 (empty margin).
    """
    n = len(src)
    if pos >= n or src[pos : pos + 1] != b'"':
        return None
    if src[pos : pos + 3] == b'"""':
        p = pos + 3
        first = p
        while first < n and src[first] in (32, 9, 13):  # space, tab, CR
            first += 1
        if first >= n or src[first] != 10:  # single-line triple-quoted string
            end = src.find(b'"""', p)
            if end < 0:
                return None
            return src[p:end], end + 3
        first += 1  # skip opening newline
        close = src.find(b'"""', first)
        if close < 0:
            return None
        margin = close
        while margin > first and src[margin - 1] != 10:
            margin -= 1
        indent = src[margin:close]
        if any(b not in (32, 9) for b in indent):
            return None
        out = bytearray()
        line_start = first
        while line_start < margin:
            line_end = src.find(b"\n", line_start, margin)
            if line_end < 0:
                line_end = margin
            text_end = line_end
            if text_end > line_start and src[text_end - 1] == 13:
                text_end -= 1
            if line_start != first:
                out.append(10)
            line_slice = src[line_start:text_end]
            if indent and line_slice.startswith(indent):
                out.extend(line_slice[len(indent) :])
            elif not indent:
                out.extend(line_slice)
            elif line_slice:
                out.extend(line_slice)
            line_start = line_end + 1 if line_end < margin else margin
        return bytes(out), close + 3

    p = pos + 1
    out = bytearray()
    while p < n:
        b = src[p]
        if b == 34:  # '"'
            return bytes(out), p + 1
        if b == 10:  # newline inside regular string -> invalid
            return None
        if b == 92:  # '\\'
            p += 1
            if p >= n:
                return None
            esc = src[p]
            if esc == ord("n"):
                out.append(10)
                p += 1
            elif esc == ord("r"):
                out.append(13)
                p += 1
            elif esc == ord("t"):
                out.append(9)
                p += 1
            elif esc == ord("0"):
                out.append(0)
                p += 1
            elif esc in (ord('"'), ord("'"), ord("\\")):
                out.append(esc)
                p += 1
            elif esc == ord("x") and p + 2 < n:
                hex_part = src[p + 1 : p + 3]
                try:
                    out.append(int(hex_part, 16))
                    p += 3
                except ValueError:
                    return None
            else:
                out.append(esc)
                p += 1
        else:
            out.append(b)
            p += 1
    return None


def _skip_ws_and_comments_bytes(src: bytes, pos: int) -> int:
    n = len(src)
    while pos < n:
        b = src[pos]
        if b in (32, 9, 13, 10):
            pos += 1
        elif src[pos : pos + 2] == b"//":
            nl = src.find(b"\n", pos + 2)
            pos = n if nl < 0 else nl + 1
        elif src[pos : pos + 2] == b"/*":
            pos += 2
            depth = 1
            while pos < n and depth > 0:
                if src[pos : pos + 2] == b"/*":
                    depth += 1
                    pos += 2
                elif src[pos : pos + 2] == b"*/":
                    depth -= 1
                    pos += 2
                else:
                    pos += 1
        else:
            break
    return pos


def _is_ident_start(b: int) -> bool:
    return (65 <= b <= 90) or (97 <= b <= 122) or b == 95


def _is_ident_cont(b: int) -> bool:
    return _is_ident_start(b) or (48 <= b <= 57)


def _read_qualified_ident_bytes(src: bytes, pos: int) -> Optional[Tuple[str, int]]:
    n = len(src)
    p = pos
    leading_global = False
    if src[p : p + 2] == b"::":
        leading_global = True
        p += 2
    if p >= n or not _is_ident_start(src[p]):
        return None
    parts: List[str] = []
    while True:
        start = p
        while p < n and _is_ident_cont(src[p]):
            p += 1
        parts.append(src[start:p].decode("ascii", "replace"))
        if src[p : p + 2] == b"::" and p + 2 < n and _is_ident_start(src[p + 2]):
            p += 2
            continue
        break
    joined = "::".join(parts)
    return ("::" + joined if leading_global else joined), p


def _skip_cast_type_bytes(src: bytes, pos: int) -> Optional[int]:
    """Skip a Goose cast target type (e.g. `const u8[:]`) after `as` / `as!`."""
    n = len(src)
    p = _skip_ws_and_comments_bytes(src, pos)
    if p >= n:
        return None
    consumed_any = False
    bracket_depth = 0
    while p < n:
        p = _skip_ws_and_comments_bytes(src, p)
        if p >= n:
            break
        b = src[p]
        if bracket_depth == 0 and b in (ord(","), ord(")")):
            break
        if b in (ord("["), ord("("), ord("<")):
            bracket_depth += 1
            consumed_any = True
            p += 1
        elif b in (ord("]"), ord(")"), ord(">")):
            if bracket_depth == 0:
                break
            bracket_depth -= 1
            consumed_any = True
            p += 1
        elif _is_ident_start(b):
            while p < n and _is_ident_cont(src[p]):
                p += 1
            consumed_any = True
        elif 48 <= b <= 57:
            while p < n and (48 <= src[p] <= 57 or src[p] == ord("_")):
                p += 1
            consumed_any = True
        elif b in (ord(":"), ord("&"), ord("?"), ord(".")):
            consumed_any = True
            p += 1
        else:
            return None
    if not consumed_any or bracket_depth != 0:
        return None
    return p


def _parse_embed_arg_expr_bytes(
    src: bytes,
    pos: int,
    const_resolver: Optional[Any],
    depth: int = 0,
) -> Optional[Tuple[bytes, int]]:
    """Parse one embed_file/embed_shader argument: string literal, const ident, parens, or `as T` cast."""
    if depth > 16:
        return None
    n = len(src)
    p = _skip_ws_and_comments_bytes(src, pos)
    if p >= n:
        return None
    if src[p : p + 1] == b"(":
        inner = _parse_embed_arg_expr_bytes(src, p + 1, const_resolver, depth + 1)
        if inner is None:
            return None
        val, p = inner
        p = _skip_ws_and_comments_bytes(src, p)
        if p >= n or src[p : p + 1] != b")":
            return None
        p += 1
    elif src[p : p + 1] == b'"':
        lit = _decode_goose_string_literal_bytes(src, p)
        if lit is None:
            return None
        val, p = lit
    else:
        ident_res = _read_qualified_ident_bytes(src, p)
        if ident_res is None or const_resolver is None:
            return None
        ident, p = ident_res
        resolved_val = const_resolver(ident)
        if resolved_val is None:
            return None
        val = resolved_val

    # Allow trailing `as <Type>` / `as! <Type>` cast wrappers (matching source_embed_literal N_CAST).
    while True:
        q = _skip_ws_and_comments_bytes(src, p)
        if src[q : q + 2] == b"as" and (q + 2 >= n or not _is_ident_cont(src[q + 2])):
            q += 2
            if q < n and src[q : q + 1] == b"!":
                q += 1
            after_ty = _skip_cast_type_bytes(src, q)
            if after_ty is None:
                return None
            p = after_ty
        else:
            break
    return val, p


def _parse_embed_call_args_bytes(
    source_bytes: bytes,
    line: int,
    col: int,
    kind: str,
    const_resolver: Optional[Any] = None,
) -> Optional[List[bytes]]:
    """Parse all arguments to embed_file(...)/embed_shader(...) at 1-based UTF-8 (line, col).

    Returns None if any argument cannot be completely resolved or if the call does not end cleanly.
    """
    if line <= 0 or not source_bytes:
        return None
    raw_lines = source_bytes.splitlines(keepends=True)
    if line > len(raw_lines):
        return None
    line_start = sum(len(ln) for ln in raw_lines[: line - 1])
    line_end = line_start + len(raw_lines[line - 1])
    kind_b = kind.encode("ascii")

    # Interpret column strictly as a 1-based UTF-8 byte offset within the token's own line.
    byte_col = max(0, col - 1)
    search_start = min(line_end, line_start + byte_col)
    idx = source_bytes.find(kind_b, max(line_start, search_start - 1), line_end)
    if idx < 0:
        idx = source_bytes.find(kind_b, line_start, line_end)
    if idx < 0:
        return None

    p = _skip_ws_and_comments_bytes(source_bytes, idx + len(kind_b))
    if p >= len(source_bytes) or source_bytes[p : p + 1] != b"(":
        return None
    p += 1
    args: List[bytes] = []
    while p < len(source_bytes):
        p = _skip_ws_and_comments_bytes(source_bytes, p)
        if p >= len(source_bytes):
            return None
        if source_bytes[p : p + 1] == b")":
            return args if args else None
        arg_res = _parse_embed_arg_expr_bytes(source_bytes, p, const_resolver)
        if arg_res is None:
            return None
        val, p = arg_res
        args.append(val)
        p = _skip_ws_and_comments_bytes(source_bytes, p)
        if p < len(source_bytes) and source_bytes[p : p + 1] == b",":
            p += 1
            continue
        if p < len(source_bytes) and source_bytes[p : p + 1] == b")":
            return args
        return None
    return None


def _shader_blob(stage: str, body_bytes: bytes) -> bytes:
    """Encode shader blob matching src/frontend/sources.goose source_embed_shader_blob."""
    return b"GWEB\x00" + stage.encode("ascii") + b"\x00" + body_bytes


def _declared_shader_stage(declared_path: str) -> str:
    """Extract stage from the declared path argument (matching source_embed_shader_file)."""
    dot = -1
    for i, ch in enumerate(declared_path):
        if ch == ".":
            dot = i
        elif ch in ("/", "\\"):
            dot = -1
    if dot >= 0 and dot + 1 < len(declared_path):
        return declared_path[dot + 1 :]
    return ""


_IR_HEADER_LOC_RE = re.compile(r"^.+?:\d+(?:,\s*(?=(?:origin=|const_for=|inline_calls=))|$)")


def normalize_ir_for_diff(ir_text: str) -> List[str]:
    """Return IR lines normalized for semantic diffing (strip only the leading source path:line metadata)."""
    if not ir_text:
        return []
    lines = ir_text.splitlines()
    if lines and lines[0].startswith("; ") and "  [" in lines[0] and lines[0].endswith("]"):
        head, rest = lines[0].rsplit("  [", 1)
        body = rest[:-1].strip()
        if body and not body.startswith(("origin=", "const_for=", "inline_calls=")):
            body = _IR_HEADER_LOC_RE.sub("", body, count=1).strip()
        lines[0] = f"{head}  [{body}]" if body else head
    return lines


class IrProgram:
    """Parsed representation of `goosew --dump-ir` JSON."""

    def __init__(self, raw: Dict[str, Any]) -> None:
        self.raw = raw
        self.pointer_bytes: int = int(raw.get("pointer_bytes", 4))
        self.sources: List[str] = list(raw.get("sources", []))
        self.sources_norm: List[str] = [_norm_path(s) for s in self.sources]
        self.tokens: List[Dict[str, Any]] = raw.get("tokens", [])
        self.nodes: List[Dict[str, Any]] = raw.get("nodes", [])
        self.types: List[Dict[str, Any]] = raw.get("types", [])
        self.symbols: List[Dict[str, Any]] = raw.get("symbols", [])
        self._type_cache: Dict[int, str] = {}
        self.functions: List[IrFunction] = []
        self.functions_by_id: Dict[int, IrFunction] = {}
        self.embeds: List[EmbedSpec] = []
        self._index()

    def tok(self, tid: int) -> Optional[Dict[str, Any]]:
        if 0 <= tid < len(self.tokens):
            return self.tokens[tid]
        return None

    def tok_text(self, tid: int) -> str:
        t = self.tok(tid)
        return str(t.get("text", "")) if t else ""

    def tok_loc(self, tid: int) -> Tuple[str, str, int]:
        t = self.tok(tid)
        if not t:
            return "", "", 0
        sidx = int(t.get("source", -1))
        src = self.sources[sidx] if 0 <= sidx < len(self.sources) else ""
        src_norm = self.sources_norm[sidx] if 0 <= sidx < len(self.sources_norm) else ""
        return src, src_norm, int(t.get("line", 0))

    def format_type(self, tid: int, depth: int = 0) -> str:
        if tid < 0 or tid >= len(self.types):
            return "?"
        if tid in self._type_cache:
            return self._type_cache[tid]
        if depth > 16:
            return "..."
        ty = self.types[tid]
        kind = int(ty.get("kind", 0))
        flags = int(ty.get("flags", 0))
        elem = int(ty.get("element", -1))
        count = int(ty.get("count", 0))
        decl = int(ty.get("declaration", -1))
        is_const = bool(flags & TF_CONST)
        is_opt = bool(flags & TF_OPTIONAL)
        is_uns = bool(flags & TF_UNSIGNED)

        if kind == TY_VOID:
            res = "void"
        elif kind == TY_BOOL:
            res = "bool"
        elif kind == TY_INT:
            prefix = "u" if is_uns else "i"
            res = f"{prefix}{count}" if count else "varint"
        elif kind == TY_FLOAT:
            res = f"f{count}"
        elif kind == TY_ARRAY:
            el = self.format_type(elem, depth + 1)
            ak = int(ty.get("array_kind", 0))
            if ak == A_FIXED:
                res = f"{el}[{count}]"
            elif ak == A_VAR:
                res = f"{el}[]"
            elif ak == A_LIMITED:
                res = f"{el}[..{count}]" if count > 0 else f"{el}[..]"
            elif ak == A_GROW:
                res = f"{el}[>..]"
            elif ak == A_GROWSHRINK:
                res = f"{el}[>..<]"
            elif ak == A_SLICE:
                res = f"{el}[:]"
            else:
                res = f"{el}[]"
            if is_const:
                res = f"const {res}"
        elif kind == TY_SLICE:
            el = self.format_type(elem, depth + 1)
            res = f"const {el}[:]" if is_const else f"{el}[:]"
        elif kind == TY_REF:
            el = self.format_type(elem, depth + 1)
            if is_const and not el.startswith("const "):
                el = f"const {el}"
            res = f"{el}?" if is_opt else f"{el}&"
        elif kind in (TY_STRUCT, TY_ENUM, TY_NAME):
            nm = ""
            if 0 <= decl < len(self.nodes):
                nm = self.tok_text(self.nodes[decl]["token"])
            res = nm or f"type#{tid}"
            if is_const:
                res = f"const {res}"
        elif kind == TY_GENERIC:
            nm = ""
            if 0 <= decl < len(self.nodes):
                nm = self.tok_text(self.nodes[decl]["token"])
            res = nm or f"T#{tid}"
        elif kind == TY_FN:
            ret = self.format_type(elem, depth + 1)
            res = f"fn(...) -> {ret}"
        elif kind == TY_TUPLE:
            parts = []
            c = int(ty.get("first", -1))
            guard = 0
            while 0 <= c < len(self.nodes) and guard < 64:
                cn = self.nodes[c]
                parts.append(self.format_type(int(cn.get("type_id", -1)), depth + 1))
                c = int(cn.get("next", -1))
                guard += 1
            res = "(" + ", ".join(parts) + ")"
        elif kind == TY_EXTENT:
            res = str(count)
        else:
            res = f"type#{tid}"

        self._type_cache[tid] = res
        return res

    def wasm_valtype_hint(self, tid: int) -> Optional[str]:
        """Map simple scalar Goose types to expected Wasm valtypes for specialization matching."""
        if tid < 0 or tid >= len(self.types):
            return None
        ty = self.types[tid]
        kind = int(ty.get("kind", 0))
        count = int(ty.get("count", 0))
        if kind == TY_VOID:
            return "void"
        if kind == TY_BOOL:
            return "i32"
        if kind == TY_INT:
            return "i64" if count == 64 else "i32"
        if kind == TY_FLOAT:
            return "f64" if count == 64 else "f32"
        return None

    def wasm_lowered_slot_options(
        self, tid: int, *, for_return: bool = False, depth: int = 0
    ) -> List[Tuple[str, ...]]:
        """Return possible lowered Wasm slot-type tuples for a Goose type ID.

        Each slot is one of "i32", "i64", "f32", "f64", or "ptr" (matching i64/i32).
        For returns (`for_return=True`), fixed scalar-only structs flatten without a
        4-field cutoff (matching multi-value Wasm returns); for parameters, small
        scalar structs may pass flattened or via pointer.
        """
        if tid < 0 or tid >= len(self.types) or depth > 8:
            return [("ptr",)]
        ty = self.types[tid]
        kind = int(ty.get("kind", 0))
        count = int(ty.get("count", 0))
        if kind == TY_VOID:
            return [()]
        if kind == TY_BOOL:
            return [("i32",)]
        if kind == TY_INT:
            return [("i64",)] if count == 64 else [("i32",)]
        if kind == TY_FLOAT:
            return [("f64",)] if count == 64 else [("f32",)]
        if kind == TY_SLICE:
            return [("ptr", "i64")]
        if kind == TY_ARRAY:
            if int(ty.get("array_kind", 0)) == A_SLICE:
                return [("ptr", "i64")]
            return [("ptr",)]
        if kind in (TY_REF, TY_FN, TY_ENUM):
            return [("ptr",)]
        if kind == TY_TUPLE:
            slots: List[str] = []
            c = int(ty.get("first", -1))
            guard = 0
            while 0 <= c < len(self.nodes) and guard < 32:
                cn = self.nodes[c]
                opts = self.wasm_lowered_slot_options(
                    int(cn.get("type_id", -1)), for_return=for_return, depth=depth + 1
                )
                slots.extend(opts[0] if opts else ("ptr",))
                c = int(cn.get("next", -1))
                guard += 1
            return [tuple(slots)]
        if kind == TY_STRUCT:
            decl = int(ty.get("declaration", -1))
            flat: List[str] = []
            all_scalar = True
            if 0 <= decl < len(self.nodes):
                f = int(self.nodes[decl].get("first", -1))
                guard = 0
                while 0 <= f < len(self.nodes) and guard < 64:
                    fn = self.nodes[f]
                    if int(fn.get("kind", -1)) == N_FIELD:
                        ftid = int(fn.get("type_id", -1))
                        hint = self.wasm_valtype_hint(ftid)
                        if hint and hint != "void":
                            flat.append(hint)
                        else:
                            # Flatten nested fixed scalar-only structs recursively for returns.
                            fopts = self.wasm_lowered_slot_options(
                                ftid, for_return=for_return, depth=depth + 1
                            )
                            if (
                                for_return
                                and fopts
                                and fopts[0]
                                and all(s in ("i32", "i64", "f32", "f64") for s in fopts[0])
                            ):
                                flat.extend(fopts[0])
                            else:
                                all_scalar = False
                                break
                    f = int(fn.get("next", -1))
                    guard += 1
            if all_scalar and flat:
                if for_return or len(flat) <= 4:
                    return [tuple(flat), ("ptr",)]
            return [("ptr",)]
        return [("ptr",)]

    def _unify_type_args(
        self, gen_tid: int, spec_tid: int, mapping: Dict[int, int], depth: int = 0
    ) -> None:
        if depth > 12 or gen_tid < 0 or spec_tid < 0:
            return
        if gen_tid >= len(self.types) or spec_tid >= len(self.types):
            return
        gt = self.types[gen_tid]
        st = self.types[spec_tid]
        gkind = int(gt.get("kind", 0))
        if gkind == TY_GENERIC:
            mapping.setdefault(gen_tid, spec_tid)
            return
        if gkind != int(st.get("kind", 0)):
            return
        ge, se = int(gt.get("element", -1)), int(st.get("element", -1))
        if ge >= 0 and se >= 0:
            self._unify_type_args(ge, se, mapping, depth + 1)
        # Tuple/struct field args
        ga, sa = int(gt.get("arguments", -1)), int(st.get("arguments", -1))
        guard = 0
        while 0 <= ga < len(self.nodes) and 0 <= sa < len(self.nodes) and guard < 32:
            self._unify_type_args(
                int(self.nodes[ga].get("type_id", -1)),
                int(self.nodes[sa].get("type_id", -1)),
                mapping,
                depth + 1,
            )
            ga = int(self.nodes[ga].get("next", -1))
            sa = int(self.nodes[sa].get("next", -1))
            guard += 1

    def _walk_subtree_metrics(
        self, root_id: int, inline_sym_names: Dict[int, str]
    ) -> Tuple[int, int, int, int, List[str]]:
        """Walk a function body AST -> (node_count, const_for_count, const_for_iters, const_for_nodes, inline_calls)."""
        if root_id < 0 or root_id >= len(self.nodes):
            return 0, 0, 0, 0, []

        total_nodes = 0
        cf_count = 0
        cf_iters = 0
        cf_nodes = 0
        inline_calls: List[str] = []

        # Stack of (node_id, inside_const_for)
        stack: List[Tuple[int, bool]] = [(root_id, False)]
        visited: Set[int] = set()
        while stack:
            nid, in_cf = stack.pop()
            if nid < 0 or nid >= len(self.nodes) or nid in visited:
                continue
            visited.add(nid)
            total_nodes += 1
            if in_cf:
                cf_nodes += 1
            n = self.nodes[nid]
            kind = int(n.get("kind", -1))

            child_in_cf = in_cf
            if kind == N_BLOCK and self.tok_text(int(n.get("token", -1))) == "const":
                cf_count += 1
                child_in_cf = True
                # Count expanded iteration blocks
                c = int(n.get("first", -1))
                iters = 0
                while 0 <= c < len(self.nodes):
                    iters += 1
                    c = int(self.nodes[c].get("next", -1))
                cf_iters += iters
            elif kind == N_CONST_FOR:
                cf_count += 1
                child_in_cf = True
            elif kind == N_CALL:
                sym_id = int(n.get("symbol", -1))
                if sym_id in inline_sym_names:
                    inline_calls.append(inline_sym_names[sym_id])

            for field_key in ("left", "right", "third"):
                cid = int(n.get(field_key, -1))
                if cid >= 0:
                    stack.append((cid, child_in_cf))
            c = int(n.get("first", -1))
            guard = 0
            while 0 <= c < len(self.nodes) and guard < 100000:
                stack.append((c, child_in_cf))
                c = int(self.nodes[c].get("next", -1))
                guard += 1

        return total_nodes, cf_count, cf_iters, cf_nodes, inline_calls

    def _index(self) -> None:
        # 1. Identify inline function symbols
        inline_sym_names: Dict[int, str] = {}
        for n in self.nodes:
            if int(n.get("kind", -1)) == N_FUNCTION and (int(n.get("flags", 0)) & F_INLINE):
                sid = int(n.get("symbol", -1))
                if sid >= 0:
                    inline_sym_names[sid] = self.tok_text(int(n.get("token", -1)))

        # 2. Extract all N_FUNCTION nodes
        for n in self.nodes:
            if int(n.get("kind", -1)) != N_FUNCTION:
                continue
            nid = int(n["id"])
            name = self.tok_text(int(n.get("token", -1)))
            src, src_norm, line = self.tok_loc(int(n.get("token", -1)))
            flags = int(n.get("flags", 0))
            type_id = int(n.get("type_id", -1))
            origin = int(n.get("origin", -1))

            # Walk origin chain to root declaration
            root_origin = origin
            seen: Set[int] = {nid}
            while 0 <= root_origin < len(self.nodes) and root_origin not in seen:
                seen.add(root_origin)
                nxt = int(self.nodes[root_origin].get("origin", -1))
                if nxt < 0:
                    break
                root_origin = nxt

            origin_name = ""
            origin_source = ""
            origin_line = 0
            if 0 <= root_origin < len(self.nodes):
                onode = self.nodes[root_origin]
                origin_name = self.tok_text(int(onode.get("token", -1)))
                origin_source, _, origin_line = self.tok_loc(int(onode.get("token", -1)))

            # Generic parameter names from `third`
            gen_params: List[str] = []
            gp = int(n.get("third", -1))
            while 0 <= gp < len(self.nodes):
                gen_params.append(self.tok_text(int(self.nodes[gp].get("token", -1))))
                gp = int(self.nodes[gp].get("next", -1))

            # Value params from `first`
            param_names: List[str] = []
            param_types: List[str] = []
            param_tids: List[int] = []
            p = int(n.get("first", -1))
            while 0 <= p < len(self.nodes):
                pn = self.nodes[p]
                param_names.append(self.tok_text(int(pn.get("token", -1))))
                ptid = int(pn.get("type_id", -1))
                param_tids.append(ptid)
                param_types.append(self.format_type(ptid))
                p = int(pn.get("next", -1))

            ret_tid = -1
            if 0 <= type_id < len(self.types):
                ret_tid = int(self.types[type_id].get("element", -1))
            ret_type = self.format_type(ret_tid) if ret_tid >= 0 else "void"

            # Recover concrete generic type arguments for specializations by unifying
            # the root generic template's params/return against this specialization.
            type_args: List[str] = []
            if 0 <= root_origin < len(self.nodes):
                onode = self.nodes[root_origin]
                gen_param_tids: List[int] = []
                gp = int(onode.get("third", -1))
                while 0 <= gp < len(self.nodes):
                    gen_param_tids.append(int(self.nodes[gp].get("type_id", -1)))
                    gp = int(self.nodes[gp].get("next", -1))
                if gen_param_tids:
                    mapping: Dict[int, int] = {}
                    # Unify params
                    op = int(onode.get("first", -1))
                    sp = int(n.get("first", -1))
                    while 0 <= op < len(self.nodes) and 0 <= sp < len(self.nodes):
                        self._unify_type_args(
                            int(self.nodes[op].get("type_id", -1)),
                            int(self.nodes[sp].get("type_id", -1)),
                            mapping,
                        )
                        op = int(self.nodes[op].get("next", -1))
                        sp = int(self.nodes[sp].get("next", -1))
                    # Unify return type
                    otid = int(onode.get("type_id", -1))
                    if 0 <= otid < len(self.types) and ret_tid >= 0:
                        self._unify_type_args(
                            int(self.types[otid].get("element", -1)), ret_tid, mapping
                        )
                    for gtid in gen_param_tids:
                        if gtid in mapping:
                            type_args.append(self.format_type(mapping[gtid]))
                        else:
                            type_args.append("?")

            # Walk body for node count, const for, and inline calls (only for checked/reachable bodies)
            body_id = int(n.get("right", -1))
            if body_id >= 0 and not (flags & F_GENERIC):
                n_cnt, cf_cnt, cf_it, cf_n, inl_calls = self._walk_subtree_metrics(
                    body_id, inline_sym_names
                )
            else:
                n_cnt, cf_cnt, cf_it, cf_n, inl_calls = 0, 0, 0, 0, []

            fn = IrFunction(
                node_id=nid,
                name=name,
                source=src,
                source_norm=src_norm,
                line=line,
                flags=flags,
                type_id=type_id,
                origin_node_id=origin,
                root_origin_id=root_origin,
                origin_name=origin_name,
                origin_source=origin_source,
                origin_line=origin_line,
                generic_params=tuple(gen_params),
                type_args=tuple(type_args),
                param_names=tuple(param_names),
                param_types=tuple(param_types),
                param_type_ids=tuple(param_tids),
                return_type=ret_type,
                return_type_id=ret_tid,
                ir_node_count=n_cnt,
                const_for_count=cf_cnt,
                const_for_iterations=cf_it,
                const_for_nodes=cf_n,
                inline_calls=tuple(inl_calls),
            )
            self.functions.append(fn)
            self.functions_by_id[nid] = fn

        # 3. Extract embed_file / embed_shader usages
        self._extract_embeds()

    def _read_source_bytes(self, src_norm: str, cache: Dict[str, bytes]) -> bytes:
        if not src_norm:
            return b""
        if src_norm not in cache:
            try:
                cache[src_norm] = Path(src_norm).read_bytes() if os.path.isfile(src_norm) else b""
            except OSError:
                cache[src_norm] = b""
        return cache[src_norm]

    def _resolve_embed_site_bytes(
        self,
        txt: str,
        src_norm: str,
        line: int,
        col: int,
        src_cache: Dict[str, bytes],
        const_ctx: Dict[str, Any],
        depth: int = 0,
    ) -> Optional[Tuple[bytes, str, str, str]]:
        """Resolve an embed_file/embed_shader call site -> (payload_bytes, display_path, resolved_path, inline_stage)."""
        if depth > 16:
            return None
        source_bytes = self._read_source_bytes(src_norm, src_cache)
        file_ns: Dict[str, str] = const_ctx["file_ns"]
        file_aliases: Dict[Tuple[str, str], str] = const_ctx["file_aliases"]
        by_file: Dict[Tuple[str, str], int] = const_ctx["by_file"]
        by_ns: Dict[Tuple[str, str], int] = const_ctx["by_ns"]
        by_global: Dict[str, int] = const_ctx["by_global"]
        non_goose_sources: List[str] = const_ctx["non_goose_sources"]

        def resolve_const(ident: str) -> Optional[bytes]:
            rhs_id: Optional[int] = None
            if ident.startswith("::"):
                rhs_id = by_global.get(ident[2:])
            elif "::" in ident:
                qual, base_id = ident.rsplit("::", 1)
                resolved_ns = file_aliases.get((src_norm, qual), qual)
                rhs_id = by_ns.get((resolved_ns, base_id))
            else:
                rhs_id = by_file.get((src_norm, ident))
                if rhs_id is None:
                    cur_ns = file_ns.get(src_norm, "")
                    if cur_ns:
                        rhs_id = by_ns.get((cur_ns, ident))
                if rhs_id is None:
                    rhs_id = by_global.get(ident)
            if rhs_id is None:
                return None
            return self._decode_string_node_bytes(rhs_id, src_cache, const_ctx, depth + 1)

        call_args = _parse_embed_call_args_bytes(
            source_bytes, line, col, txt, const_resolver=resolve_const
        )
        if call_args is None:
            return None

        if txt == "embed_shader" and len(call_args) >= 2:
            stage = call_args[0].decode("ascii", "ignore")
            if stage not in _SHADER_STAGES:
                return None
            joined = b"\n".join(call_args[1:])
            return _shader_blob(stage, joined), f"inline:{stage}", "", stage

        if len(call_args) != 1:
            return None

        rel_arg = call_args[0].decode("utf-8", "replace")
        resolved = ""
        if rel_arg and src_norm:
            cand = (Path(src_norm).parent / rel_arg).resolve()
            if cand.is_file():
                resolved = str(cand)
        if not resolved and rel_arg:
            for s in non_goose_sources:
                if s.endswith(rel_arg) or Path(s).name == Path(rel_arg).name:
                    cand = Path(s).resolve()
                    if cand.is_file():
                        resolved = str(cand)
                        break
        if not resolved:
            return None
        try:
            raw_bytes = Path(resolved).read_bytes()
        except OSError:
            return None
        if txt == "embed_shader":
            stage = _declared_shader_stage(rel_arg)
            if stage not in _SHADER_STAGES:
                return None
            return _shader_blob(stage, raw_bytes), rel_arg, resolved, ""
        return raw_bytes, rel_arg or Path(resolved).name, resolved, ""

    def _decode_string_node_bytes(
        self,
        nid: int,
        src_cache: Dict[str, bytes],
        const_ctx: Optional[Dict[str, Any]] = None,
        depth: int = 0,
    ) -> Optional[bytes]:
        """Resolve an IR string literal, embed_file/embed_shader node, or immutable global constant to raw bytes."""
        if nid < 0 or nid >= len(self.nodes) or depth > 32:
            return None
        n = self.nodes[nid]
        kind = int(n.get("kind", -1))
        if kind == N_STRING:
            tok_id = int(n.get("token", -1))
            tok_obj = self.tok(tok_id)
            if not tok_obj:
                return None
            _src, src_norm, line = self.tok_loc(tok_id)
            col = int(tok_obj.get("column", 1))
            txt = self.tok_text(tok_id)
            if txt in ("embed_file", "embed_shader"):
                if const_ctx is None:
                    return None
                emb_res = self._resolve_embed_site_bytes(
                    txt, src_norm, line, col, src_cache, const_ctx, depth + 1
                )
                return emb_res[0] if emb_res is not None else None
            raw = self._read_source_bytes(src_norm, src_cache)
            if not raw or line <= 0:
                return None
            raw_lines = raw.splitlines(keepends=True)
            if line > len(raw_lines):
                return None
            line_start = sum(len(ln) for ln in raw_lines[: line - 1])
            line_end = line_start + len(raw_lines[line - 1])
            byte_pos = min(line_end, line_start + max(0, col - 1))
            q = raw.find(b'"', max(line_start, byte_pos - 1), line_end)
            if q < 0:
                q = raw.find(b'"', line_start, line_end)
            if q < 0:
                return None
            res = _decode_goose_string_literal_bytes(raw, q)
            return res[0] if res is not None else None
        if kind == N_CAST:
            return self._decode_string_node_bytes(
                int(n.get("left", -1)), src_cache, const_ctx, depth + 1
            )
        if kind == N_NAME:
            sym_id = int(n.get("symbol", -1))
            if 0 <= sym_id < len(self.symbols):
                sym = self.symbols[sym_id]
                decl_id = int(sym.get("node", -1))
                if 0 <= decl_id < len(self.nodes):
                    dn = self.nodes[decl_id]
                    if int(dn.get("kind", -1)) == N_VARIABLE and not (int(dn.get("flags", 0)) & F_VAR):
                        return self._decode_string_node_bytes(
                            int(dn.get("right", -1)), src_cache, const_ctx, depth + 1
                        )
        return None

    def _extract_embeds(self) -> None:
        # 1. Index file namespaces and file-local namespace aliases (`namespace foo;` / `namespace f = foo;`).
        file_ns: Dict[str, str] = {}
        file_aliases: Dict[Tuple[str, str], str] = {}
        for n in self.nodes:
            if int(n.get("kind", -1)) != N_NAMESPACE:
                continue
            tok_id = int(n.get("token", -1))
            _ns_src, ns_src_norm, _ns_line = self.tok_loc(tok_id)
            ns_name = self.tok_text(tok_id)
            if not ns_src_norm or not ns_name:
                continue
            if int(n.get("flags", 0)) & F_REFERENCE:
                target_tok = int(n.get("scope", -1))
                target_name = self.tok_text(target_tok)
                if target_name:
                    file_aliases[(ns_src_norm, ns_name)] = target_name
            else:
                file_ns.setdefault(ns_src_norm, ns_name)

        # 2. Map N_STRING node_id -> enclosing N_VARIABLE name and index immutable global constants by namespace.
        var_for_rhs: Dict[int, str] = {}
        const_by_file: Dict[Tuple[str, str], int] = {}
        const_by_ns: Dict[Tuple[str, str], int] = {}
        const_by_global: Dict[str, int] = {}
        for n in self.nodes:
            if int(n.get("kind", -1)) == N_VARIABLE:
                rhs = int(n.get("right", -1))
                vtok = int(n.get("token", -1))
                vname = self.tok_text(vtok)
                if rhs >= 0:
                    var_for_rhs[rhs] = vname
                sym_id = int(n.get("symbol", -1))
                is_global_const = False
                if 0 <= sym_id < len(self.symbols):
                    sflags = int(self.symbols[sym_id].get("flags", 0))
                    is_global_const = bool(sflags & S_GLOBAL) and not bool(sflags & S_MUTABLE)
                elif not (int(n.get("flags", 0)) & F_VAR) and int(n.get("scope", -1)) <= 0:
                    is_global_const = True
                if is_global_const and rhs >= 0 and vname:
                    _vs, vs_norm, _vl = self.tok_loc(vtok)
                    const_by_file.setdefault((vs_norm, vname), rhs)
                    decl_ns = file_ns.get(vs_norm, "")
                    if decl_ns:
                        const_by_ns.setdefault((decl_ns, vname), rhs)
                    else:
                        const_by_global.setdefault(vname, rhs)

        seen_sites: Set[Tuple[str, int, int, str]] = set()
        source_bytes_cache: Dict[str, bytes] = {}
        non_goose_sources = [s for s in self.sources if s and not s.endswith(".goose")]
        const_ctx: Dict[str, Any] = {
            "file_ns": file_ns,
            "file_aliases": file_aliases,
            "by_file": const_by_file,
            "by_ns": const_by_ns,
            "by_global": const_by_global,
            "non_goose_sources": non_goose_sources,
        }

        for n in self.nodes:
            if int(n.get("kind", -1)) != N_STRING:
                continue
            tok_id = int(n.get("token", -1))
            txt = self.tok_text(tok_id)
            if txt not in ("embed_file", "embed_shader"):
                continue
            src, src_norm, line = self.tok_loc(tok_id)
            tok_obj = self.tok(tok_id) or {}
            col = int(tok_obj.get("column", 1))
            binding = var_for_rhs.get(int(n["id"]), "")
            key = (src_norm, line, col, txt)
            if key in seen_sites:
                continue
            seen_sites.add(key)

            res = self._resolve_embed_site_bytes(
                txt, src_norm, line, col, source_bytes_cache, const_ctx
            )
            if res is None:
                continue
            payload, disp_path, resolved, inline_stage = res
            self.embeds.append(
                EmbedSpec(
                    kind=txt,
                    binding=binding,
                    path=disp_path,
                    resolved_path=resolved,
                    source=src,
                    line=line,
                    size=len(payload),
                    data=payload,
                    inline_stage=inline_stage,
                )
            )

        # Also include any non-.goose sources in ir["sources"] not yet matched
        matched_resolved = {_norm_path(e.resolved_path) for e in self.embeds if e.resolved_path}
        for s in non_goose_sources:
            sn = _norm_path(s)
            if sn in matched_resolved or not os.path.isfile(sn):
                continue
            try:
                payload = Path(sn).read_bytes()
            except OSError:
                continue
            self.embeds.append(
                EmbedSpec(
                    kind="embed_file",
                    binding="",
                    path=s,
                    resolved_path=sn,
                    source="",
                    line=0,
                    size=len(payload),
                    data=payload,
                )
            )

    def format_function_ir(self, fn: IrFunction, max_lines: int = 240) -> str:
        """Render a readable, source-mapped Goose IR dump for one function."""
        lines: List[str] = []
        hdr = fn.signature
        meta: List[str] = []
        if fn.source:
            _, disp_src = classify_source(fn.source)
            meta.append(f"{disp_src}:{fn.line}")
        if fn.is_specialization:
            meta.append(f"origin={fn.origin_name}@{fn.origin_line} (node#{fn.root_origin_id})")
        if fn.const_for_count:
            meta.append(f"const_for={fn.const_for_count} ({fn.const_for_iterations} iters, {fn.const_for_nodes} nodes)")
        if fn.inline_calls:
            meta.append(f"inline_calls={len(fn.inline_calls)}")
        lines.append(f"; {hdr}" + (f"  [{', '.join(meta)}]" if meta else ""))

        node = self.nodes[fn.node_id]
        body_id = int(node.get("right", -1))
        if body_id < 0:
            lines.append("  <no body>")
            return "\n".join(lines)

        truncated = False

        def emit_node(nid: int, indent: int) -> None:
            nonlocal truncated
            if nid < 0 or nid >= len(self.nodes):
                return
            if len(lines) >= max_lines:
                truncated = True
                return
            n = self.nodes[nid]
            kind = int(n.get("kind", -1))
            kname = NODE_KIND_NAMES.get(kind, f"KIND_{kind}")
            txt = self.tok_text(int(n.get("token", -1)))
            _, _, lno = self.tok_loc(int(n.get("token", -1)))
            tid = int(n.get("type_id", -1))
            tstr = self.format_type(tid) if tid >= 0 else ""

            extras: List[str] = []
            if txt:
                extras.append(repr(txt))
            if kind == N_BLOCK and txt == "const":
                extras.append("[const-for-expanded]")
            if kind == N_CALL:
                sym = int(n.get("symbol", -1))
                if 0 <= sym < len(self.symbols):
                    snid = int(self.symbols[sym].get("node", -1))
                    if snid in self.functions_by_id:
                        callee = self.functions_by_id[snid]
                        if callee.is_inline:
                            extras.append("[inline-callee]")
                        if callee.is_specialization:
                            extras.append(f"[spec:{callee.specialized_name}]")
            if kind == N_INTEGER:
                extras.append(f"val={n.get('integer', 0)}")
            if tstr and tstr != "void":
                extras.append(f": {tstr}")
            if int(n.get("origin", -1)) >= 0:
                extras.append(f"origin=#{n['origin']}")

            loc_tag = f"L{lno:<4d} " if lno > 0 else "      "
            lines.append(f"{loc_tag}{'  ' * indent}{kname}#{nid} " + " ".join(extras))

            left = int(n.get("left", -1))
            right = int(n.get("right", -1))
            third = int(n.get("third", -1))
            if left >= 0:
                emit_node(left, indent + 1)
            if right >= 0:
                emit_node(right, indent + 1)
            if third >= 0:
                emit_node(third, indent + 1)
            c = int(n.get("first", -1))
            guard = 0
            while 0 <= c < len(self.nodes) and guard < 2000:
                emit_node(c, indent + 1)
                if truncated:
                    return
                c = int(self.nodes[c].get("next", -1))
                guard += 1

        emit_node(body_id, 1)
        if truncated:
            lines.append(f"  ... (truncated at {max_lines} IR lines)")
        return "\n".join(lines)


# ---------------------------------------------------------------------------
# ELF64 + .elf.map + objdump x64 parser
# ---------------------------------------------------------------------------


@dataclass
class ElfSegment:
    index: int
    p_type: int
    flags: int
    offset: int
    vaddr: int
    filesz: int
    memsz: int

    @property
    def perm_str(self) -> str:
        return (
            ("R" if self.flags & 4 else "-")
            + ("W" if self.flags & 2 else "-")
            + ("X" if self.flags & 1 else "-")
        )


@dataclass
class ElfSection:
    name: str
    sh_type: int
    flags: int
    addr: int
    offset: int
    size: int


@dataclass
class ElfFuncCode:
    wasm_index: int
    address: int
    size: int  # Code size at this address (0 if inlined/eliminated/trap stub)
    unique_size: int  # Deduplicated size for bloat totals (0 for ICF alias)
    status: str  # "compiled", "shared", "inlined", "eliminated"
    shared_with: Tuple[int, ...] = ()
    end_address: int = 0
    insn_count: Optional[int] = None
    disasm_lines: Tuple[str, ...] = ()


@dataclass
class ElfInfo:
    path: str
    total_bytes: int
    entry_point: int
    segments: List[ElfSegment] = field(default_factory=list)
    sections: List[ElfSection] = field(default_factory=list)
    exec_offset: int = 0
    exec_vaddr: int = 0
    exec_size: int = 0
    func_map: Dict[int, ElfFuncCode] = field(default_factory=dict)
    addr_to_wasm_indices: Dict[int, List[int]] = field(default_factory=dict)
    trap_stub_addrs: Set[int] = field(default_factory=set)
    compiled_unique_bytes: int = 0


_OBJDUMP_INSN_RE = re.compile(r"^\s*([0-9a-fA-F]+):\s+((?:[0-9a-fA-F]{2}\s)+)\s*(.*)$")
_BRANCH_TARGET_RE = re.compile(r"^(j[a-z]+|jmp|jmpq|loop[a-z]*)\s+0x([0-9a-fA-F]+)")
_CALL_TARGET_RE = re.compile(r"^(call|callq)\s+0x([0-9a-fA-F]+)")
_RIP_LEA_RE = re.compile(r"#\s*0x([0-9a-fA-F]+)")
_NOP_MNEMONICS = ("nop", "nopl", "nopw", "xchg   %ax,%ax", "data16")


def _parse_elf_headers(elf_path: str) -> ElfInfo:
    data = Path(elf_path).read_bytes()
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2:
        raise RuntimeError(f"{elf_path}: not a 64-bit ELF executable")
    e_entry = struct.unpack_from("<Q", data, 24)[0]
    e_phoff = struct.unpack_from("<Q", data, 32)[0]
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx = struct.unpack_from(
        "<HHHHH", data, 54
    )
    info = ElfInfo(path=elf_path, total_bytes=len(data), entry_point=e_entry)

    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, p_flags, p_offset, p_vaddr, _p_paddr, p_filesz, p_memsz, _p_align = (
            struct.unpack_from("<IIQQQQQQ", data, off)
        )
        seg = ElfSegment(i, p_type, p_flags, p_offset, p_vaddr, p_filesz, p_memsz)
        info.segments.append(seg)
        if p_type == 1 and (p_flags & 1) and info.exec_size == 0:
            info.exec_offset = p_offset
            info.exec_vaddr = p_vaddr
            info.exec_size = p_filesz

    if e_shoff and e_shnum and e_shentsize >= 64:
        shstr_off = 0
        shstr_size = 0
        if e_shstrndx < e_shnum:
            so = e_shoff + e_shstrndx * e_shentsize
            shstr_off, shstr_size = struct.unpack_from("<QQ", data, so + 24)
        shstr = data[shstr_off : shstr_off + shstr_size] if shstr_size else b""
        for i in range(e_shnum):
            off = e_shoff + i * e_shentsize
            sh_name, sh_type, sh_flags, sh_addr, sh_offset, sh_size = struct.unpack_from(
                "<IIQQQQ", data, off
            )
            if sh_name < len(shstr):
                end_z = shstr.find(b"\x00", sh_name)
                nm = shstr[sh_name : end_z if end_z >= 0 else len(shstr)].decode("utf-8", "replace")
            else:
                nm = ""
            if nm or sh_size:
                info.sections.append(ElfSection(nm, sh_type, sh_flags, sh_addr, sh_offset, sh_size))
    return info


def _objdump_range(
    elf_path: str, adjust_vma: int, start_addr: int, stop_addr: int
) -> List[Tuple[int, int, str, str]]:
    """Run objdump on [start_addr, stop_addr) -> list of (addr, byte_len, hex_bytes, text)."""
    if stop_addr <= start_addr:
        return []
    proc = subprocess.run(
        [
            "objdump",
            "-D",
            "-b",
            "binary",
            "-m",
            "i386:x86-64",
            f"--adjust-vma=0x{adjust_vma:x}",
            f"--start-address=0x{start_addr:x}",
            f"--stop-address=0x{stop_addr:x}",
            elf_path,
        ],
        capture_output=True,
        text=True,
        timeout=120,
    )
    if proc.returncode != 0:
        return []
    insns: List[Tuple[int, int, str, str]] = []
    for line in proc.stdout.splitlines():
        m = _OBJDUMP_INSN_RE.match(line)
        if not m:
            continue
        addr = int(m.group(1), 16)
        raw_hex = m.group(2).strip()
        nbytes = len(raw_hex.split())
        asm_text = m.group(3).strip()
        if not asm_text and insns:
            # Continuation bytes of a multi-line objdump instruction
            pa, pn, ph, pt = insns[-1]
            insns[-1] = (pa, pn + nbytes, ph + " " + raw_hex, pt)
            continue
        insns.append((addr, nbytes, raw_hex, asm_text))
    return insns


def _is_trap_stub(elf_bytes: bytes, info: ElfInfo, addr: int) -> bool:
    """Detect wtime-aot's shared `Trap: ...` stub (assigned to inlined/dead functions)."""
    file_off = addr - (info.exec_vaddr - info.exec_offset)
    if file_off < 0 or file_off + 12 > len(elf_bytes):
        return False
    # wtime-aot trap stubs start with: 48 8d 35 <rel32> (lea rel32(%rip), %rsi)
    if elf_bytes[file_off : file_off + 3] == b"\x48\x8d\x35":
        rel32 = struct.unpack_from("<i", elf_bytes, file_off + 3)[0]
        target_vaddr = addr + 7 + rel32
        for seg in info.segments:
            if seg.p_type == 1 and seg.vaddr <= target_vaddr < seg.vaddr + seg.filesz:
                ro_off = seg.offset + (target_vaddr - seg.vaddr)
                if elf_bytes[ro_off : ro_off + 6] == b"Trap: ":
                    return True
    return False


def _reachable_func_insns(
    start_addr: int, stop_addr: int, insns: Sequence[Tuple[int, int, str, str]]
) -> List[Tuple[int, int, str, str]]:
    """Use intra-function CFG reachability to isolate the last function from trailing runtime stubs."""
    if not insns:
        return []
    addr_to_idx = {a: i for i, (a, _, _, _) in enumerate(insns)}
    if start_addr not in addr_to_idx:
        return list(insns)
    visited: Set[int] = set()
    work = [addr_to_idx[start_addr]]
    while work:
        idx = work.pop()
        if idx in visited or idx < 0 or idx >= len(insns):
            continue
        visited.add(idx)
        _addr, _sz, _hex, text = insns[idx]
        low = text.lower()
        op = low.split()[0] if low else ""
        # Check local branch target
        m = _BRANCH_TARGET_RE.match(low)
        if m:
            target = int(m.group(2), 16)
            if start_addr <= target < stop_addr and target in addr_to_idx:
                work.append(addr_to_idx[target])
        # Unconditional terminators do not fall through
        if op in ("ret", "retq", "jmp", "jmpq", "ud2"):
            continue
        if idx + 1 < len(insns):
            work.append(idx + 1)

    return [insns[i] for i in sorted(visited)]


def _trim_trailing_nop_padding(
    insns: Sequence[Tuple[int, int, str, str]]
) -> List[Tuple[int, int, str, str]]:
    out = list(insns)
    while out:
        text = out[-1][3].strip().lower()
        if any(text == m or text.startswith(m + " ") for m in _NOP_MNEMONICS):
            out.pop()
        else:
            break
    return out


def parse_elf_and_map(
    elf_path: str,
    map_path: str,
    wasm_mod: wd.WasmModule,
    *,
    disassemble_indices: Optional[Set[int]] = None,
    disassemble_all: bool = False,
    func_names: Optional[Dict[int, str]] = None,
) -> ElfInfo:
    """Parse ELF64 binary + wtime-aot `.elf.map`, computing exact x64 sizes and optional disasm."""
    info = _parse_elf_headers(elf_path)
    elf_bytes = Path(elf_path).read_bytes()
    adjust_vma = info.exec_vaddr - info.exec_offset

    # Read .elf.map: `<hex_addr> <wasm_func_index>`
    raw_entries: List[Tuple[int, int]] = []
    if os.path.isfile(map_path):
        for line in Path(map_path).read_text(encoding="utf-8", errors="replace").splitlines():
            parts = line.split()
            if len(parts) == 2:
                try:
                    raw_entries.append((int(parts[0], 16), int(parts[1])))
                except ValueError:
                    continue

    by_addr: Dict[int, List[int]] = {}
    for addr, widx in raw_entries:
        by_addr.setdefault(addr, []).append(widx)
    info.addr_to_wasm_indices = {a: sorted(idxs) for a, idxs in by_addr.items()}

    # Identify trap stub addresses (e.g. shared `Trap: unreachable` for inlined functions)
    import_addrs = [addr for addr, widx in raw_entries if widx < wasm_mod.import_func_count]
    min_import_addr = min(import_addrs) if import_addrs else None
    for addr in by_addr:
        if (min_import_addr is not None and addr < min_import_addr) or _is_trap_stub(
            elf_bytes, info, addr
        ):
            info.trap_stub_addrs.add(addr)

    real_addrs = sorted(a for a in by_addr if a not in info.trap_stub_addrs)
    exec_end = info.exec_vaddr + info.exec_size
    last_bound = info.entry_point if real_addrs and real_addrs[-1] < info.entry_point <= exec_end else exec_end

    # Compute (start, end, size) for each real address
    addr_spans: Dict[int, Tuple[int, int]] = {}
    last_func_insns: Optional[List[Tuple[int, int, str, str]]] = None
    for i, addr in enumerate(real_addrs):
        if i + 1 < len(real_addrs):
            nxt = real_addrs[i + 1]
            addr_spans[addr] = (nxt, nxt - addr)
        else:
            # Last compiled function: isolate from trailing wtime-aot memory.copy / ABI stubs
            raw_tail = _objdump_range(elf_path, adjust_vma, addr, last_bound)
            reach = _reachable_func_insns(addr, last_bound, raw_tail)
            if reach:
                reach = _trim_trailing_nop_padding(reach)
                last_func_insns = reach
                exact_bytes = sum(sz for _, sz, _, _ in reach)
                end_a = reach[-1][0] + reach[-1][1]
                addr_spans[addr] = (end_a, exact_bytes)
            else:
                addr_spans[addr] = (last_bound, max(0, last_bound - addr))

    # Build lookup from address -> human-readable target name for `call 0x...` comments
    addr_label: Dict[int, str] = {}
    names_lookup = func_names or wasm_mod.all_func_names()
    for addr, idxs in info.addr_to_wasm_indices.items():
        if addr in info.trap_stub_addrs:
            addr_label[addr] = "wtime::trap_unreachable"
        else:
            lbls = [names_lookup.get(i, f"wasm#{i}") for i in idxs[:2]]
            suffix = f" (+{len(idxs) - 2})" if len(idxs) > 2 else ""
            addr_label[addr] = ", ".join(lbls) + suffix

    # Decide which real addresses to disassemble
    wanted_addrs: Set[int] = set()
    if disassemble_all:
        wanted_addrs = set(real_addrs)
    elif disassemble_indices:
        for addr, idxs in info.addr_to_wasm_indices.items():
            if addr not in info.trap_stub_addrs and any(i in disassemble_indices for i in idxs):
                wanted_addrs.add(addr)

    disasm_by_addr: Dict[int, List[Tuple[int, int, str, str]]] = {}
    if wanted_addrs:
        if disassemble_all and len(real_addrs) > 8:
            # Single objdump pass over [real_addrs[0], last_bound)
            all_insns = _objdump_range(elf_path, adjust_vma, real_addrs[0], last_bound)
            pos = 0
            n_insns = len(all_insns)
            for i, addr in enumerate(real_addrs):
                if i == len(real_addrs) - 1 and last_func_insns is not None:
                    disasm_by_addr[addr] = last_func_insns
                    continue
                nxt = addr_spans[addr][0]
                while pos < n_insns and all_insns[pos][0] < addr:
                    pos += 1
                bucket: List[Tuple[int, int, str, str]] = []
                while pos < n_insns and all_insns[pos][0] < nxt:
                    bucket.append(all_insns[pos])
                    pos += 1
                disasm_by_addr[addr] = _trim_trailing_nop_padding(bucket)
        else:
            for addr in sorted(wanted_addrs):
                if real_addrs and addr == real_addrs[-1] and last_func_insns is not None:
                    disasm_by_addr[addr] = last_func_insns
                else:
                    nxt = addr_spans[addr][0]
                    raw_f = _objdump_range(elf_path, adjust_vma, addr, nxt)
                    disasm_by_addr[addr] = _trim_trailing_nop_padding(raw_f)

    def format_insns(insns: Sequence[Tuple[int, int, str, str]]) -> Tuple[str, ...]:
        out: List[str] = []
        for a, _sz, raw_hex, text in insns:
            note = ""
            cm = _CALL_TARGET_RE.match(text.lower())
            if cm:
                tgt = int(cm.group(2), 16)
                if tgt in addr_label:
                    note = f"  ; <{addr_label[tgt]}>"
            else:
                bm = _BRANCH_TARGET_RE.match(text.lower())
                if bm:
                    tgt = int(bm.group(2), 16)
                    if tgt in info.trap_stub_addrs:
                        note = "  ; <wtime::trap_unreachable>"
            out.append(f"  0x{a:06x}:  {raw_hex:<24s}  {text}{note}")
        return tuple(out)

    # Populate ElfFuncCode for every mapped function
    total_unique = 0
    for addr in sorted(by_addr.keys()):
        idxs = info.addr_to_wasm_indices[addr]
        if addr in info.trap_stub_addrs:
            for widx in idxs:
                info.func_map[widx] = ElfFuncCode(
                    wasm_index=widx,
                    address=addr,
                    size=0,
                    unique_size=0,
                    status="inlined",
                    insn_count=0,
                )
            continue
        end_a, span_sz = addr_spans[addr]
        insns = disasm_by_addr.get(addr)
        # Always use consistent span bytes so sizes and totals never depend on --asm / --fn flags.
        code_sz = span_sz
        formatted = format_insns(insns) if insns is not None else ()
        icnt: Optional[int] = len(insns) if insns is not None else None
        total_unique += code_sz
        primary = idxs[0]
        for widx in idxs:
            is_shared = len(idxs) > 1
            others = tuple(i for i in idxs if i != widx)
            status = "shared" if (is_shared and widx != primary) else "compiled"
            info.func_map[widx] = ElfFuncCode(
                wasm_index=widx,
                address=addr,
                size=code_sz,
                unique_size=code_sz if widx == primary else 0,
                status=status,
                shared_with=others,
                end_address=end_a,
                insn_count=icnt,
                disasm_lines=formatted,
            )

    # Mark unmapped defined functions as eliminated
    for fn in wasm_mod.functions:
        if fn.wasm_index not in info.func_map:
            info.func_map[fn.wasm_index] = ElfFuncCode(
                wasm_index=fn.wasm_index,
                address=0,
                size=0,
                unique_size=0,
                status="eliminated",
                insn_count=0,
            )

    info.compiled_unique_bytes = total_unique
    return info


# ---------------------------------------------------------------------------
# Unified Program Model
# ---------------------------------------------------------------------------


@dataclass
class FunctionRecord:
    wasm_index: int
    def_index: int  # -1 for imports / inlined-only IR functions
    name: str
    display_name: str
    source: str
    display_source: str
    file_category: str  # user|stdlib|prelude|runtime
    line: int
    wasm_bytes: int
    wasm_encoded_bytes: int
    wasm_insns: int
    wasm_locals: int
    wasm_params: Tuple[str, ...]
    wasm_results: Tuple[str, ...]
    wasm_histogram: Dict[str, int]
    wasm_callees: Tuple[int, ...]
    x64_bytes: int
    x64_unique_bytes: int
    x64_insns: Optional[int]
    x64_addr: int
    x64_status: str  # compiled|shared|inlined|eliminated|none
    x64_shared_with: Tuple[int, ...]
    ir_signature: str = ""
    ir_type_sig: str = ""
    is_import: bool = False
    is_runtime_helper: bool = False
    is_inlined_away: bool = False
    is_inline: bool = False
    is_specialization: bool = False
    origin_name: str = ""
    origin_source: str = ""
    origin_line: int = 0
    type_args: Tuple[str, ...] = ()
    ir_node_id: int = -1
    ir_node_count: int = 0
    const_for_count: int = 0
    const_for_iterations: int = 0
    const_for_nodes: int = 0
    inline_calls: Tuple[str, ...] = ()
    wasm_disasm: str = ""
    x64_disasm: Tuple[str, ...] = ()
    ir_text: str = ""


@dataclass
class DataAttribution:
    kind: str  # "embed_file", "embed_shader", "static_data"
    label: str
    binding: str
    path: str
    source: str
    line: int
    segment_index: int
    segment_offset: int
    size: int


@dataclass
class ProgramAnalysis:
    entry: str
    opt: str
    goosew_flags: Tuple[str, ...]
    wasm_module: wd.WasmModule
    stats: Dict[str, Any]
    ir: Optional[IrProgram]
    elf: Optional[ElfInfo]
    functions: List[FunctionRecord]
    inlined_functions: List[FunctionRecord]
    data_attributions: List[DataAttribution]
    stdlib_dir: Optional[str] = None

    @property
    def total_wasm_bytes(self) -> int:
        return self.wasm_module.total_bytes

    @property
    def total_wasm_code_bytes(self) -> int:
        return sum(f.wasm_bytes for f in self.functions if not f.is_import)

    @property
    def total_wasm_data_bytes(self) -> int:
        return sum(seg.size for seg in self.wasm_module.data_segments)

    @property
    def total_x64_bytes(self) -> int:
        return sum(f.x64_unique_bytes for f in self.functions)

    @property
    def total_elf_bytes(self) -> int:
        return self.elf.total_bytes if self.elf else 0


def _match_stats_entries(
    wasm_mod: wd.WasmModule,
    stats_fn_names: Sequence[Dict[str, Any]],
    ir: Optional[IrProgram] = None,
) -> Tuple[Dict[int, Dict[str, Any]], Set[int]]:
    """Align Wasm defined functions to goosew --wasm-stats function_names.

    Returns (matched_by_wasm_idx, consumed_stats_indices) so the inlined-function pass
    processes strictly the unconsumed stats entries.
    """
    by_name: Dict[str, List[Tuple[int, Dict[str, Any]]]] = {}
    for st_idx, entry in enumerate(stats_fn_names):
        by_name.setdefault(str(entry.get("name", "")), []).append((st_idx, entry))

    ir_by_loc: Dict[Tuple[str, str, int], List[IrFunction]] = {}
    if ir is not None:
        for ir_fn in ir.functions:
            if not ir_fn.is_generic:
                ir_by_loc.setdefault((ir_fn.name, ir_fn.source_norm, ir_fn.line), []).append(ir_fn)

    consumed_stats: Set[int] = set()
    matched: Dict[int, Dict[str, Any]] = {}
    for fn in wasm_mod.functions:
        nm = fn.name
        if nm is None:
            continue
        cands = by_name.get(nm)
        if not cands:
            continue
        avail = [(st_idx, entry) for st_idx, entry in cands if st_idx not in consumed_stats]
        if not avail:
            matched[fn.wasm_index] = cands[-1][1]
            continue

        locs = {(entry.get("source", ""), int(entry.get("line", 0))) for _, entry in avail}
        if len(locs) == 1 or ir is None:
            chosen_idx, chosen_entry = avail[0]
            consumed_stats.add(chosen_idx)
            matched[fn.wasm_index] = chosen_entry
            continue

        # Multiple distinct (source, line) entries share this name: score lowered Wasm signature.
        base = nm.split("::")[-1]
        chosen_idx, chosen_entry = avail[0]
        scored: List[Tuple[int, int, Dict[str, Any]]] = []
        for st_idx, entry in avail:
            key = (base, _norm_path(str(entry.get("source", ""))), int(entry.get("line", 0)))
            ir_cands = ir_by_loc.get(key, [])
            if ir_cands:
                sc = max(_score_ir_wasm_match(ic, ir, fn) for ic in ir_cands)
                scored.append((sc, st_idx, entry))
        if scored:
            # Override stats order only when a candidate scores strictly better than the first available.
            best_sc = max(s for s, _, _ in scored)
            first_sc = next((s for s, idx, _ in scored if idx == avail[0][0]), -10**9)
            if best_sc > first_sc:
                for sc, st_idx, entry in scored:
                    if sc == best_sc:
                        chosen_idx, chosen_entry = st_idx, entry
                        break
        consumed_stats.add(chosen_idx)
        matched[fn.wasm_index] = chosen_entry
    return matched, consumed_stats


def _score_slot_sequence(expected: Sequence[str], actual: Sequence[str]) -> int:
    """Score positional lowered slot sequence compatibility (exact arity + valtypes)."""
    score = 0
    if len(expected) == len(actual):
        score += 20
    else:
        score -= 15 * abs(len(expected) - len(actual))
    for exp_s, act_s in zip(expected, actual):
        if exp_s == act_s:
            score += 8
        elif exp_s == "ptr" and act_s in ("i64", "i32"):
            score += 6
        else:
            score -= 12
    return score


def _score_ir_wasm_match(ir_fn: IrFunction, ir: IrProgram, wfn: wd.WasmFunction) -> int:
    """Score how well a concrete IR function matches a Wasm function's full lowered signature."""
    # Expand each parameter into its possible lowered Wasm slot sequences (capped combinatorially).
    param_combos: List[Tuple[str, ...]] = [()]
    for tid in ir_fn.param_type_ids:
        opts = ir.wasm_lowered_slot_options(tid, for_return=False)
        next_combos: List[Tuple[str, ...]] = []
        for prefix in param_combos:
            for opt in opts:
                next_combos.append(prefix + opt)
                if len(next_combos) >= 16:
                    break
            if len(next_combos) >= 16:
                break
        param_combos = next_combos

    ret_opts = (
        ir.wasm_lowered_slot_options(ir_fn.return_type_id, for_return=True)
        if ir_fn.return_type_id >= 0
        else [()]
    )

    best = -10**9
    for p_slots in param_combos:
        p_direct = _score_slot_sequence(p_slots, wfn.params)
        for r_slots in ret_opts:
            # Weight parameter matching higher than return-slot estimates so multi-value
            # aggregate returns never swap overloads with distinct parameter types.
            sc = p_direct * 2 + _score_slot_sequence(r_slots, wfn.results)
            if sc > best:
                best = sc
            # Hidden sret leading pointer param (aggregate return lowered via out-pointer)
            if r_slots and not wfn.results:
                sc_sret = _score_slot_sequence(("ptr",) + p_slots, wfn.params) * 2 + 12
                if sc_sret > best:
                    best = sc_sret
    return best


def _match_ir_functions(
    wasm_mod: wd.WasmModule,
    stats_map: Dict[int, Dict[str, Any]],
    ir: Optional[IrProgram],
) -> Dict[int, IrFunction]:
    """Match each Wasm defined function to its IR N_FUNCTION node (including generic specializations)."""
    if ir is None:
        return {}

    # Index non-generic IR functions by (base_name, source_norm, line) and by (base_name, line)
    by_loc: Dict[Tuple[str, str, int], List[IrFunction]] = {}
    by_name_line: Dict[Tuple[str, int], List[IrFunction]] = {}
    generic_by_loc: Dict[Tuple[str, str, int], IrFunction] = {}
    for ir_fn in ir.functions:
        if ir_fn.is_generic:
            generic_by_loc[(ir_fn.name, ir_fn.source_norm, ir_fn.line)] = ir_fn
            continue
        by_loc.setdefault((ir_fn.name, ir_fn.source_norm, ir_fn.line), []).append(ir_fn)
        by_name_line.setdefault((ir_fn.name, ir_fn.line), []).append(ir_fn)

    # Group Wasm functions by (base_name, source_norm, line) so sibling specializations match 1-to-1
    groups: Dict[Tuple[str, str, int], List[wd.WasmFunction]] = {}
    for wfn in wasm_mod.functions:
        if not wfn.name:
            continue
        st = stats_map.get(wfn.wasm_index)
        if not st:
            continue
        src_norm = _norm_path(str(st.get("source", "")))
        line = int(st.get("line", 0))
        base = wfn.name.split("::")[-1]
        groups.setdefault((base, src_norm, line), []).append(wfn)

    result: Dict[int, IrFunction] = {}
    for key, wfns in groups.items():
        base, src_norm, line = key
        cands = list(by_loc.get(key, []))
        if not cands:
            cands = list(by_name_line.get((base, line), []))
        if not cands:
            continue
        if len(wfns) == 1 and len(cands) == 1:
            result[wfns[0].wasm_index] = cands[0]
            continue
        # Prefer reachable / specialized candidates
        cands.sort(key=lambda f: (not f.is_specialization, not bool(f.flags & F_REACHABLE), f.node_id))
        used: Set[int] = set()
        for wfn in wfns:
            best: Optional[IrFunction] = None
            best_score = -10**9
            for cand in cands:
                if cand.node_id in used:
                    continue
                sc = _score_ir_wasm_match(cand, ir, wfn)
                if sc > best_score:
                    best_score = sc
                    best = cand
            if best is not None:
                used.add(best.node_id)
                result[wfn.wasm_index] = best
            elif cands:
                result[wfn.wasm_index] = cands[0]
    return result


def _attribute_data_segments(
    wasm_mod: wd.WasmModule, ir: Optional[IrProgram]
) -> List[DataAttribution]:
    """Attribute bytes in Wasm data segments to embed_file/embed_shader payloads vs static data."""
    attributions: List[DataAttribution] = []
    # Track claimed byte spans per segment: seg_idx -> list of (start, end)
    claimed: Dict[int, List[Tuple[int, int]]] = {seg.index: [] for seg in wasm_mod.data_segments}

    if ir is not None:
        # Match largest embedded payloads first so substrings don't shadow larger embeds
        embeds_sorted = sorted(
            [e for e in ir.embeds if e.data and len(e.data) > 0],
            key=lambda e: -len(e.data or b""),
        )
        for emb in embeds_sorted:
            assert emb.data is not None
            payload = emb.data
            plen = len(payload)
            for seg in wasm_mod.data_segments:
                if plen > seg.size:
                    continue
                search_from = 0
                found_at = -1
                while True:
                    idx = seg.data.find(payload, search_from)
                    if idx < 0:
                        break
                    # Check overlap with already claimed ranges
                    end_idx = idx + plen
                    if any(not (end_idx <= cs or idx >= ce) for cs, ce in claimed[seg.index]):
                        search_from = idx + 1
                        continue
                    found_at = idx
                    break
                if found_at >= 0:
                    claimed[seg.index].append((found_at, found_at + plen))
                    if emb.kind == "embed_shader" and emb.inline_stage:
                        label = f'embed_shader("{emb.inline_stage}", inline)'
                    else:
                        label = f'{emb.kind}("{emb.path}")'
                    if emb.binding:
                        label = f"{emb.binding} = {label}"
                    attributions.append(
                        DataAttribution(
                            kind=emb.kind,
                            label=label,
                            binding=emb.binding,
                            path=emb.path,
                            source=emb.source,
                            line=emb.line,
                            segment_index=seg.index,
                            segment_offset=found_at,
                            size=plen,
                        )
                    )
                    break

    # Remaining unclaimed bytes per segment
    for seg in wasm_mod.data_segments:
        used_bytes = sum(ce - cs for cs, ce in claimed[seg.index])
        rem = seg.size - used_bytes
        if rem > 0:
            off_label = f"offset={seg.offset}" if seg.offset is not None else seg.offset_expr
            attributions.append(
                DataAttribution(
                    kind="static_data",
                    label=f"data[{seg.index}] ({seg.mode} {off_label}) static literals/tables",
                    binding="",
                    path="",
                    source="",
                    line=0,
                    segment_index=seg.index,
                    segment_offset=0,
                    size=rem,
                )
            )
    return attributions


def match_function_filter(rec: FunctionRecord, filters: Sequence[str]) -> bool:
    """Return True if rec matches any --fn filter (exact or substring, case-sensitive)."""
    if not filters:
        return True
    haystacks = [rec.name, rec.display_name, rec.origin_name]
    for filt in filters:
        for h in haystacks:
            if h and (h == filt or filt in h):
                return True
    return False


def _kill_and_reap(proc: Optional[subprocess.Popen[bytes]]) -> None:
    if proc is None:
        return
    try:
        if proc.poll() is None:
            proc.kill()
    except OSError:
        pass
    try:
        proc.communicate(timeout=5)
    except Exception:
        try:
            proc.wait(timeout=5)
        except Exception:
            pass


def _run_goosew_pair(
    wasm_cmd: Sequence[str],
    ir_cmd: Optional[Sequence[str]],
    env: Dict[str, str],
    timeout: float,
) -> Optional[bytes]:
    """Run goosew Wasm build (and optional --dump-ir) in parallel with guaranteed cleanup on timeout."""
    wasm_proc: Optional[subprocess.Popen[bytes]] = None
    ir_proc: Optional[subprocess.Popen[bytes]] = None
    deadline = time.monotonic() + timeout
    try:
        wasm_proc = subprocess.Popen(
            list(wasm_cmd), stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env
        )
        if ir_cmd is not None:
            ir_proc = subprocess.Popen(
                list(ir_cmd), stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env
            )

        rem = max(0.01, deadline - time.monotonic())
        try:
            _, wasm_err = wasm_proc.communicate(timeout=rem)
        except subprocess.TimeoutExpired:
            _kill_and_reap(wasm_proc)
            _kill_and_reap(ir_proc)
            raise CompileError("goosew", 124, f"timed out after {timeout:g}s") from None

        if wasm_proc.returncode != 0:
            _kill_and_reap(ir_proc)
            raise CompileError("goosew", wasm_proc.returncode, wasm_err.decode("utf-8", "replace"))

        if ir_proc is None:
            return None

        rem = max(0.01, deadline - time.monotonic())
        try:
            ir_out, ir_err = ir_proc.communicate(timeout=rem)
        except subprocess.TimeoutExpired:
            _kill_and_reap(ir_proc)
            raise CompileError("goosew --dump-ir", 124, f"timed out after {timeout:g}s") from None

        if ir_proc.returncode != 0:
            raise CompileError("goosew --dump-ir", ir_proc.returncode, ir_err.decode("utf-8", "replace"))
        return ir_out
    except BaseException:
        _kill_and_reap(wasm_proc)
        _kill_and_reap(ir_proc)
        raise


def compile_and_analyze(
    entry_path: str,
    *,
    opt: str = "-O2",
    goosew_flags: Sequence[str] = (),
    need_ir: bool = True,
    need_aot: bool = True,
    need_wasm_disasm: bool = False,
    need_x64_disasm: bool = False,
    fn_filters: Sequence[str] = (),
    timeout: float = 240.0,
) -> ProgramAnalysis:
    """Compile a Goose program and return unified IR, Wasm, and AOT x64 analysis."""
    entry = Path(entry_path)
    if not entry.is_file():
        raise FileNotFoundError(f"entry file not found: {entry_path}")

    goosew_bin, wtime_bin = compiler_paths()
    env = dict(os.environ)
    if "--daemon" not in goosew_flags:
        env["GOOSEW_DAEMON"] = "0"

    extra = list(goosew_flags)
    has_jobs = any(f == "-j" or f == "--jobs" or f.startswith("--jobs=") or f.startswith("-j") for f in extra)
    jobs_flags = [] if has_jobs else ["--jobs", "1"]

    # Detect stdlib dir next to goosew binary
    stdlib_dir: Optional[str] = None
    try:
        cand_stdlib = Path(goosew_bin).resolve().parent / "stdlib"
        if cand_stdlib.is_dir():
            stdlib_dir = str(cand_stdlib)
    except OSError:
        pass

    with tempfile.TemporaryDirectory(prefix="goose-tools-") as tmpdir:
        tmp = Path(tmpdir)
        wasm_path = tmp / "out.wasm"
        stats_path = tmp / "stats.json"
        ir_wasm_path = tmp / "ir.wasm"
        elf_path = tmp / "out.elf"
        map_path = tmp / "out.elf.map"

        wasm_cmd = [
            goosew_bin,
            str(entry),
            "--target",
            "wasm-direct",
            "--wasm-bundled-host",
            "--wasm-names",
            "--wasm-stats",
            str(stats_path),
            opt,
            *jobs_flags,
            *extra,
            "-o",
            str(wasm_path),
        ]
        ir_cmd = [
            goosew_bin,
            str(entry),
            "--dump-ir",
            "--target",
            "wasm-direct",
            "--wasm-bundled-host",
            opt,
            *jobs_flags,
            *extra,
            "-o",
            str(ir_wasm_path),
        ]

        ir_out = _run_goosew_pair(wasm_cmd, ir_cmd if need_ir else None, env, timeout)
        ir_prog: Optional[IrProgram] = None
        if ir_out is not None and ir_out.strip():
            ir_prog = IrProgram(json.loads(ir_out.decode("utf-8", "replace")))

        wasm_bytes = wasm_path.read_bytes()
        wasm_mod = wd.decode_module(wasm_bytes)
        stats: Dict[str, Any] = json.loads(stats_path.read_text(encoding="utf-8"))

        # Align Wasm functions <-> stats <-> IR before ELF parsing so we know which functions match fn_filters
        stats_map, consumed_stats = _match_stats_entries(
            wasm_mod, stats.get("function_names", []), ir_prog
        )
        ir_map = _match_ir_functions(wasm_mod, stats_map, ir_prog)
        all_names = wasm_mod.all_func_names()

        # Build display names first (for call target comments and --fn filtering)
        display_names: Dict[int, str] = dict(all_names)
        for fn in wasm_mod.functions:
            ir_fn = ir_map.get(fn.wasm_index)
            if ir_fn and ir_fn.type_args:
                base = fn.name or ir_fn.name
                display_names[fn.wasm_index] = f"{base}<{', '.join(ir_fn.type_args)}>"

        # Determine targeted wasm indices for x64 disassembly
        target_indices: Optional[Set[int]] = None
        if need_x64_disasm and fn_filters:
            target_indices = set()
            for fn in wasm_mod.functions:
                nm = fn.name or f"wasm_func_{fn.wasm_index}"
                dnm = display_names.get(fn.wasm_index, nm)
                ir_fn = ir_map.get(fn.wasm_index)
                onm = ir_fn.origin_name if ir_fn else ""
                if any(
                    f in h
                    for f in fn_filters
                    for h in (nm, dnm, onm)
                    if h
                ):
                    target_indices.add(fn.wasm_index)

        # For small modules in inspect summary mode, populate x64 insn counts cheaply in one pass.
        disasm_all_x64 = bool(need_x64_disasm and not fn_filters)
        elf_info: Optional[ElfInfo] = None
        if need_aot:
            try:
                aot_proc = subprocess.run(
                    [wtime_bin, str(wasm_path), "--backend", "x64", "--function-map", "-o", str(elf_path)],
                    capture_output=True,
                    text=True,
                    timeout=timeout,
                )
            except subprocess.TimeoutExpired:
                raise CompileError("wtime-aot", 124, f"timed out after {timeout:g}s") from None
            if aot_proc.returncode != 0:
                raise CompileError("wtime-aot", aot_proc.returncode, aot_proc.stderr)
            elf_info = parse_elf_and_map(
                str(elf_path),
                str(map_path),
                wasm_mod,
                disassemble_indices=target_indices,
                disassemble_all=disasm_all_x64,
                func_names=display_names,
            )

        # Build unified FunctionRecord list for defined Wasm functions
        records: List[FunctionRecord] = []
        matched_ir_ids: Set[int] = set()
        for fn in wasm_mod.functions:
            st = stats_map.get(fn.wasm_index)
            ir_fn = ir_map.get(fn.wasm_index)
            if ir_fn is not None:
                matched_ir_ids.add(ir_fn.node_id)

            raw_name = fn.name or f"wasm_func_{fn.wasm_index}"
            is_rt_helper = fn.name is None
            disp_name = display_names.get(fn.wasm_index, raw_name)
            source = str(st.get("source", "")) if st else (ir_fn.source if ir_fn else "")
            line = int(st.get("line", 0)) if st else (ir_fn.line if ir_fn else 0)
            file_cat, disp_src = classify_source(source, stdlib_dir)

            # Determine if we should decode full Wasm instructions
            want_full_this = (
                need_wasm_disasm
                and (
                    not fn_filters
                    or any(
                        f in h
                        for f in fn_filters
                        for h in (raw_name, disp_name, ir_fn.origin_name if ir_fn else "")
                        if h
                    )
                )
            )
            insns = wd.decode_instructions(fn.code_bytes, display_names, wasm_mod.types)
            istats = wd.instruction_stats(insns)
            w_disasm = (
                wd.format_function_disasm(wasm_mod, fn, insns=insns, display_name=disp_name)
                if want_full_this
                else ""
            )

            elf_fc = elf_info.func_map.get(fn.wasm_index) if elf_info else None
            x64_bytes = elf_fc.size if elf_fc else 0
            x64_unique = elf_fc.unique_size if elf_fc else 0
            x64_insns = elf_fc.insn_count if elf_fc else None
            x64_addr = elf_fc.address if elf_fc else 0
            x64_status = elf_fc.status if elf_fc else "none"
            x64_shared = elf_fc.shared_with if elf_fc else ()
            x64_disasm = elf_fc.disasm_lines if elf_fc else ()

            is_spec = bool(ir_fn and ir_fn.is_specialization)
            origin_name = ""
            origin_source = ""
            origin_line = 0
            if ir_fn and ir_fn.is_specialization:
                # Preserve namespace prefix if fn.name has one
                ns_prefix = f"{raw_name.rsplit('::', 1)[0]}::" if "::" in raw_name else ""
                origin_name = (
                    f"{ns_prefix}{ir_fn.origin_name}"
                    if ns_prefix and "::" not in ir_fn.origin_name
                    else ir_fn.origin_name
                )
                origin_source = ir_fn.origin_source
                origin_line = ir_fn.origin_line

            want_ir_text = (
                need_ir
                and ir_prog is not None
                and ir_fn is not None
                and (
                    not fn_filters
                    or any(f in h for f in fn_filters for h in (raw_name, disp_name, origin_name) if h)
                )
            )
            ir_text = ir_prog.format_function_ir(ir_fn) if (want_ir_text and ir_fn and ir_prog) else ""

            records.append(
                FunctionRecord(
                    wasm_index=fn.wasm_index,
                    def_index=fn.def_index,
                    name=raw_name,
                    display_name=disp_name,
                    source=source,
                    display_source=disp_src,
                    file_category=file_cat,
                    line=line,
                    wasm_bytes=fn.body_size,
                    wasm_encoded_bytes=fn.encoded_size,
                    wasm_insns=int(istats["instruction_count"]),
                    wasm_locals=fn.local_count,
                    wasm_params=fn.params,
                    wasm_results=fn.results,
                    wasm_histogram=dict(istats["histogram"]),
                    wasm_callees=tuple(istats["callees"]),
                    x64_bytes=x64_bytes,
                    x64_unique_bytes=x64_unique,
                    x64_insns=x64_insns,
                    x64_addr=x64_addr,
                    x64_status=x64_status,
                    x64_shared_with=x64_shared,
                    ir_signature=ir_fn.signature if ir_fn else "",
                    ir_type_sig=ir_fn.type_signature if ir_fn else "",
                    is_import=False,
                    is_runtime_helper=is_rt_helper,
                    is_inline=bool(ir_fn and ir_fn.is_inline),
                    is_specialization=is_spec,
                    origin_name=origin_name,
                    origin_source=origin_source,
                    origin_line=origin_line,
                    type_args=ir_fn.type_args if ir_fn else (),
                    ir_node_id=ir_fn.node_id if ir_fn else -1,
                    ir_node_count=ir_fn.ir_node_count if ir_fn else 0,
                    const_for_count=ir_fn.const_for_count if ir_fn else 0,
                    const_for_iterations=ir_fn.const_for_iterations if ir_fn else 0,
                    const_for_nodes=ir_fn.const_for_nodes if ir_fn else 0,
                    inline_calls=ir_fn.inline_calls if ir_fn else (),
                    wasm_disasm=w_disasm,
                    x64_disasm=x64_disasm,
                    ir_text=ir_text,
                )
            )

        # Also record functions present in stats.json (e.g. `inline fn` or inlined generics)
        # that were NOT consumed by emitted Wasm functions, binding each to a distinct unused IR node.
        used_ir_ids: Set[int] = set(matched_ir_ids)
        inlined_records: List[FunctionRecord] = []
        for st_idx, entry_st in enumerate(stats.get("function_names", [])):
            if st_idx in consumed_stats:
                continue
            nm = str(entry_st.get("name", ""))
            src = str(entry_st.get("source", ""))
            line = int(entry_st.get("line", 0))
            file_cat, disp_src = classify_source(src, stdlib_dir)
            src_norm = _norm_path(src)
            base = nm.split("::")[-1]
            ir_fn: Optional[IrFunction] = None
            if ir_prog is not None:
                # 1. Exact node ID match when stats.id carries the IR node id (e.g. classic backend).
                st_id = int(entry_st.get("id", -1))
                cand_by_id = ir_prog.functions_by_id.get(st_id)
                if (
                    cand_by_id is not None
                    and cand_by_id.node_id not in used_ir_ids
                    and not cand_by_id.is_generic
                    and cand_by_id.name == base
                    and cand_by_id.line == line
                    and (not src_norm or cand_by_id.source_norm == src_norm)
                ):
                    ir_fn = cand_by_id
                # 2. Otherwise pick the next unused concrete IR node at (base, source, line).
                if ir_fn is None:
                    unused_cands = [
                        cand
                        for cand in ir_prog.functions
                        if cand.node_id not in used_ir_ids
                        and not cand.is_generic
                        and cand.name == base
                        and cand.line == line
                        and (not src_norm or cand.source_norm == src_norm)
                    ]
                    if unused_cands:
                        unused_cands.sort(
                            key=lambda f: (
                                not f.is_specialization,
                                not bool(f.flags & F_REACHABLE),
                                f.node_id,
                            )
                        )
                        ir_fn = unused_cands[0]
                if ir_fn is not None:
                    used_ir_ids.add(ir_fn.node_id)

            ns_prefix = f"{nm.rsplit('::', 1)[0]}::" if "::" in nm else ""
            if ir_fn is not None and ir_fn.type_args:
                disp_name = f"{nm}<{', '.join(ir_fn.type_args)}>"
            else:
                disp_name = nm
            orig_name = ""
            if ir_fn is not None and ir_fn.is_specialization:
                orig_name = (
                    f"{ns_prefix}{ir_fn.origin_name}"
                    if ns_prefix and "::" not in ir_fn.origin_name
                    else ir_fn.origin_name
                )

            ir_text = ""
            if ir_prog is not None and ir_fn is not None and (
                not fn_filters
                or any(f in h for f in fn_filters for h in (nm, disp_name, orig_name) if h)
            ):
                ir_text = ir_prog.format_function_ir(ir_fn)
            inlined_records.append(
                FunctionRecord(
                    wasm_index=-1,
                    def_index=-1,
                    name=nm,
                    display_name=disp_name,
                    source=src,
                    display_source=disp_src,
                    file_category=file_cat,
                    line=line,
                    wasm_bytes=0,
                    wasm_encoded_bytes=0,
                    wasm_insns=0,
                    wasm_locals=0,
                    wasm_params=(),
                    wasm_results=(),
                    wasm_histogram={},
                    wasm_callees=(),
                    x64_bytes=0,
                    x64_unique_bytes=0,
                    x64_insns=0,
                    x64_addr=0,
                    x64_status="inlined",
                    x64_shared_with=(),
                    ir_signature=ir_fn.signature if ir_fn else "",
                    ir_type_sig=ir_fn.type_signature if ir_fn else "",
                    is_inlined_away=True,
                    is_inline=bool(ir_fn and ir_fn.is_inline),
                    is_specialization=bool(ir_fn and ir_fn.is_specialization),
                    origin_name=orig_name,
                    origin_source=ir_fn.origin_source if ir_fn else "",
                    origin_line=ir_fn.origin_line if ir_fn else 0,
                    type_args=ir_fn.type_args if ir_fn else (),
                    ir_node_id=ir_fn.node_id if ir_fn else -1,
                    ir_node_count=ir_fn.ir_node_count if ir_fn else 0,
                    const_for_count=ir_fn.const_for_count if ir_fn else 0,
                    const_for_iterations=ir_fn.const_for_iterations if ir_fn else 0,
                    const_for_nodes=ir_fn.const_for_nodes if ir_fn else 0,
                    inline_calls=ir_fn.inline_calls if ir_fn else (),
                    ir_text=ir_text,
                )
            )

        data_attrs = _attribute_data_segments(wasm_mod, ir_prog)

        return ProgramAnalysis(
            entry=str(entry),
            opt=opt,
            goosew_flags=tuple(goosew_flags),
            wasm_module=wasm_mod,
            stats=stats,
            ir=ir_prog,
            elf=elf_info,
            functions=records,
            inlined_functions=inlined_records,
            data_attributions=data_attrs,
            stdlib_dir=stdlib_dir,
        )
