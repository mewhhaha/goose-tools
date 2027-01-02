"""Profile and tune Wasm data regions and sparse stacks for a trusted Goose program.

This command compiles and EXECUTES the trusted Goose program via goosew and
wtime-aot. Run only on trusted local code. Ordinary lint never executes code.
"""
import argparse
from collections import deque
import hashlib
import json
import math
import os
from pathlib import Path
import secrets
import shlex
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import threading
import time

ENV = dict(os.environ, GOOSEW_DAEMON="0")
GOOSEW = os.environ.get("GOOSEW", "goosew")
WTIME = os.environ.get("WTIME_AOT", "wtime-aot")

PAGE_SIZE = 65536
DEFAULT_FIXED_MAX_PAGES = 256
EXPANDED_FIXED_MAX_PAGES = 4096
SPARSE_GUARD_BYTES = 65536
MIN_SPARSE_RESERVE_BYTES = 128 * 1024
EXEC_TIMEOUT_SEC = 180

# Thresholds for region health diagnostics.
NEAR_EXHAUSTION_PCT = 80.0
UNDERUTILIZED_PCT = 5.0
UNDERUTILIZED_MIN_CAPACITY = 65536

# IR constants (mirroring src/frontend/model.goose).
N_FUNCTION = 3
N_STRUCT = 5
N_FIELD = 6
TY_VOID = 1
TY_BOOL = 2
TY_INT = 3
TY_FLOAT = 4
TY_ARRAY = 5
TY_SLICE = 6
TY_REF = 7
TY_STRUCT = 8
TY_ENUM = 9
A_FIXED = 0
A_VAR = 1
A_LIMITED = 2
A_GROW = 3
A_GROWSHRINK = 4
A_SLICE = 5
S_FUNCTION = 1
S_GLOBAL = 2
S_PARAMETER = 4
S_MUTABLE = 8
S_TYPE = 16
S_EXTERN = 32
S_BUILTIN = 64
F_ROOT = 8796093022208


# ---- Binary Wasm helpers ---------------------------------------------------

def read_uleb(buf, pos):
    val = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if not (b & 0x80):
            return val, pos
        shift += 7


def read_sleb(buf, pos):
    val = 0
    shift = 0
    while True:
        b = buf[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        shift += 7
        if not (b & 0x80):
            if b & 0x40:
                val -= 1 << shift
            return val, pos


def enc_uleb(val):
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        if val:
            out.append(b | 0x80)
        else:
            out.append(b)
            return bytes(out)


def enc_sleb(val):
    out = bytearray()
    while True:
        b = val & 0x7F
        val >>= 7
        if (val == 0 and not (b & 0x40)) or (val == -1 and (b & 0x40)):
            out.append(b)
            return bytes(out)
        out.append(b | 0x80)


def enc_section(sid, payload):
    return bytes([sid]) + enc_uleb(len(payload)) + payload


def parse_wasm_sections(buf):
    if len(buf) < 8 or buf[:4] != b"\x00asm":
        raise ValueError("invalid Wasm binary header")
    pos = 8
    raw = []
    secs = {}
    custom = {}
    while pos < len(buf):
        sid = buf[pos]
        pos += 1
        sz, pos = read_uleb(buf, pos)
        pay = buf[pos:pos + sz]
        pos += sz
        raw.append((sid, pay))
        if sid == 0:
            nl, o = read_uleb(pay, 0)
            cname = pay[o:o + nl].decode("utf-8", "replace")
            custom[cname] = pay[o + nl:]
        else:
            secs[sid] = pay
    return raw, secs, custom


def parse_types(payload):
    types = []
    cnt, o = read_uleb(payload, 0)
    for _ in range(cnt):
        start = o
        if payload[o] != 0x60:
            raise ValueError(f"unsupported Wasm type form {payload[o]:#x}")
        o += 1
        np, o = read_uleb(payload, o)
        params = bytes(payload[o:o + np])
        o += np
        nr, o = read_uleb(payload, o)
        results = bytes(payload[o:o + nr])
        o += nr
        types.append((params, results, bytes(payload[start:o])))
    return types


def parse_imports(payload):
    func_imports = {}
    func_import_types = {}
    num_imp_funcs = 0
    cnt, o = read_uleb(payload, 0)
    for _ in range(cnt):
        ml, o = read_uleb(payload, o)
        mod = payload[o:o + ml].decode("utf-8", "replace")
        o += ml
        nl, o = read_uleb(payload, o)
        nm = payload[o:o + nl].decode("utf-8", "replace")
        o += nl
        kind = payload[o]
        o += 1
        if kind == 0:
            tidx, o = read_uleb(payload, o)
            func_imports[f"{mod}.{nm}"] = num_imp_funcs
            func_import_types[num_imp_funcs] = tidx
            num_imp_funcs += 1
        elif kind == 1:
            o += 1
            fl, o = read_uleb(payload, o)
            _, o = read_uleb(payload, o)
            if fl & 1:
                _, o = read_uleb(payload, o)
        elif kind == 2:
            fl, o = read_uleb(payload, o)
            _, o = read_uleb(payload, o)
            if fl & 1:
                _, o = read_uleb(payload, o)
            if fl & 8:
                _, o = read_uleb(payload, o)
        elif kind == 3:
            o += 2
        elif kind == 4:
            o += 1
            _, o = read_uleb(payload, o)
        else:
            raise ValueError(f"unsupported Wasm import kind {kind}")
    return func_imports, func_import_types, num_imp_funcs


def parse_memories(payload):
    mems = []
    cnt, o = read_uleb(payload, 0)
    for _ in range(cnt):
        fl = payload[o]
        o += 1
        mn, o = read_uleb(payload, o)
        mx = None
        if fl & 1:
            mx, o = read_uleb(payload, o)
        ps = None
        if fl & 8:
            ps, o = read_uleb(payload, o)
        mems.append({
            "flags": fl,
            "is_mem64": bool(fl & 4),
            "min_pages": mn,
            "max_pages": mx,
            "page_size_log2": ps,
        })
    return mems


def parse_const_expr(payload, o):
    op = payload[o]
    o += 1
    if op in (0x41, 0x42):
        val, o = read_sleb(payload, o)
    elif op == 0x43:
        val = struct.unpack("<f", payload[o:o + 4])[0]
        o += 4
    elif op == 0x44:
        val = struct.unpack("<d", payload[o:o + 8])[0]
        o += 8
    elif op == 0x23:
        val, o = read_uleb(payload, o)
    elif op == 0xD0:
        val, o = read_sleb(payload, o)
    elif op == 0xD2:
        val, o = read_uleb(payload, o)
    else:
        raise ValueError(f"unsupported const expr opcode {op:#x}")
    if payload[o] != 0x0B:
        raise ValueError(f"expected end (0x0b) in const expr, got {payload[o]:#x}")
    return val, o + 1


def parse_globals(payload):
    out = []
    cnt, o = read_uleb(payload, 0)
    for idx in range(cnt):
        vt = payload[o]
        mut = payload[o + 1]
        o += 2
        val, o = parse_const_expr(payload, o)
        out.append({"idx": idx, "valtype": vt, "mutable": bool(mut), "init": val})
    return out


def parse_exports(payload):
    items = []
    mapping = {}
    cnt, o = read_uleb(payload, 0)
    for _ in range(cnt):
        nl, o = read_uleb(payload, o)
        nm = payload[o:o + nl].decode("utf-8", "replace")
        o += nl
        kind = payload[o]
        o += 1
        idx, o = read_uleb(payload, o)
        items.append((nm, kind, idx))
        mapping[nm] = (kind, idx)
    return items, mapping


def parse_name_section(payload):
    fnames = {}
    o = 0
    while o < len(payload):
        sub = payload[o]
        o += 1
        ssz, o = read_uleb(payload, o)
        sp = payload[o:o + ssz]
        o += ssz
        if sub == 1:
            cnt, o2 = read_uleb(sp, 0)
            for _ in range(cnt):
                idx, o2 = read_uleb(sp, o2)
                nl, o2 = read_uleb(sp, o2)
                fnames[idx] = sp[o2:o2 + nl].decode("utf-8", "replace")
                o2 += nl
    return fnames


def parse_data_segments(payload):
    segs = []
    cnt, o = read_uleb(payload, 0)
    for _ in range(cnt):
        mode, o = read_uleb(payload, o)
        memidx = 0
        addr = None
        if mode == 0:
            addr, o = parse_const_expr(payload, o)
        elif mode == 2:
            memidx, o = read_uleb(payload, o)
            addr, o = parse_const_expr(payload, o)
        elif mode != 1:
            raise ValueError(f"unsupported data segment mode {mode}")
        dlen, o = read_uleb(payload, o)
        data = bytes(payload[o:o + dlen])
        o += dlen
        segs.append({"mode": mode, "mem": memidx, "addr": addr, "data": data})
    return segs


def parse_code_bodies(payload):
    bodies = []
    cnt, o = read_uleb(payload, 0)
    for _ in range(cnt):
        bsz, o = read_uleb(payload, o)
        bodies.append(payload[o:o + bsz])
        o += bsz
    return bodies


def skip_locals(body):
    o = 0
    nl, o = read_uleb(body, o)
    for _ in range(nl):
        _, o = read_uleb(body, o)
        o += 1
    return o


def _skip_memarg(body, k):
    flags, k = read_uleb(body, k)
    if flags & 0x40:
        _, k = read_uleb(body, k)
    off, k = read_uleb(body, k)
    return off, k


def iter_wasm_ops(body, start=None):
    """Yield (op_start, op_end, opcode, operand) for every instruction in a Wasm body."""
    k = skip_locals(body) if start is None else start
    n = len(body)
    while k < n:
        op_start = k
        op = body[k]
        k += 1
        operand = None
        if op in (0x02, 0x03, 0x04):
            operand, k = read_sleb(body, k)
        elif op in (0x0C, 0x0D, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x3F, 0x40, 0xD2):
            operand, k = read_uleb(body, k)
        elif op == 0x0E:
            tc, k = read_uleb(body, k)
            for _ in range(tc + 1):
                _, k = read_uleb(body, k)
            operand = tc
        elif op == 0x11:
            tidx, k = read_uleb(body, k)
            _, k = read_uleb(body, k)
            operand = tidx
        elif op == 0x1C:
            vc, k = read_uleb(body, k)
            k += vc
            operand = vc
        elif 0x28 <= op <= 0x3E:
            operand, k = _skip_memarg(body, k)
        elif op in (0x41, 0x42, 0xD0):
            operand, k = read_sleb(body, k)
        elif op == 0x43:
            k += 4
        elif op == 0x44:
            k += 8
        elif op == 0xFC:
            sub, k = read_uleb(body, k)
            operand = sub
            if sub in (8, 10, 12, 14):
                _, k = read_uleb(body, k)
                _, k = read_uleb(body, k)
            elif sub in (9, 11, 13, 15, 16, 17):
                _, k = read_uleb(body, k)
        elif op == 0xFD:
            sub, k = read_uleb(body, k)
            operand = sub
            if sub <= 11 or sub in (92, 93):
                _, k = _skip_memarg(body, k)
            elif sub in (12, 13):
                k += 16
            elif 21 <= sub <= 34:
                k += 1
            elif 84 <= sub <= 91:
                _, k = _skip_memarg(body, k)
                k += 1
        elif op == 0xFE:
            sub, k = read_uleb(body, k)
            operand = sub
            if sub == 3:
                k += 1
            else:
                _, k = _skip_memarg(body, k)
        yield op_start, k, op, operand


def rewrite_calls_in_body(body, call_map):
    """Rewrite direct `call old_idx` -> `call new_idx` inside a Wasm function body."""
    loc_end = skip_locals(body)
    out = bytearray(body[:loc_end])
    pos = loc_end
    changed = False
    for op_start, op_end, op, operand in iter_wasm_ops(body, start=loc_end):
        if op == 0x10 and operand in call_map:
            out.extend(body[pos:op_start])
            out.append(0x10)
            out.extend(enc_uleb(call_map[operand]))
            pos = op_end
            changed = True
    if not changed:
        return body
    out.extend(body[pos:])
    return bytes(out)


# ---- Static region table & IR attribution ----------------------------------

def parse_region_table_from_wasm(wasm_bytes):
    """Extract region table / metadata, globals, memories, and exports from a Wasm module."""
    _, secs, custom = parse_wasm_sections(wasm_bytes)
    mems = parse_memories(secs[5]) if 5 in secs else []
    is_mem64 = mems[0]["is_mem64"] if mems else False
    globals_list = parse_globals(secs[6]) if 6 in secs else []
    _, exports = parse_exports(secs[7]) if 7 in secs else ([], {})
    segs = parse_data_segments(secs[11]) if 11 in secs else []
    fnames = parse_name_section(custom["name"]) if "name" in custom else {}
    func_imports, _, num_imp_funcs = parse_imports(secs[2]) if 2 in secs else ({}, {}, 0)

    has_region_table = "goose.region_table" in exports and "goose.region_count" in exports
    has_region_meta = "goose.region_meta" in exports

    info = {
        "wasm_bytes": len(wasm_bytes),
        "is_mem64": is_mem64,
        "memories": mems,
        "globals": globals_list,
        "exports": exports,
        "func_names": fnames,
        "func_imports": func_imports,
        "num_imp_funcs": num_imp_funcs,
        "has_regions": has_region_table,
        "has_region_meta": has_region_meta,
        "region_count": 0,
        "global_region_count": 0,
        "activation_stack_base": globals_list[0]["init"] if globals_list else 0,
        "activation_stack_limit": globals_list[1]["init"] if len(globals_list) > 1 else 0,
        "regions": [],
    }
    if not has_region_table:
        return info

    rcount = globals_list[exports["goose.region_count"][1]]["init"]
    rtbl_addr = globals_list[exports["goose.region_table"][1]]["init"]
    if "goose.region_active" in exports:
        gcount = globals_list[exports["goose.region_active"][1]]["init"]
    elif len(globals_list) > 3:
        gcount = globals_list[3]["init"]
    else:
        gcount = 0

    info["region_count"] = rcount
    info["global_region_count"] = gcount

    def read_static_bytes(addr, length):
        for seg in segs:
            if seg["mode"] in (0, 2) and seg["mem"] == 0 and seg["addr"] is not None:
                s0 = seg["addr"]
                s1 = s0 + len(seg["data"])
                if s0 <= addr and addr + length <= s1:
                    off = addr - s0
                    return seg["data"][off:off + length]
        return None

    regions = []
    if has_region_meta:
        rmeta_addr = globals_list[exports["goose.region_meta"][1]]["init"]
        raw_meta = read_static_bytes(rmeta_addr, rcount * 32)
        raw_tbl = read_static_bytes(rtbl_addr, (rcount + 1) * 8)
        tbl_vals = struct.unpack(f"<{rcount + 1}Q", raw_tbl) if raw_tbl else None
        for i in range(rcount):
            top, lim, base, hw = struct.unpack("<4Q", raw_meta[i * 32:(i + 1) * 32])
            end = tbl_vals[i + 1] if tbl_vals else lim
            regions.append({
                "id": i,
                "start": base,
                "end": end,
                "limit": lim,
                "reserved_bytes": end - base,
                "capacity_bytes": lim - base,
            })
        if tbl_vals:
            info["activation_stack_limit"] = tbl_vals[0]
    else:
        elem_sz = 8 if is_mem64 else 4
        footer_sz = 32 if is_mem64 else 16
        fmt = f"<{rcount + 1}Q" if is_mem64 else f"<{rcount + 1}I"
        raw_tbl = read_static_bytes(rtbl_addr, (rcount + 1) * elem_sz)
        if raw_tbl is None:
            raise ValueError("unable to locate goose.region_table in static data segments")
        tbl_vals = struct.unpack(fmt, raw_tbl)
        info["activation_stack_limit"] = tbl_vals[0]
        for i in range(rcount):
            start = tbl_vals[i]
            end = tbl_vals[i + 1]
            reserved = max(0, end - start)
            regions.append({
                "id": i,
                "start": start,
                "end": end,
                "limit": max(start, end - footer_sz),
                "reserved_bytes": reserved,
                "capacity_bytes": max(0, reserved - footer_sz),
            })

    info["regions"] = regions
    return info


def ir_type_name(types, nodes, tokens, tid, depth=0):
    if tid < 0 or tid >= len(types) or depth > 12:
        return "?"
    t = types[tid]
    k = t["kind"]
    if k == TY_VOID:
        return "void"
    if k == TY_BOOL:
        return "bool"
    if k == TY_INT:
        sign = "u" if (t["flags"] & 1) else "i"
        return f"{sign}{t['size'] * 8}"
    if k == TY_FLOAT:
        return f"f{t['size'] * 8}"
    if k == TY_ARRAY:
        elem = ir_type_name(types, nodes, tokens, t["element"], depth + 1)
        ak = t["array_kind"]
        if ak == A_FIXED:
            return f"{elem}[{t['count']}]"
        if ak == A_VAR:
            return f"{elem}[]"
        if ak == A_LIMITED:
            return f"{elem}[..{t['count']}]" if t["count"] else f"{elem}[..]"
        if ak == A_GROW:
            return f"{elem}[>..]"
        if ak == A_GROWSHRINK:
            return f"{elem}[>..<]"
        return f"{elem}[:]"
    if k == TY_SLICE:
        elem = ir_type_name(types, nodes, tokens, t["element"], depth + 1)
        prefix = "const " if (t["flags"] & 4) else ""
        return f"{prefix}{elem}[:]"
    if k == TY_REF:
        elem = ir_type_name(types, nodes, tokens, t["element"], depth + 1)
        return f"{elem}?" if (t["flags"] & 2) else f"{elem}&"
    if k in (TY_STRUCT, TY_ENUM):
        decl = t["declaration"]
        if 0 <= decl < len(nodes):
            tk = nodes[decl]["token"]
            if 0 <= tk < len(tokens):
                return tokens[tk]["text"]
        return "struct" if k == TY_STRUCT else "enum"
    return f"type#{tid}"


def ir_owned_regions(types, nodes, tokens, tid, prefix="", depth=0):
    """Return list of (name_path, type_str) for each data region owned by a Goose value."""
    if tid < 0 or tid >= len(types) or depth > 12:
        return []
    t = types[tid]
    k = t["kind"]
    if k == TY_ARRAY:
        if t["array_kind"] in (A_VAR, A_GROW, A_GROWSHRINK):
            return [(prefix, ir_type_name(types, nodes, tokens, tid))]
        if t["array_kind"] == A_LIMITED and t["count"] == 0:
            return [(prefix, ir_type_name(types, nodes, tokens, tid))]
        return []
    if k == TY_STRUCT:
        decl = t["declaration"]
        if 0 <= decl < len(nodes):
            n = nodes[decl]
            is_root = bool(n["flags"] & F_ROOT)
            out = []
            fld = n["first"]
            while fld != -1:
                fn = nodes[fld]
                if fn["kind"] == N_FIELD:
                    fname = tokens[fn["token"]]["text"] if 0 <= fn["token"] < len(tokens) else "?"
                    sub = f"{prefix}.{fname}" if prefix else fname
                    out.extend(ir_owned_regions(types, nodes, tokens, fn["type_id"], sub, depth + 1))
                fld = fn["next"]
            if not is_root and out:
                # Non-root struct with a single resizable tail owns one region.
                return [(prefix, ir_type_name(types, nodes, tokens, tid))]
            return out
    return []


def map_regions_to_ir(wasm_bytes, wasm_info, ir_data, entry_path):
    """Map every static region ID (global and stack slot) to Goose symbols/types/locations."""
    rcount = wasm_info["region_count"]
    gcount = wasm_info["global_region_count"]
    if rcount == 0:
        return {}

    sources = ir_data.get("sources", []) if ir_data else []
    tokens = ir_data.get("tokens", []) if ir_data else []
    nodes = ir_data.get("nodes", []) if ir_data else []
    types = ir_data.get("types", []) if ir_data else []
    symbols = ir_data.get("symbols", []) if ir_data else []

    def rel_source(src_idx):
        if not (0 <= src_idx < len(sources)):
            return "?"
        p = Path(sources[src_idx])
        if p.resolve() == entry_path.resolve():
            return p.name
        if "stdlib" in p.parts:
            return f"stdlib/{p.name}"
        return p.name

    # Collect IR global and local region-owning descriptors.
    ir_globals = []
    ir_locals_by_line = {}
    ir_locals_by_fn_line = {}
    for sym in symbols:
        flags = sym["flags"]
        tid = sym["type_id"]
        tk_idx = sym["name_token"]
        if not (0 <= tk_idx < len(tokens)):
            continue
        tk = tokens[tk_idx]
        name = tk["text"]
        src_name = rel_source(tk["source"])
        line = tk["line"]
        if flags & S_GLOBAL:
            for path_name, tstr in ir_owned_regions(types, nodes, tokens, tid, name):
                ir_globals.append({
                    "label": path_name,
                    "type": tstr,
                    "source": src_name,
                    "line": line,
                })
        elif not (flags & (S_FUNCTION | S_TYPE | S_EXTERN | S_BUILTIN)):
            owner = sym["owner"]
            if 0 <= owner < len(nodes) and nodes[owner]["kind"] == N_FUNCTION:
                otk = nodes[owner]["token"]
                fn_name = tokens[otk]["text"] if 0 <= otk < len(tokens) else "?"
                for path_name, tstr in ir_owned_regions(types, nodes, tokens, tid, name):
                    rec = {
                        "function": fn_name,
                        "label": f"{fn_name}::{path_name}",
                        "var": path_name,
                        "type": tstr,
                        "source": src_name,
                        "line": line,
                    }
                    ir_locals_by_line.setdefault(line, []).append(rec)
                    ir_locals_by_fn_line.setdefault((fn_name, line), []).append(rec)

    # Scan Wasm code to locate static global region acquisitions in _start and
    # dynamic scoped region acquisitions + call graph across all functions.
    _, secs, _ = parse_wasm_sections(wasm_bytes)
    segs = parse_data_segments(secs[11]) if 11 in secs else []
    bodies = parse_code_bodies(secs[10]) if 10 in secs else []
    num_imp = wasm_info["num_imp_funcs"]
    fnames = wasm_info["func_names"]
    exports = wasm_info["exports"]
    start_fidx = exports["_start"][1] if "_start" in exports else -1
    rcount_glob = exports["goose.region_count"][1] if "goose.region_count" in exports else 8
    ractive_glob = (
        exports["goose.region_active"][1]
        if "goose.region_active" in exports
        else 3
    )

    err_addr = None
    for seg in segs:
        if seg["data"] == b"data-region count exhausted" and seg["addr"] is not None:
            err_addr = seg["addr"]
            break

    abort_rcnt_func = None
    parsed_ops = {}
    for i, body in enumerate(bodies):
        fidx = num_imp + i
        ops = [(op, val) for _, _, op, val in iter_wasm_ops(body)]
        parsed_ops[fidx] = ops
        if err_addr is not None and len(ops) <= 10:
            if any(op in (0x41, 0x42) and val == err_addr for op, val in ops):
                abort_rcnt_func = fidx

    global_acqs = []  # (rid, line)
    fn_dynamic_acqs = {}  # fidx -> list of (rel_offset, line)
    fn_calls = {}  # fidx -> list of (rel_offset, callee_fidx)

    if abort_rcnt_func is not None:
        for fidx, ops in parsed_ops.items():
            if fidx == start_fidx:
                for j, (op, val) in enumerate(ops):
                    if op == 0x10 and val == abort_rcnt_func and j >= 4:
                        line = ops[j - 1][1] if ops[j - 1][0] == 0x41 else None
                        rid = None
                        for back in range(2, min(10, j + 1)):
                            bop, bval = ops[j - back]
                            if bop == 0x41 and ops[j - back + 1][0] == 0x22:
                                rid = bval
                                break
                        if rid is not None:
                            global_acqs.append((rid, line))
                continue

            # Track local region-stack offset within each function.
            cur_depth = 0
            saved_locals = {}
            acqs = []
            calls = []
            for j, (op, val) in enumerate(ops):
                if op == 0x23 and val == ractive_glob:
                    if j + 1 < len(ops) and ops[j + 1][0] in (0x21, 0x22):
                        # Save current region_active depth unless this is an increment tee.
                        is_acq = (
                            j + 3 < len(ops)
                            and ops[j + 2][0] == 0x23
                            and ops[j + 2][1] == rcount_glob
                        )
                        if not is_acq:
                            saved_locals[ops[j + 1][1]] = cur_depth
                elif op == 0x24 and val == ractive_glob and j >= 1:
                    prev_op, prev_val = ops[j - 1]
                    if prev_op == 0x20 and prev_val in saved_locals:
                        cur_depth = saved_locals[prev_val]
                    elif prev_op == 0x6A and j >= 2 and ops[j - 2] == (0x41, 1):
                        cur_depth += 1
                elif op == 0x10 and val == abort_rcnt_func and j >= 4:
                    line = ops[j - 1][1] if ops[j - 1][0] == 0x41 else None
                    # Verify this is dynamic acquisition (reading ractive_glob).
                    is_dyn = any(
                        ops[j - b][0] == 0x23 and ops[j - b][1] == ractive_glob
                        for b in range(2, min(10, j + 1))
                    )
                    if is_dyn:
                        acqs.append((cur_depth, line))
                elif op == 0x10 and val >= num_imp and val != abort_rcnt_func:
                    calls.append((cur_depth, val))
            if acqs:
                fn_dynamic_acqs[fidx] = acqs
            if calls:
                fn_calls[fidx] = calls

    # Match global regions 0..gcount-1 to IR globals in order using line numbers.
    attribution = {}
    used_ir = [False] * len(ir_globals)
    cursor = 0
    for rid, line in sorted(global_acqs, key=lambda x: x[0]):
        if not (0 <= rid < rcount):
            continue
        matched = None
        if line is not None:
            for idx in range(cursor, len(ir_globals)):
                if not used_ir[idx] and ir_globals[idx]["line"] == line:
                    matched = idx
                    break
            if matched is None:
                for idx in range(len(ir_globals)):
                    if not used_ir[idx] and ir_globals[idx]["line"] == line:
                        matched = idx
                        break
        if matched is None and cursor < len(ir_globals) and not used_ir[cursor]:
            matched = cursor
        if matched is not None:
            used_ir[matched] = True
            cursor = max(cursor, matched + 1)
            g = ir_globals[matched]
            attribution[rid] = {
                "kind": "global",
                "label": g["label"],
                "type": g["type"],
                "location": f"{g['source']}:{g['line']}",
                "holders": [],
            }
        else:
            attribution[rid] = {
                "kind": "global",
                "label": f"global#{rid}",
                "type": "unknown",
                "location": f"line {line}" if line is not None else "",
                "holders": [],
            }

    # Propagate dynamic call-stack depths from _start / main to map scoped slots.
    stack_count = max(0, rcount - gcount)
    slot_holders = {gcount + d: [] for d in range(stack_count)}
    slot_seen = {gcount + d: set() for d in range(stack_count)}

    def resolve_local(fn_name, line):
        if line is None:
            return None
        cands = ir_locals_by_fn_line.get((fn_name, line))
        if cands:
            return cands
        cands = ir_locals_by_line.get(line)
        if cands:
            return cands
        return None

    roots = []
    if start_fidx in parsed_ops:
        for op, val in parsed_ops[start_fidx]:
            if op == 0x10 and val >= num_imp and val != abort_rcnt_func:
                roots.append((val, 0))
    if not roots:
        for fidx, nm in fnames.items():
            if nm == "main":
                roots.append((fidx, 0))

    visited = set()
    queue = deque(roots)
    while queue:
        fidx, base_depth = queue.popleft()
        if base_depth >= stack_count or (fidx, base_depth) in visited:
            continue
        visited.add((fidx, base_depth))
        fn_name = fnames.get(fidx, f"fn#{fidx}")
        for rel_off, line in fn_dynamic_acqs.get(fidx, ()):
            slot_id = gcount + base_depth + rel_off
            if slot_id >= rcount:
                continue
            cands = resolve_local(fn_name, line)
            if cands:
                for c in cands:
                    key = (c["label"], c["type"], c["source"], c["line"])
                    if key not in slot_seen[slot_id]:
                        slot_seen[slot_id].add(key)
                        slot_holders[slot_id].append({
                            "label": c["label"],
                            "type": c["type"],
                            "location": f"{c['source']}:{c['line']}",
                        })
            else:
                loc = f"line {line}" if line is not None else ""
                key = (f"{fn_name}::<temp>", "nonfixed", "", line)
                if key not in slot_seen[slot_id]:
                    slot_seen[slot_id].add(key)
                    slot_holders[slot_id].append({
                        "label": f"{fn_name}::<temp>",
                        "type": "nonfixed",
                        "location": loc,
                    })
        for rel_off, callee in fn_calls.get(fidx, ()):
            nxt = base_depth + rel_off
            if nxt < stack_count and (callee, nxt) not in visited:
                queue.append((callee, nxt))

    # Fill remaining global/stack regions with clean descriptors.
    for rid in range(rcount):
        if rid in attribution:
            continue
        if rid < gcount:
            attribution[rid] = {
                "kind": "global",
                "label": f"global#{rid}",
                "type": "unknown",
                "location": "",
                "holders": [],
            }
        else:
            depth = rid - gcount
            holders = slot_holders.get(rid, [])
            if len(holders) == 1:
                h = holders[0]
                attribution[rid] = {
                    "kind": "stack",
                    "label": h["label"],
                    "type": h["type"],
                    "location": h["location"],
                    "holders": holders,
                }
            elif len(holders) > 1:
                unique_types = list(dict.fromkeys(h["type"] for h in holders))
                type_str = unique_types[0] if len(unique_types) == 1 else "mixed"
                preview = ", ".join(h["label"] for h in holders[:2])
                if len(holders) > 2:
                    preview += f" (+{len(holders) - 2})"
                attribution[rid] = {
                    "kind": "stack",
                    "label": f"stack[{depth}]: {preview}",
                    "type": type_str,
                    "location": holders[0]["location"],
                    "holders": holders,
                }
            else:
                attribution[rid] = {
                    "kind": "stack",
                    "label": f"stack[{depth}]",
                    "type": "nonfixed",
                    "location": "",
                    "holders": [],
                }

    return attribution


# ---- Wasm live high-water instrumentation ----------------------------------

def instrument_region_stats_wasm(wasm_bytes, nonce):
    """Wrap _start, goose.exit, and goose.abort to emit live region high-water marks.

    Appends a single mutable guard global, a free static data segment in [64..1024),
    and helper functions at the end of the function/code sections (shifting zero
    existing import, global, or function indices).
    """
    raw_sections, secs, _ = parse_wasm_sections(wasm_bytes)
    types = parse_types(secs[1])
    func_imports, func_import_types, num_imp_funcs = parse_imports(secs[2])
    mems = parse_memories(secs[5])
    is_mem64 = mems[0]["is_mem64"]
    globals_list = parse_globals(secs[6])
    exports_list, exports = parse_exports(secs[7])
    segs = parse_data_segments(secs[11])

    for req in ("goose.write", "goose.print_u64", "goose.newline"):
        if req not in func_imports:
            raise ValueError(f"missing expected Wasm import {req} for region stats")
    if "goose.region_table" not in exports or "goose.region_count" not in exports:
        raise ValueError("module does not export goose.region_table / goose.region_count")

    orig_start_idx = exports["_start"][1]
    rcount_glob = exports["goose.region_count"][1]
    rtbl_glob = exports["goose.region_table"][1]
    rmeta_glob = exports["goose.region_meta"][1] if "goose.region_meta" in exports else None

    fn_write = func_imports["goose.write"]
    fn_print_u64 = func_imports["goose.print_u64"]
    fn_newline = func_imports["goose.newline"]
    fn_flush = func_imports.get("env.gs_os_flush_stdout")
    fn_exit = func_imports.get("goose.exit")
    fn_abort = func_imports.get("goose.abort")

    # Ensure required signatures exist in Type section.
    types_raw = [raw for _, _, raw in types]

    def ensure_type(params_b, results_b):
        for idx, (pb, rb, _) in enumerate(types):
            if pb == params_b and rb == results_b:
                return idx
        idx = len(types_raw)
        raw = b"\x60" + enc_uleb(len(params_b)) + params_b + enc_uleb(len(results_b)) + results_b
        types.append((params_b, results_b, raw))
        types_raw.append(raw)
        return idx

    void_type_idx = ensure_type(b"", b"")

    # Parse function section (3) and code section (10).
    p3 = secs[3]
    fc, o3 = read_uleb(p3, 0)
    func_type_indices = []
    for _ in range(fc):
        ti, o3 = read_uleb(p3, o3)
        func_type_indices.append(ti)
    bodies = parse_code_bodies(secs[10])
    if len(bodies) != len(func_type_indices):
        raise ValueError("Wasm function and code section counts mismatch")

    # Append a mutable i32 guard global (dumped = 0) at the end of Globals.
    dumped_glob = len(globals_list)
    p6 = secs[6]
    gc, o6 = read_uleb(p6, 0)
    new_sec6 = enc_uleb(gc + 1) + p6[o6:] + bytes([0x7F, 0x01, 0x41, 0x00, 0x0B])

    # Place sentinel strings in free low memory below the lowest active data segment.
    begin_marker = f"\n__GOOSE_REGIONS_BEGIN_{nonce}__\n".encode("ascii")
    end_marker = f"__GOOSE_REGIONS_END_{nonce}__\n".encode("ascii")
    sep_marker = b" "
    blob = begin_marker + end_marker + sep_marker

    min_data_addr = min(
        (seg["addr"] for seg in segs if seg["mode"] in (0, 2) and seg["mem"] == 0 and seg["addr"] is not None),
        default=1024,
    )
    str_base = 64
    if str_base + len(blob) > min_data_addr:
        raise ValueError(
            f"insufficient reserved low-memory headroom ({min_data_addr} bytes) for stats sentinel"
        )
    begin_addr = str_base
    end_addr = str_base + len(begin_marker)
    sep_addr = end_addr + len(end_marker)

    # Reserve indices for new helper functions appended at the end.
    base_new_idx = num_imp_funcs + len(func_type_indices)
    dump_func_idx = base_new_idx
    wrap_start_idx = base_new_idx + 1
    next_idx = base_new_idx + 2
    wrap_exit_idx = None
    wrap_abort_idx = None
    call_rewrites = {}
    if fn_exit is not None:
        wrap_exit_idx = next_idx
        next_idx += 1
        call_rewrites[fn_exit] = wrap_exit_idx
    if fn_abort is not None:
        wrap_abort_idx = next_idx
        next_idx += 1
        call_rewrites[fn_abort] = wrap_abort_idx

    # Build dump_region_stats() -> ().
    code = bytearray()

    def emit_const_ptr(val):
        code.append(0x42 if is_mem64 else 0x41)
        code.extend(enc_sleb(val))

    def emit_write(addr, length):
        emit_const_ptr(addr)
        code.append(0x41)
        code.extend(enc_sleb(length))
        code.append(0x10)
        code.extend(enc_uleb(fn_write))

    def emit_print_u64():
        code.append(0x10)
        code.extend(enc_uleb(fn_print_u64))

    def emit_sep():
        emit_write(sep_addr, len(sep_marker))

    def emit_nl():
        code.append(0x10)
        code.extend(enc_uleb(fn_newline))

    # Locals:
    # 0: i32 (i)
    # 1: i64 (start / base_expected)
    # 2: i64 (end / limit)
    # 3: i64 (top)
    # 4: i64 (high_water)
    # 5: i64 (mem_bytes)
    # 6: i64 (recorded_base / temp ptr)
    locals_hdr = enc_uleb(2) + enc_uleb(1) + bytes([0x7F]) + enc_uleb(6) + bytes([0x7E])

    # Guard: if dumped != 0 { return } dumped = 1
    code.append(0x23)
    code.extend(enc_uleb(dumped_glob))
    code.extend([0x04, 0x40])
    code.append(0x0F)
    code.append(0x0B)
    code.append(0x41)
    code.extend(enc_sleb(1))
    code.append(0x24)
    code.extend(enc_uleb(dumped_glob))

    # Flush buffered os::write_stdout before printing sentinel.
    if fn_flush is not None:
        code.append(0x10)
        code.extend(enc_uleb(fn_flush))

    emit_write(begin_addr, len(begin_marker))

    # Line 1: <mem_bytes> <region_count> <activation_sp_at_exit> <region_active_at_exit>
    ractive_glob = exports["goose.region_active"][1] if "goose.region_active" in exports else 3
    code.extend([0x3F, 0x00])  # memory.size 0
    if not is_mem64:
        code.append(0xAD)  # i64.extend_i32_u
    code.append(0x42)
    code.extend(enc_sleb(16))
    code.append(0x86)  # i64.shl
    code.append(0x22)
    code.extend(enc_uleb(5))  # local.tee 5 (mem_bytes)
    emit_print_u64()
    emit_sep()
    code.append(0x23)
    code.extend(enc_uleb(rcount_glob))
    code.append(0xAD)
    emit_print_u64()
    emit_sep()
    code.append(0x23)
    code.extend(enc_uleb(0))  # global 0 (activation stack pointer)
    if globals_list[0]["valtype"] == 0x7F:
        code.append(0xAD)
    emit_print_u64()
    emit_sep()
    code.append(0x23)
    code.extend(enc_uleb(ractive_glob))
    if globals_list[ractive_glob]["valtype"] == 0x7F:
        code.append(0xAD)
    emit_print_u64()
    emit_nl()

    # Loop i = 0 .. region_count - 1
    code.append(0x41)
    code.extend(enc_sleb(0))
    code.append(0x21)
    code.extend(enc_uleb(0))

    code.extend([0x02, 0x40])  # block $break
    code.extend([0x03, 0x40])  # loop $loop
    code.append(0x20)
    code.extend(enc_uleb(0))
    code.append(0x23)
    code.extend(enc_uleb(rcount_glob))
    code.append(0x4F)  # i32.ge_u
    code.append(0x0D)
    code.extend(enc_uleb(1))

    if rmeta_glob is not None:
        # Sparse stacks (mem64): meta = region_meta + (u64(i) << 5)
        # +0=top, +8=limit, +16=base, +24=high_water
        code.append(0x23)
        code.extend(enc_uleb(rmeta_glob))
        code.append(0x20)
        code.extend(enc_uleb(0))
        code.append(0xAD)
        code.append(0x42)
        code.extend(enc_sleb(5))
        code.append(0x86)
        code.append(0x7C)
        code.append(0x22)
        code.extend(enc_uleb(6))  # meta_ptr
        code.append(0x29)
        code.extend(enc_uleb(3))
        code.extend(enc_uleb(0))
        code.append(0x21)
        code.extend(enc_uleb(3))  # top
        code.append(0x20)
        code.extend(enc_uleb(6))
        code.append(0x29)
        code.extend(enc_uleb(3))
        code.extend(enc_uleb(8))
        code.append(0x21)
        code.extend(enc_uleb(2))  # limit
        code.append(0x20)
        code.extend(enc_uleb(6))
        code.append(0x29)
        code.extend(enc_uleb(3))
        code.extend(enc_uleb(16))
        code.append(0x21)
        code.extend(enc_uleb(1))  # base
        code.append(0x20)
        code.extend(enc_uleb(6))
        code.append(0x29)
        code.extend(enc_uleb(3))
        code.extend(enc_uleb(24))
        code.append(0x21)
        code.extend(enc_uleb(4))  # high_water
        # recorded_base = base (always initialized in sparse_meta; touched iff high_water >= base)
        code.append(0x20)
        code.extend(enc_uleb(1))
        code.append(0x21)
        code.extend(enc_uleb(6))
    elif not is_mem64:
        # Fixed regions 32-bit: table[i], table[i+1] are u32; footer at end - 16
        # footer: +0=top, +4=0, +8=base, +12=high_water
        code.append(0x23)
        code.extend(enc_uleb(rtbl_glob))
        code.append(0x20)
        code.extend(enc_uleb(0))
        code.append(0x41)
        code.extend(enc_sleb(2))
        code.append(0x74)
        code.append(0x6A)
        code.append(0x28)
        code.extend(enc_uleb(2))
        code.extend(enc_uleb(0))
        code.append(0xAD)
        code.append(0x21)
        code.extend(enc_uleb(1))  # start

        code.append(0x23)
        code.extend(enc_uleb(rtbl_glob))
        code.append(0x20)
        code.extend(enc_uleb(0))
        code.append(0x41)
        code.extend(enc_sleb(2))
        code.append(0x74)
        code.append(0x6A)
        code.append(0x28)
        code.extend(enc_uleb(2))
        code.extend(enc_uleb(4))
        code.append(0xAD)
        code.append(0x21)
        code.extend(enc_uleb(2))  # end

        # Default top=0, high_water=0, recorded_base=0
        for loc in (3, 4, 6):
            code.append(0x42)
            code.extend(enc_sleb(0))
            code.append(0x21)
            code.extend(enc_uleb(loc))

        # If end <= mem_bytes: load footer fields from end - 16
        code.append(0x20)
        code.extend(enc_uleb(2))
        code.append(0x20)
        code.extend(enc_uleb(5))
        code.append(0x58)  # i64.le_u
        code.extend([0x04, 0x40])
        for off, dst_loc in ((0, 3), (8, 6), (12, 4)):
            code.append(0x20)
            code.extend(enc_uleb(2))
            code.append(0xA7)  # i32.wrap_i64
            code.append(0x41)
            code.extend(enc_sleb(16))
            code.append(0x6B)  # i32.sub
            code.append(0x28)
            code.extend(enc_uleb(2))
            code.extend(enc_uleb(off))
            code.append(0xAD)
            code.append(0x21)
            code.extend(enc_uleb(dst_loc))
        code.append(0x0B)
    else:
        # Fixed regions 64-bit: table[i], table[i+1] are u64; footer at end - 32
        # footer: +0=top, +8=0, +16=base, +24=high_water
        code.append(0x23)
        code.extend(enc_uleb(rtbl_glob))
        code.append(0x20)
        code.extend(enc_uleb(0))
        code.append(0xAD)
        code.append(0x42)
        code.extend(enc_sleb(3))
        code.append(0x86)
        code.append(0x7C)
        code.append(0x22)
        code.extend(enc_uleb(6))  # table entry ptr
        code.append(0x29)
        code.extend(enc_uleb(3))
        code.extend(enc_uleb(0))
        code.append(0x21)
        code.extend(enc_uleb(1))  # start
        code.append(0x20)
        code.extend(enc_uleb(6))
        code.append(0x29)
        code.extend(enc_uleb(3))
        code.extend(enc_uleb(8))
        code.append(0x21)
        code.extend(enc_uleb(2))  # end

        for loc in (3, 4, 6):
            code.append(0x42)
            code.extend(enc_sleb(0))
            code.append(0x21)
            code.extend(enc_uleb(loc))

        code.append(0x20)
        code.extend(enc_uleb(2))
        code.append(0x20)
        code.extend(enc_uleb(5))
        code.append(0x58)
        code.extend([0x04, 0x40])
        for off, dst_loc in ((0, 3), (16, 6), (24, 4)):
            code.append(0x20)
            code.extend(enc_uleb(2))
            code.append(0x42)
            code.extend(enc_sleb(32))
            code.append(0x7D)  # i64.sub
            code.append(0x29)
            code.extend(enc_uleb(3))
            code.extend(enc_uleb(off))
            code.append(0x21)
            code.extend(enc_uleb(dst_loc))
        code.append(0x0B)

    # Emit: i start end top recorded_base high_water\n
    code.append(0x20)
    code.extend(enc_uleb(0))
    code.append(0xAD)
    emit_print_u64()
    for loc in (1, 2, 3, 6, 4):
        emit_sep()
        code.append(0x20)
        code.extend(enc_uleb(loc))
        emit_print_u64()
    emit_nl()

    # i += 1; br $loop
    code.append(0x20)
    code.extend(enc_uleb(0))
    code.append(0x41)
    code.extend(enc_sleb(1))
    code.append(0x6A)
    code.append(0x21)
    code.extend(enc_uleb(0))
    code.append(0x0C)
    code.extend(enc_uleb(0))
    code.append(0x0B)  # end loop
    code.append(0x0B)  # end block

    emit_write(end_addr, len(end_marker))
    code.append(0x0B)  # end func
    dump_body = locals_hdr + bytes(code)

    # Build wrap_start() -> (): call orig_start; call dump_region_stats
    wrap_start_body = (
        b"\x00"
        + b"\x10" + enc_uleb(orig_start_idx)
        + b"\x10" + enc_uleb(dump_func_idx)
        + b"\x0B"
    )

    new_func_types = [void_type_idx, void_type_idx]
    new_bodies = [dump_body, wrap_start_body]

    if wrap_exit_idx is not None:
        exit_tidx = func_import_types[fn_exit]
        new_func_types.append(exit_tidx)
        wrap_exit_body = (
            b"\x00"
            + b"\x10" + enc_uleb(dump_func_idx)
            + b"\x20\x00"
            + b"\x10" + enc_uleb(fn_exit)
            + b"\x0B"
        )
        new_bodies.append(wrap_exit_body)

    if wrap_abort_idx is not None:
        abort_tidx = func_import_types[fn_abort]
        new_func_types.append(abort_tidx)
        wrap_abort_body = (
            b"\x00"
            + b"\x10" + enc_uleb(dump_func_idx)
            + b"\x20\x00\x20\x01\x20\x02"
            + b"\x10" + enc_uleb(fn_abort)
            + b"\x0B"
        )
        new_bodies.append(wrap_abort_body)

    # Rewrite calls to goose.exit and goose.abort in original bodies only.
    if call_rewrites:
        patched_bodies = [rewrite_calls_in_body(b, call_rewrites) for b in bodies]
    else:
        patched_bodies = bodies

    all_func_types = func_type_indices + new_func_types
    all_bodies = patched_bodies + new_bodies

    new_sec1 = enc_uleb(len(types_raw)) + b"".join(types_raw)
    new_sec3 = enc_uleb(len(all_func_types)) + b"".join(enc_uleb(t) for t in all_func_types)

    new_sec7 = bytearray(enc_uleb(len(exports_list)))
    for nm, kind, idx in exports_list:
        if nm == "_start" and kind == 0:
            idx = wrap_start_idx
        nb = nm.encode("utf-8")
        new_sec7.extend(enc_uleb(len(nb)) + nb + bytes([kind]) + enc_uleb(idx))

    sec10_parts = [enc_uleb(len(all_bodies))]
    for b in all_bodies:
        sec10_parts.append(enc_uleb(len(b)))
        sec10_parts.append(b)
    new_sec10 = b"".join(sec10_parts)

    p11 = secs[11]
    dc, o11 = read_uleb(p11, 0)
    addr_expr = (
        (bytes([0x42]) + enc_sleb(str_base) + bytes([0x0B]))
        if is_mem64
        else (bytes([0x41]) + enc_sleb(str_base) + bytes([0x0B]))
    )
    extra_seg = enc_uleb(0) + addr_expr + enc_uleb(len(blob)) + blob
    new_sec11 = enc_uleb(dc + 1) + p11[o11:] + extra_seg

    out = bytearray(wasm_bytes[:8])
    for sid, pay in raw_sections:
        if sid == 1:
            out.extend(enc_section(1, new_sec1))
        elif sid == 3:
            out.extend(enc_section(3, new_sec3))
        elif sid == 6:
            out.extend(enc_section(6, new_sec6))
        elif sid == 7:
            out.extend(enc_section(7, bytes(new_sec7)))
        elif sid == 10:
            out.extend(enc_section(10, new_sec10))
        elif sid == 11:
            out.extend(enc_section(11, new_sec11))
        elif sid == 12:
            out.extend(enc_section(12, enc_uleb(dc + 1)))
        else:
            out.extend(enc_section(sid, pay))
    return bytes(out)


def extract_stats_from_stdout(stdout_bytes, nonce):
    """Strip the sentinel-delimited region stats block and parse its metrics."""
    begin_marker = f"\n__GOOSE_REGIONS_BEGIN_{nonce}__\n".encode("ascii")
    end_marker = f"__GOOSE_REGIONS_END_{nonce}__\n".encode("ascii")
    bpos = stdout_bytes.rfind(begin_marker)
    if bpos < 0:
        return stdout_bytes, None
    epos = stdout_bytes.find(end_marker, bpos + len(begin_marker))
    if epos < 0:
        return stdout_bytes, None
    clean_stdout = stdout_bytes[:bpos] + stdout_bytes[epos + len(end_marker):]
    payload = stdout_bytes[bpos + len(begin_marker):epos].decode("ascii", "strict")
    lines = [ln.strip() for ln in payload.splitlines() if ln.strip()]
    if not lines:
        return clean_stdout, None
    hdr = [int(x) for x in lines[0].split()]
    if len(hdr) != 4:
        raise ValueError(f"malformed region stats header: {lines[0]!r}")
    mem_bytes, region_count, sp_at_exit, active_at_exit = hdr
    entries = []
    for ln in lines[1:]:
        parts = [int(x) for x in ln.split()]
        if len(parts) != 6:
            raise ValueError(f"malformed region stats row: {ln!r}")
        rid, start, end, top, recorded_base, hw = parts
        touched = recorded_base == start and hw >= start
        peak_bytes = (hw - start) if touched else 0
        # Popped stack slots (rid >= active_at_exit) have already been reclaimed at scope exit;
        # goosew only resets their footer top when next acquired, so live bytes are 0 once popped.
        live_bytes = (top - start) if (touched and rid < active_at_exit and top >= start) else 0
        entries.append({
            "id": rid,
            "start": start,
            "end": end,
            "top": top,
            "recorded_base": recorded_base,
            "high_water": hw,
            "touched": touched,
            "peak_bytes": peak_bytes,
            "live_bytes_at_exit": live_bytes,
        })
    return clean_stdout, {
        "memory_bytes": mem_bytes,
        "region_count": region_count,
        "activation_sp_at_exit": sp_at_exit,
        "region_active_at_exit": active_at_exit,
        "regions": entries,
    }


# ---- Compiler & execution helpers ------------------------------------------

def resolve_binary(name):
    found = shutil.which(name) or name
    return str(Path(found).resolve())


def sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def run_compiler(cmd, cwd):
    proc = subprocess.run(
        cmd,
        cwd=cwd,
        env=dict(ENV, PWD=str(cwd)),
        capture_output=True,
        timeout=EXEC_TIMEOUT_SEC,
    )
    return proc.returncode, proc.stdout, proc.stderr


def run_elf(elf_path, guest_args, stdin_bytes, cwd, *, argv0=None, timeout=EXEC_TIMEOUT_SEC):
    """Execute a wtime-aot ELF and measure exact wall time, CPU time, and peak RSS."""
    cmd = [argv0 if argv0 is not None else str(elf_path)]
    if guest_args:
        cmd.append("--")
        cmd.extend(guest_args)

    with tempfile.TemporaryFile() as fin, tempfile.TemporaryFile() as fout, tempfile.TemporaryFile() as ferr:
        if stdin_bytes:
            fin.write(stdin_bytes)
            fin.flush()
            fin.seek(0)
        t0 = time.perf_counter_ns()
        proc = subprocess.Popen(
            cmd,
            executable=str(elf_path),
            cwd=cwd,
            env=dict(ENV, PWD=str(cwd)),
            stdin=fin,
            stdout=fout,
            stderr=ferr,
        )
        timed_out = False

        def kill_on_timeout():
            nonlocal timed_out
            timed_out = True
            try:
                proc.kill()
            except OSError:
                pass

        timer = threading.Timer(timeout, kill_on_timeout)
        timer.start()
        try:
            _, status, rusage = os.wait4(proc.pid, 0)
        finally:
            timer.cancel()
        elapsed_ms = (time.perf_counter_ns() - t0) / 1e6
        rc = os.waitstatus_to_exitcode(status)
        proc.returncode = rc
        if timed_out:
            raise TimeoutError(f"execution timed out after {timeout}s")
        fout.seek(0)
        ferr.seek(0)
        stdout = fout.read()
        stderr = ferr.read()
        cpu_ms = (rusage.ru_utime + rusage.ru_stime) * 1000.0
        peak_rss_bytes = int(rusage.ru_maxrss) * 1024
        return {
            "returncode": rc,
            "stdout": stdout,
            "stderr": stderr,
            "elapsed_ms": round(elapsed_ms, 3),
            "cpu_ms": round(cpu_ms, 3),
            "peak_rss_bytes": peak_rss_bytes,
        }


def compile_wasm(goosew, src, opt, extra_flags, out_wasm, stats_path=None):
    cmd = [
        goosew,
        str(src),
        "--target", "wasm-direct",
        "--wasm-bundled-host",
        opt,
        *extra_flags,
        "-o", str(out_wasm),
    ]
    if stats_path is not None:
        cmd.extend(["--wasm-stats", str(stats_path)])
    rc, out, err = run_compiler(cmd, src.parent)
    if rc != 0:
        msg = (err or out).decode("utf-8", "replace").strip()
        raise RuntimeError(f"goosew failed ({rc}): {msg}")
    return out_wasm.read_bytes()


def compile_aot(wtime, wasm_path, out_elf):
    rc, out, err = run_compiler([wtime, str(wasm_path), "--backend", "x64", "-o", str(out_elf)], wasm_path.parent)
    if rc != 0:
        msg = (err or out).decode("utf-8", "replace").strip()
        raise RuntimeError(f"wtime-aot failed ({rc}): {msg}")
    return out_elf


def dump_ir(goosew, src, opt):
    rc, out, err = run_compiler([goosew, str(src), "--dump-ir", opt], src.parent)
    if rc != 0:
        return None
    try:
        return json.loads(out.decode("utf-8", "replace"))
    except json.JSONDecodeError:
        return None


def get_goosew_version(goosew):
    rc, out, _ = run_compiler([goosew, "--version"], Path.cwd())
    return out.decode("utf-8", "replace").strip() if rc == 0 else "unknown"


# ---- Profile sizing & formatting -------------------------------------------

def format_size_flag(num_bytes):
    """Format a power-of-2 byte size using K/M/G/T suffix accepted by goosew."""
    units = ((1 << 40, "T"), (1 << 30, "G"), (1 << 20, "M"), (1 << 10, "K"))
    for unit, suffix in units:
        if num_bytes >= unit and num_bytes % unit == 0:
            return f"{num_bytes // unit}{suffix}"
    return f"{math.ceil(num_bytes / 1024)}K"


def format_bytes_human(n):
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KiB"
    if n < 1024 * 1024 * 1024:
        return f"{n / (1024 * 1024):.2f} MiB"
    return f"{n / (1024 * 1024 * 1024):.2f} GiB"


def recommend_sparse_reserve(max_peak_bytes, headroom_pct):
    """Compute the smallest power-of-2 --wasm-stack-reserve fitting max_peak + headroom + 64K guard."""
    target = math.ceil(max_peak_bytes * (1.0 + headroom_pct / 100.0))
    needed = target + SPARSE_GUARD_BYTES
    size = MIN_SPARSE_RESERVE_BYTES
    max_allowed = 256 * (1 << 40)
    while size < needed and size < max_allowed:
        size *= 2
    return size, format_size_flag(size)


def compute_profile_weights(regions, headroom_pct):
    """Compute target bytes and cleanly scaled integer weights for --wasm-region-profile."""
    targets = []
    for r in regions:
        peak = r["peak_bytes"]
        if peak > 0:
            tgt = math.ceil(peak * (1.0 + headroom_pct / 100.0))
        elif r["touched"]:
            tgt = 64
        else:
            tgt = 0
        targets.append(tgt)

    total_target = sum(targets)
    if total_target == 0:
        weights = [1 for _ in regions]
    elif total_target <= 65536:
        weights = list(targets)
    else:
        # Keep sum(weights) <= 65536 so goosew's integer divider avoids bit-shift rounding loss.
        scale = 65536.0 / total_target
        weights = []
        for tgt in targets:
            if tgt == 0:
                weights.append(0)
            else:
                weights.append(max(1, int(round(tgt * scale))))
    return targets, weights


def render_profile_text(program_name, opt, headroom_pct, regions):
    # goosew parses --wasm-region-profile as a flat stream of unsigned integer pairs
    # (<region_index> <weight>) separated by non-digits; emit only pure pairs with no comments.
    if not regions:
        return ""
    return "\n".join(f"{r['id']} {r['profile_weight']}" for r in regions) + "\n"


def classify_region(region, overflowed):
    flags = []
    cap = region["capacity_bytes"]
    peak = region["peak_bytes"]
    util = (100.0 * peak / cap) if cap > 0 else 0.0
    if overflowed:
        status = "overflowed"
        flags.append("overflowed")
    elif cap > 0 and util >= NEAR_EXHAUSTION_PCT:
        status = "near-exhaustion"
        flags.append("near-exhaustion")
    elif not region["touched"] or peak == 0:
        status = "unused"
        flags.append("unused")
        if cap >= UNDERUTILIZED_MIN_CAPACITY:
            flags.append("oversized")
    elif cap >= UNDERUTILIZED_MIN_CAPACITY and util < UNDERUTILIZED_PCT:
        status = "underutilized"
        flags.append("underutilized")
        flags.append("oversized")
    else:
        status = "healthy"
    return round(util, 2), status, flags


# ---- Core profiler & mode comparison workflow ------------------------------

def measure_instrumented(goosew, wtime, src, opt, extra_flags, cases, guest_args, tmpdir, tag):
    """Compile with --wasm-region-stats, instrument, run on every input, return stats + outputs."""
    wasm_path = tmpdir / f"{tag}.wasm"
    inst_path = tmpdir / f"{tag}_inst.wasm"
    elf_path = tmpdir / f"{tag}_inst.elf"
    wasm_bytes = compile_wasm(
        goosew,
        src,
        opt,
        [*extra_flags, "--wasm-region-stats", "--wasm-names"],
        wasm_path,
    )
    info = parse_region_table_from_wasm(wasm_bytes)
    if not info["has_regions"]:
        compile_aot(wtime, wasm_path, elf_path)
        runs = []
        for payload in cases:
            r = run_elf(elf_path, guest_args, payload, src.parent, argv0=src.stem)
            runs.append({"run": r, "clean_stdout": r["stdout"], "stats": None})
        return wasm_bytes, info, runs

    nonce = secrets.token_hex(8)
    inst_bytes = instrument_region_stats_wasm(wasm_bytes, nonce)
    inst_path.write_bytes(inst_bytes)
    compile_aot(wtime, inst_path, elf_path)

    runs = []
    for payload in cases:
        r = run_elf(elf_path, guest_args, payload, src.parent, argv0=src.stem)
        clean_out, stats = extract_stats_from_stdout(r["stdout"], nonce)
        runs.append({"run": r, "clean_stdout": clean_out, "stats": stats})
    return wasm_bytes, info, runs


def is_region_overflow_error(stderr_bytes):
    text = stderr_bytes.decode("utf-8", "replace").lower()
    return (
        "data region exhausted" in text
        or "data stack overflow" in text
        or "linear memory exhausted" in text
    )


def _run_elf_in_fresh_python(elf_path, guest_args, stdin_path, cwd, reps, *, argv0=None, timeout=EXEC_TIMEOUT_SEC):
    """Run an ELF inside a clean `python3 -S -I` child so ru_maxrss is not floored by parent IR memory."""
    helper = (
        "import json, os, subprocess, sys, tempfile, threading, time\n"
        "cfg = json.loads(sys.argv[1])\n"
        "cmd = cfg['cmd']\n"
        "executable = cfg['executable']\n"
        "cwd = cfg['cwd']\n"
        "stdin_path = cfg['stdin_path']\n"
        "reps = cfg['reps']\n"
        "timeout = cfg['timeout']\n"
        "env = dict(os.environ, GOOSEW_DAEMON='0', PWD=cwd)\n"
        "results = []\n"
        "for rep in range(reps):\n"
        "    with open(stdin_path, 'rb') as fin, tempfile.TemporaryFile() as fout, tempfile.TemporaryFile() as ferr:\n"
        "        t0 = time.perf_counter_ns()\n"
        "        p = subprocess.Popen(cmd, executable=executable, cwd=cwd, env=env, stdin=fin, stdout=fout, stderr=ferr)\n"
        "        timed_out = [False]\n"
        "        def kill_child():\n"
        "            timed_out[0] = True\n"
        "            try:\n"
        "                p.kill()\n"
        "            except OSError:\n"
        "                pass\n"
        "        tm = threading.Timer(timeout, kill_child)\n"
        "        tm.start()\n"
        "        try:\n"
        "            _, status, rusage = os.wait4(p.pid, 0)\n"
        "        finally:\n"
        "            tm.cancel()\n"
        "        elapsed_ms = (time.perf_counter_ns() - t0) / 1e6\n"
        "        rc = os.waitstatus_to_exitcode(status)\n"
        "        p.returncode = rc\n"
        "        fout.seek(0); ferr.seek(0)\n"
        "        out_b = fout.read(); err_b = ferr.read()\n"
        "        import hashlib\n"
        "        results.append({\n"
        "            'timed_out': timed_out[0],\n"
        "            'returncode': rc,\n"
        "            'stdout_sha256': hashlib.sha256(out_b).hexdigest(),\n"
        "            'stderr': err_b.decode('utf-8', 'replace'),\n"
        "            'elapsed_ms': round(elapsed_ms, 3),\n"
        "            'cpu_ms': round((rusage.ru_utime + rusage.ru_stime) * 1000.0, 3),\n"
        "            'peak_rss_bytes': int(rusage.ru_maxrss) * 1024,\n"
        "        })\n"
        "        if timed_out[0] or rc != 0:\n"
        "            break\n"
        "sys.stdout.write(json.dumps(results))\n"
    )
    cmd = [argv0 if argv0 is not None else str(elf_path)]
    if guest_args:
        cmd.append("--")
        cmd.extend(guest_args)
    payload = json.dumps({
        "cmd": cmd,
        "executable": str(elf_path),
        "cwd": str(cwd),
        "stdin_path": str(stdin_path),
        "reps": reps,
        "timeout": timeout,
    })
    proc = subprocess.run(
        [sys.executable, "-S", "-I", "-c", helper, payload],
        capture_output=True,
        text=True,
        timeout=timeout * reps + 30,
        env=ENV,
    )
    if proc.returncode != 0:
        raise RuntimeError(f"benchmark runner failed ({proc.returncode}): {proc.stderr.strip()}")
    rows = json.loads(proc.stdout)
    for row in rows:
        if row["timed_out"]:
            raise TimeoutError(f"execution timed out after {timeout}s")
    return rows


def benchmark_mode(goosew, wtime, src, opt, mode_name, extra_flags, cases, guest_args, expected_hashes, tmpdir):
    """Compile an uninstrumented production build for one mode, verify outputs, and measure metrics."""
    wasm_path = tmpdir / f"cmp_{mode_name}.wasm"
    stats_path = tmpdir / f"cmp_{mode_name}.stats.json"
    elf_path = tmpdir / f"cmp_{mode_name}.elf"
    entry = {
        "mode": mode_name,
        "flags": list(extra_flags),
        "compiler": None,
        "status": "ok",
        "output_matched": False,
        "wasm_bytes": 0,
        "elf_bytes": 0,
        "memory_count": 0,
        "elapsed_ms": None,
        "cpu_ms": None,
        "peak_rss_bytes": None,
        "stdout_sha256": [],
        "error": None,
    }
    try:
        wasm_bytes = compile_wasm(goosew, src, opt, extra_flags, wasm_path, stats_path=stats_path)
    except RuntimeError as err:
        entry["status"] = "compile-error"
        entry["error"] = str(err)
        return entry

    if stats_path.is_file():
        try:
            entry["compiler"] = json.loads(stats_path.read_text(encoding="utf-8")).get("implementation")
        except (OSError, json.JSONDecodeError):
            pass

    _, secs, _ = parse_wasm_sections(wasm_bytes)
    mems = parse_memories(secs[5]) if 5 in secs else []
    entry["wasm_bytes"] = len(wasm_bytes)
    entry["memory_count"] = len(mems)

    try:
        compile_aot(wtime, wasm_path, elf_path)
    except RuntimeError as err:
        entry["status"] = "aot-error"
        entry["error"] = str(err)
        return entry
    entry["elf_bytes"] = elf_path.stat().st_size

    # Run 1 warmup + 3 timed passes per input in a clean child process so RSS is uncontaminated.
    total_wall = 0.0
    total_cpu = 0.0
    max_rss = 0
    hashes = []
    for idx, payload in enumerate(cases):
        stdin_file = tmpdir / f"cmp_in_{idx}.bin"
        if not stdin_file.exists():
            stdin_file.write_bytes(payload)
        rows = _run_elf_in_fresh_python(elf_path, guest_args, stdin_file, src.parent, reps=4, argv0=src.stem)
        wall_samples = []
        cpu_samples = []
        for rep, res in enumerate(rows):
            if res["returncode"] != 0:
                err_b = res["stderr"].encode("utf-8", "replace")
                if is_region_overflow_error(err_b):
                    entry["status"] = "overflowed"
                else:
                    entry["status"] = "runtime-error"
                entry["error"] = res["stderr"].strip() or f"exited {res['returncode']}"
                return entry
            h = res["stdout_sha256"]
            if rep == 0:
                hashes.append(h)
                if expected_hashes[idx] is not None and h != expected_hashes[idx]:
                    entry["status"] = "output-mismatch"
                    entry["stdout_sha256"] = hashes
                    entry["error"] = f"stdout mismatch on input {idx}"
                    return entry
            else:
                wall_samples.append(res["elapsed_ms"])
                cpu_samples.append(res["cpu_ms"])
                max_rss = max(max_rss, res["peak_rss_bytes"])
        total_wall += statistics.median(wall_samples)
        total_cpu += statistics.median(cpu_samples)

    entry["stdout_sha256"] = hashes
    entry["output_matched"] = all(
        expected_hashes[i] is None or hashes[i] == expected_hashes[i]
        for i in range(len(cases))
    )
    entry["elapsed_ms"] = round(total_wall, 3)
    entry["cpu_ms"] = round(total_cpu, 3)
    entry["peak_rss_bytes"] = max_rss
    return entry


def analyze_program(
    program_path,
    *,
    inputs=(),
    guest_args=(),
    opt="-O2",
    headroom_pct=25.0,
    compare_modes=False,
    write_profile=None,
):
    src = program_path.resolve(strict=True)
    if src.suffix != ".goose" or not src.is_file():
        raise ValueError("expected a regular .goose source file")
    for inp in inputs:
        if not inp.is_file():
            raise ValueError(f"--input is not a regular file: {inp}")
    cases = [p.read_bytes() for p in inputs] or [b""]

    goosew = resolve_binary(GOOSEW)
    wtime = resolve_binary(WTIME)
    goosew_version = get_goosew_version(goosew)

    with tempfile.TemporaryDirectory(prefix="goose-regions-") as tmp:
        tmpdir = Path(tmp).resolve()

        # 1. Extract static IR and compile + execute instrumented default fixed-regions build.
        ir_data = dump_ir(goosew, src, opt)
        fixed_wasm, fixed_info, fixed_runs = measure_instrumented(
            goosew, wtime, src, opt, ["--wasm-fixed-regions"], cases, guest_args, tmpdir, "fixed_default"
        )

        # Check for failures / default fixed-region overflow.
        default_fixed_overflowed = False
        overflowed_region_ids = set()
        measurement_mode = "fixed-regions"
        active_runs = fixed_runs
        active_info = fixed_info

        if not fixed_info["has_regions"]:
            measurement_mode = "none"
            for i, item in enumerate(fixed_runs):
                if item["run"]["returncode"] != 0:
                    err_txt = item["run"]["stderr"].decode("utf-8", "replace").strip()
                    raise RuntimeError(
                        f"program exited {item['run']['returncode']} on input {i}: {err_txt}"
                    )
        else:
            for i, item in enumerate(fixed_runs):
                rc = item["run"]["returncode"]
                if rc != 0:
                    if is_region_overflow_error(item["run"]["stderr"]):
                        default_fixed_overflowed = True
                        if item["stats"]:
                            for reg in item["stats"]["regions"]:
                                cap = fixed_info["regions"][reg["id"]]["capacity_bytes"]
                                if reg["touched"] and cap > 0 and reg["peak_bytes"] >= cap - 1024:
                                    overflowed_region_ids.add(reg["id"])
                    else:
                        err_txt = item["run"]["stderr"].decode("utf-8", "replace").strip()
                        raise RuntimeError(
                            f"program exited {rc} on input {i}: {err_txt}"
                        )

            if default_fixed_overflowed:
                # Re-run with expanded 32-bit fixed regions first to preserve exact 32-bit element sizes;
                # if even 256 MiB fixed regions overflow, fall back to sparse-stacks (64 MiB/region).
                exp_wasm, exp_info, exp_runs = measure_instrumented(
                    goosew,
                    wtime,
                    src,
                    opt,
                    ["--wasm-fixed-regions", "--wasm-max-pages", str(EXPANDED_FIXED_MAX_PAGES)],
                    cases,
                    guest_args,
                    tmpdir,
                    "fixed_expanded",
                )
                if all(item["run"]["returncode"] == 0 and item["stats"] is not None for item in exp_runs):
                    measurement_mode = "fixed-regions-expanded"
                    active_runs = exp_runs
                    active_info = exp_info
                else:
                    sp_wasm, sp_info, sp_runs = measure_instrumented(
                        goosew,
                        wtime,
                        src,
                        opt,
                        ["--wasm-sparse-stacks"],
                        cases,
                        guest_args,
                        tmpdir,
                        "sparse_fallback",
                    )
                    for i, item in enumerate(sp_runs):
                        if item["run"]["returncode"] != 0:
                            err_txt = item["run"]["stderr"].decode("utf-8", "replace").strip()
                            raise RuntimeError(
                                f"program failed even under sparse-stacks on input {i} ({item['run']['returncode']}): {err_txt}"
                            )
                    measurement_mode = "sparse-stacks"
                    active_runs = sp_runs
                    active_info = sp_info

        # Record baseline stdout hashes and exit codes across all inputs.
        baseline_hashes = [sha256_hex(item["clean_stdout"]) for item in active_runs]
        input_reports = []
        for idx, (payload, item, digest) in enumerate(zip(cases, active_runs, baseline_hashes)):
            input_reports.append({
                "index": idx,
                "path": str(inputs[idx]) if idx < len(inputs) else None,
                "bytes": len(payload),
                "exit_code": item["run"]["returncode"],
                "stdout_sha256": digest,
                "elapsed_ms": item["run"]["elapsed_ms"],
                "cpu_ms": item["run"]["cpu_ms"],
                "peak_rss_bytes": item["run"]["peak_rss_bytes"],
            })

        # 2. Build static region map + aggregate dynamic high-water marks across all inputs.
        attribution = map_regions_to_ir(fixed_wasm, fixed_info, ir_data, src)
        rcount = fixed_info["region_count"]
        gcount = fixed_info["global_region_count"]

        regions_out = []
        max_sp_exit = fixed_info["activation_stack_base"]
        for rid in range(rcount):
            base_static = fixed_info["regions"][rid]
            attr = attribution.get(rid, {
                "kind": "global" if rid < gcount else "stack",
                "label": f"region#{rid}",
                "type": "unknown",
                "location": "",
                "holders": [],
            })
            peak = 0
            live = 0
            touched = False
            for item in active_runs:
                st = item["stats"]
                if st is None:
                    continue
                max_sp_exit = max(max_sp_exit, st["activation_sp_at_exit"])
                if rid < len(st["regions"]):
                    rstat = st["regions"][rid]
                    if rstat["touched"]:
                        touched = True
                    peak = max(peak, rstat["peak_bytes"])
                    live = max(live, rstat["live_bytes_at_exit"])

            is_ovf = (
                rid in overflowed_region_ids
                or (default_fixed_overflowed and peak > base_static["capacity_bytes"])
            )
            row = {
                "id": rid,
                "kind": attr["kind"],
                "label": attr["label"],
                "type": attr["type"],
                "location": attr["location"],
                "holders": attr["holders"],
                "start": base_static["start"],
                "end": base_static["end"],
                "reserved_bytes": base_static["reserved_bytes"],
                "capacity_bytes": base_static["capacity_bytes"],
                "peak_bytes": peak,
                "live_bytes_at_exit": live,
                "touched": touched,
            }
            util, status, flags = classify_region(row, is_ovf)
            row["utilization_pct"] = util
            row["status"] = status
            row["flags"] = flags
            regions_out.append(row)

        # 3. Compute profile weights, sparse reserve, and validate both tuned configurations.
        max_peak = max((r["peak_bytes"] for r in regions_out), default=0)
        sparse_reserve_bytes, sparse_reserve_str = recommend_sparse_reserve(max_peak, headroom_pct)

        profile_text = ""
        fixed_max_pages = DEFAULT_FIXED_MAX_PAGES
        fixed_flags = ["--wasm-fixed-regions"]
        fixed_validated = False
        sparse_flags = ["--wasm-sparse-stacks", "--wasm-stack-reserve", sparse_reserve_str]
        sparse_validated = False
        profile_tmp = tmpdir / "tuned.region-profile"

        if rcount > 0:
            targets, weights = compute_profile_weights(regions_out, headroom_pct)
            for r, tgt, w in zip(regions_out, targets, weights):
                r["target_bytes"] = tgt
                r["profile_weight"] = w

            profile_text = render_profile_text(src.name, opt, headroom_pct, regions_out)
            profile_tmp.write_text(profile_text, encoding="utf-8")

            # Compile stats build with profile to read exact goosew-assigned tuned capacities,
            # increasing --wasm-max-pages only if default 256 pages cannot satisfy all targets.
            def probe_tuned_capacities(max_pages):
                fl = ["--wasm-fixed-regions", "--wasm-region-profile", str(profile_tmp)]
                if max_pages != DEFAULT_FIXED_MAX_PAGES:
                    fl.extend(["--wasm-max-pages", str(max_pages)])
                wbytes = compile_wasm(
                    goosew, src, opt, [*fl, "--wasm-region-stats"], tmpdir / f"tuned_p{max_pages}.wasm"
                )
                return parse_region_table_from_wasm(wbytes)

            tuned_info = probe_tuned_capacities(DEFAULT_FIXED_MAX_PAGES)
            deficits = [
                (r["target_bytes"], tuned_info["regions"][r["id"]]["capacity_bytes"])
                for r in regions_out
                if r["target_bytes"] > tuned_info["regions"][r["id"]]["capacity_bytes"]
            ]
            if deficits:
                ratio = max(t / max(1, c) for t, c in deficits)
                needed_pages = math.ceil(DEFAULT_FIXED_MAX_PAGES * ratio * 1.08)
                # Round up to a clean multiple of 64 pages, capped at wasm32 max (65536).
                fixed_max_pages = min(65536, max(DEFAULT_FIXED_MAX_PAGES, ((needed_pages + 63) // 64) * 64))
                tuned_info = probe_tuned_capacities(fixed_max_pages)
                # One extra step if alignment/floor still leaves a tiny deficit.
                deficits2 = [
                    (r["target_bytes"], tuned_info["regions"][r["id"]]["capacity_bytes"])
                    for r in regions_out
                    if r["target_bytes"] > tuned_info["regions"][r["id"]]["capacity_bytes"]
                ]
                if deficits2 and fixed_max_pages < 65536:
                    ratio2 = max(t / max(1, c) for t, c in deficits2)
                    needed2 = math.ceil(fixed_max_pages * ratio2 * 1.1)
                    fixed_max_pages = min(65536, ((needed2 + 63) // 64) * 64)
                    tuned_info = probe_tuned_capacities(fixed_max_pages)

            for r in regions_out:
                tcap = tuned_info["regions"][r["id"]]["capacity_bytes"]
                r["tuned_capacity_bytes"] = tcap
                r["tuned_utilization_pct"] = round(100.0 * r["peak_bytes"] / tcap, 2) if tcap > 0 else 0.0

            # Validate real uninstrumented production build with --wasm-fixed-regions --wasm-region-profile!
            val_fixed_flags = ["--wasm-fixed-regions", "--wasm-region-profile", str(profile_tmp)]
            if fixed_max_pages != DEFAULT_FIXED_MAX_PAGES:
                val_fixed_flags.extend(["--wasm-max-pages", str(fixed_max_pages)])
            val_fixed_wasm = tmpdir / "validate_fixed_tuned.wasm"
            val_fixed_elf = tmpdir / "validate_fixed_tuned.elf"
            compile_wasm(goosew, src, opt, val_fixed_flags, val_fixed_wasm)
            compile_aot(wtime, val_fixed_wasm, val_fixed_elf)
            fixed_validated = True
            for idx, payload in enumerate(cases):
                res = run_elf(val_fixed_elf, guest_args, payload, src.parent, argv0=src.stem)
                if res["returncode"] != 0 or sha256_hex(res["stdout"]) != baseline_hashes[idx]:
                    fixed_validated = False
                    break

            display_prof = str(write_profile) if write_profile is not None else "<profile-file>"
            fixed_flags = ["--wasm-fixed-regions", "--wasm-region-profile", display_prof]
            if fixed_max_pages != DEFAULT_FIXED_MAX_PAGES:
                fixed_flags.extend(["--wasm-max-pages", str(fixed_max_pages)])

            if write_profile is not None:
                if not fixed_validated:
                    raise RuntimeError("refusing to write profile: validated tuned build output mismatch")
                write_profile.parent.mkdir(parents=True, exist_ok=True)
                write_profile.write_text(profile_text, encoding="utf-8")
        else:
            if write_profile is not None:
                profile_text = ""
                write_profile.parent.mkdir(parents=True, exist_ok=True)
                write_profile.write_text(profile_text, encoding="utf-8")

        # Validate recommended --wasm-sparse-stacks --wasm-stack-reserve <SIZE>.
        val_sparse_wasm = tmpdir / "validate_sparse.wasm"
        val_sparse_elf = tmpdir / "validate_sparse.elf"
        compile_wasm(goosew, src, opt, sparse_flags, val_sparse_wasm)
        compile_aot(wtime, val_sparse_wasm, val_sparse_elf)
        sparse_validated = True
        for idx, payload in enumerate(cases):
            res = run_elf(val_sparse_elf, guest_args, payload, src.parent, argv0=src.stem)
            if res["returncode"] != 0 or sha256_hex(res["stdout"]) != baseline_hashes[idx]:
                sparse_validated = False
                break

        # 4. Build diagnostic warnings list.
        warnings = []
        for r in regions_out:
            if "overflowed" in r["flags"]:
                warnings.append(
                    f"region {r['id']} ({r['label']}): overflowed default fixed capacity "
                    f"({format_bytes_human(r['peak_bytes'])} needed vs {format_bytes_human(r['capacity_bytes'])} default)"
                )
            elif "near-exhaustion" in r["flags"]:
                warnings.append(
                    f"region {r['id']} ({r['label']}): near exhaustion at {r['utilization_pct']:.1f}% "
                    f"({format_bytes_human(r['peak_bytes'])} / {format_bytes_human(r['capacity_bytes'])})"
                )
            elif "underutilized" in r["flags"]:
                warnings.append(
                    f"region {r['id']} ({r['label']}): underutilized/oversized at {r['utilization_pct']:.2f}% "
                    f"({format_bytes_human(r['peak_bytes'])} / {format_bytes_human(r['capacity_bytes'])})"
                )
            elif "unused" in r["flags"] and "oversized" in r["flags"]:
                warnings.append(
                    f"region {r['id']} ({r['label']}): unused (0 B peak) with "
                    f"{format_bytes_human(r['capacity_bytes'])} reserved"
                )

        # 5. Optional --compare-modes across fixed, fixed-tuned, sparse-stacks, multi-memory.
        modes_report = None
        if compare_modes:
            mode_specs = [("fixed-regions", ["--wasm-fixed-regions"])]
            if rcount > 0:
                tuned_cmp_flags = ["--wasm-fixed-regions", "--wasm-region-profile", str(profile_tmp)]
                if fixed_max_pages != DEFAULT_FIXED_MAX_PAGES:
                    tuned_cmp_flags.extend(["--wasm-max-pages", str(fixed_max_pages)])
                mode_specs.append(("fixed-regions-tuned", tuned_cmp_flags))
            mode_specs.append(("sparse-stacks", list(sparse_flags)))
            mode_specs.append(("multi-memory", ["--wasm-multi-memory"]))

            modes_report = []
            for mname, mflags in mode_specs:
                res = benchmark_mode(
                    goosew, wtime, src, opt, mname, mflags, cases, guest_args, baseline_hashes, tmpdir
                )
                if mname == "fixed-regions-tuned":
                    res["flags"] = list(fixed_flags)
                modes_report.append(res)

        total_peak = sum(r["peak_bytes"] for r in regions_out)
        total_cap = sum(r["capacity_bytes"] for r in regions_out)
        touched_count = sum(1 for r in regions_out if r["touched"])

        report = {
            "program": str(src),
            "file": src.name,
            "opt": opt,
            "headroom_pct": headroom_pct,
            "compiler": {
                "goosew": goosew_version,
            },
            "args": list(guest_args),
            "inputs": input_reports,
            "summary": {
                "region_count": rcount,
                "global_regions": gcount,
                "stack_regions": max(0, rcount - gcount),
                "touched_regions": touched_count,
                "total_peak_bytes": total_peak,
                "total_capacity_bytes": total_cap,
                "max_region_peak_bytes": max_peak,
                "activation_stack_base": fixed_info["activation_stack_base"],
                "activation_stack_limit": fixed_info["activation_stack_limit"],
                "activation_stack_exit_bytes": max(0, max_sp_exit - fixed_info["activation_stack_base"]),
                "default_fixed_overflowed": default_fixed_overflowed,
                "measurement_mode": measurement_mode,
            },
            "regions": regions_out,
            "warnings": warnings,
            "recommendations": {
                "region_profile_text": profile_text,
                "region_profile_path": str(write_profile) if write_profile is not None else None,
                "fixed_regions_flags": fixed_flags,
                "fixed_regions_max_pages": fixed_max_pages,
                "fixed_regions_validated": fixed_validated,
                "sparse_stack_reserve": sparse_reserve_str,
                "sparse_stack_reserve_bytes": sparse_reserve_bytes,
                "sparse_stacks_flags": sparse_flags,
                "sparse_stacks_validated": sparse_validated,
            },
        }
        if modes_report is not None:
            report["modes"] = modes_report
        return report


def render_text_report(report):
    s = report["summary"]
    rec = report["recommendations"]
    lines = []
    lines.append(
        f"Regions profile: {report['file']} ({report['opt']}, headroom {report['headroom_pct']:g}%, "
        f"measured via {s['measurement_mode']})"
    )
    lines.append(
        f"Summary: {s['region_count']} regions ({s['global_regions']} global, {s['stack_regions']} stack), "
        f"{s['touched_regions']} touched, total peak {format_bytes_human(s['total_peak_bytes'])} "
        f"/ {format_bytes_human(s['total_capacity_bytes'])} default fixed capacity"
    )
    if s["default_fixed_overflowed"]:
        lines.append(
            "Note: default 16 MiB fixed-regions overflowed on this workload; full peaks were captured "
            f"via {s['measurement_mode']}."
        )

    if s["region_count"] == 0:
        lines.append("No data regions exported (program uses only fixed/inline storage or legacy heap).")
    else:
        lines.append("")
        hdr = (
            f"{'ID':>3}  {'KIND':<6}  {'LABEL':<28}  {'TYPE':<16}  "
            f"{'PEAK':>10}  {'CAP':>10}  {'UTIL':>7}  {'TUNED_CAP':>10}  STATUS"
        )
        lines.append(hdr)
        lines.append("-" * len(hdr))
        for r in report["regions"]:
            label = r["label"]
            if len(label) > 28:
                label = label[:25] + "..."
            tstr = r["type"]
            if len(tstr) > 16:
                tstr = tstr[:13] + "..."
            lines.append(
                f"{r['id']:>3}  {r['kind']:<6}  {label:<28}  {tstr:<16}  "
                f"{format_bytes_human(r['peak_bytes']):>10}  "
                f"{format_bytes_human(r['capacity_bytes']):>10}  "
                f"{r['utilization_pct']:>6.2f}%  "
                f"{format_bytes_human(r['tuned_capacity_bytes']):>10}  "
                f"{r['status']}"
            )

    if report["warnings"]:
        lines.append("")
        lines.append("Flags:")
        for w in report["warnings"]:
            lines.append(f"  - {w}")

    lines.append("")
    lines.append("Recommendations:")
    if s["region_count"] > 0:
        v_fixed = "validated" if rec["fixed_regions_validated"] else "validation failed"
        lines.append(f"  Fixed regions ({v_fixed}): {' '.join(rec['fixed_regions_flags'])}")
        if rec["region_profile_path"]:
            lines.append(f"  Wrote region profile: {rec['region_profile_path']}")
        else:
            compact = ", ".join(f"{r['id']}:{r['profile_weight']}" for r in report["regions"])
            lines.append(f"  Region weights (use --write-profile FILE to save): {compact}")
    v_sparse = "validated" if rec["sparse_stacks_validated"] else "validation failed"
    lines.append(f"  Sparse stacks ({v_sparse}): {' '.join(rec['sparse_stacks_flags'])}")

    if "modes" in report:
        lines.append("")
        mhdr = (
            f"{'MODE':<20}  {'STATUS':<11}  {'WASM':>10}  {'ELF':>10}  "
            f"{'MEMS':>4}  {'PEAK_RSS':>10}  {'WALL_MS':>8}  {'CPU_MS':>8}  OUTPUT"
        )
        lines.append(mhdr)
        lines.append("-" * len(mhdr))
        for m in report["modes"]:
            rss = format_bytes_human(m["peak_rss_bytes"]) if m["peak_rss_bytes"] is not None else "-"
            wall = f"{m['elapsed_ms']:.2f}" if m["elapsed_ms"] is not None else "-"
            cpu = f"{m['cpu_ms']:.2f}" if m["cpu_ms"] is not None else "-"
            out_ok = "match" if m["output_matched"] else (m["error"] or "-")
            lines.append(
                f"{m['mode']:<20}  {m['status']:<11}  "
                f"{format_bytes_human(m['wasm_bytes']):>10}  "
                f"{format_bytes_human(m['elf_bytes']):>10}  "
                f"{m['memory_count']:>4}  {rss:>10}  {wall:>8}  {cpu:>8}  {out_ok}"
            )
    return "\n".join(lines)


def normalize_cli_argv(argv):
    """Allow option values starting with '-' (e.g. `--opt -O0`, `--args "--flag"`)."""
    out = []
    i = 0
    while i < len(argv):
        tok = argv[i]
        if tok == "--":
            out.extend(argv[i:])
            break
        if tok in ("--args", "--opt", "--headroom") and i + 1 < len(argv):
            out.append(f"{tok}={argv[i + 1]}")
            i += 2
            continue
        out.append(tok)
        i += 1
    return out


def main():
    parser = argparse.ArgumentParser(
        prog="goose-tools regions",
        description=__doc__,
        epilog=(
            "Exits 0 on success or 2 on error. Never modifies the source program. "
            "Use --write-profile FILE to save the ready-to-use --wasm-region-profile file."
        ),
    )
    parser.add_argument(
        "program",
        type=Path,
        help="Trusted .goose entry file. Compiled and EXECUTED on the provided inputs.",
    )
    parser.add_argument(
        "--input",
        type=Path,
        action="append",
        default=[],
        metavar="FILE",
        help="Feed this file to stdin. Repeat to aggregate max peak bytes across inputs. Default: empty stdin.",
    )
    parser.add_argument(
        "--args",
        dest="guest_args",
        default="",
        metavar='"..."',
        help="Quoted string of CLI arguments passed to the guest program (parsed shell-style).",
    )
    parser.add_argument(
        "--opt",
        choices=("-O0", "-O2"),
        default="-O2",
        help="Compiler optimization level (default: -O2).",
    )
    parser.add_argument(
        "--headroom",
        type=float,
        default=25.0,
        metavar="PCT",
        help="Headroom percentage added above observed peak bytes (default: 25).",
    )
    parser.add_argument(
        "--compare-modes",
        action="store_true",
        help="Compare Wasm size, ELF size, peak RSS, and runtime across fixed, tuned fixed, sparse-stacks, and multi-memory.",
    )
    parser.add_argument(
        "--write-profile",
        type=Path,
        default=None,
        metavar="FILE",
        help="Write the validated --wasm-region-profile file to FILE.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit a structured JSON report instead of human-readable tables.",
    )
    args = parser.parse_args(normalize_cli_argv(sys.argv[1:]))

    if not math.isfinite(args.headroom) or args.headroom < 0:
        parser.error("--headroom must be a finite non-negative number")
    try:
        parsed_guest_args = shlex.split(args.guest_args) if args.guest_args else []
    except ValueError as err:
        parser.error(f"invalid --args string: {err}")
    if args.program.suffix != ".goose" or not args.program.is_file():
        parser.error(f"expected an existing .goose file: {args.program}")
    for inp in args.input:
        if not inp.is_file():
            parser.error(f"--input must be an existing regular file: {inp}")

    try:
        report = analyze_program(
            args.program,
            inputs=args.input,
            guest_args=parsed_guest_args,
            opt=args.opt,
            headroom_pct=args.headroom,
            compare_modes=args.compare_modes,
            write_profile=args.write_profile,
        )
    except (OSError, RuntimeError, subprocess.SubprocessError, TimeoutError, ValueError) as err:
        print(f"goose-tools regions: error: {err}", file=sys.stderr)
        return 2

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(render_text_report(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
