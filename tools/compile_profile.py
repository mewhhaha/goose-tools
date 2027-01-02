"""Compile-time, AST/generic/lifetime complexity, and cache profiler for goosew.

Safety: compile-profile ONLY invokes goosew in compilation/check/IR-dump modes
(`--target wasm-direct`, `--check`, `--dump-ir`) and never executes the compiled
target program. However, goosew itself runs with the caller's filesystem and
environment access, reads `embed_file` paths, and can fetch remote package
imports, so run compile-profile only on trusted inputs or in an isolated
environment.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import statistics
import struct
import subprocess
import sys
import tempfile
import time

SCHEMA_VERSION = "goose-compile-profile/v1"
STRUCTURAL_VERSION = 2
DEFAULT_EXPANSION_LIMIT = 100_000
MASK64 = 0xFFFFFFFFFFFFFFFF

# Node kinds from src/frontend/model.goose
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
N_CALL = 20
N_FUNCTION_VALUE = 43
N_EXTERN = 50
N_CONST_FOR = 53
N_DEFER = 59
N_CONST_IF = 60
N_CONST_ASSERT = 61
N_YIELD = 62

# Node flags (additional syntactic/semantic flags for structural body digests)
F_VAR = 1
F_CONST = 2
F_UNSIGNED = 512
F_INCLUSIVE = 1024
F_REUSABLE = 131072
F_REUSABLE_SLICES = 262144
F_FROM_END = 536870912
F_TO_END = 1073741824

# Node kinds (additional)
N_TYPE_ARRAY = 39
N_TYPE_FN = 41
N_TYPE_PARAM = 42
N_RANGE = 46

# Node flags from src/frontend/model.goose
F_EXPORT = 4
F_EXTERN = 8
F_RECURSIVE = 16
F_REFERENCE = 32
F_GENERIC = 128
F_CHECKED = 256
F_CAPTURE = 4096
F_REACHABLE = 8192
F_THREAD = 65536
F_CHECKFREE = 1048576
F_INLINE = 2097152
F_NONLOCAL = 4194304
F_ROOT = 8796093022208
F_CORO = 18014398509481984
F_CORO_RESUME_FN = 72057594037927936

# Type kinds / flags / array kinds from src/frontend/model.goose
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

A_GROW = 3
A_GROWSHRINK = 4
A_SLICE = 5

# Symbol flags from src/frontend/model.goose
S_FUNCTION = 1
S_GLOBAL = 2
S_PARAMETER = 4
S_MUTABLE = 8
S_TYPE = 16
S_EXTERN = 32
S_BUILTIN = 64
S_CAPTURE = 128

# Token kinds from src/frontend/model.goose
T_CONST = 69
T_IF = 72
T_FOR = 75
T_IDENT = 1

PHASES = (
    ("parse", "parse_ns"),
    ("typecheck", "typecheck_ns"),
    ("lifetime", "lifetime_ns"),
    ("optimize", "optimize_ns"),
    ("backend", "backend_ns"),
)


class ProfileError(Exception):
    """Expected user or compiler failure that exits cleanly with status 2."""


# ---------------------------------------------------------------------------
# Exact SipHash-1-4 ARX sponge matching src/frontend/cache.goose
# ---------------------------------------------------------------------------


def _rotl64(x, n):
    return ((x << n) | (x >> (64 - n))) & MASK64


def _sip_round(v0, v1, v2, v3):
    v0 = (v0 + v1) & MASK64
    v1 = _rotl64(v1, 13) ^ v0
    v0 = _rotl64(v0, 32)
    v2 = (v2 + v3) & MASK64
    v3 = _rotl64(v3, 16) ^ v2
    v0 = (v0 + v3) & MASK64
    v3 = _rotl64(v3, 21) ^ v0
    v2 = (v2 + v1) & MASK64
    v1 = _rotl64(v1, 17) ^ v2
    v2 = _rotl64(v2, 32)
    return v0, v1, v2, v3


def cache_sponge_hex(data):
    """Compute goosew's exact 64-hex file digest (cache_sponge_hex)."""
    v0 = 0x736F6D6570736575
    v1 = 0x646F72616E646F6D
    v2 = 0x6C7967656E657261
    v3 = 0x7465646279746573
    words = 0

    def sp_i64(val):
        nonlocal v0, v1, v2, v3, words
        m = val & MASK64
        v3 ^= m
        v0, v1, v2, v3 = _sip_round(v0, v1, v2, v3)
        v0 ^= m
        words += 1

    n = len(data)
    sp_i64(n)
    pos = 0
    limit = n - 8
    while pos <= limit:
        sp_i64(int.from_bytes(data[pos:pos + 8], "little"))
        pos += 8
    if pos < n:
        sp_i64(int.from_bytes(data[pos:], "little"))
    sp_i64(words)
    v2 ^= 0xFF
    for _ in range(4):
        v0, v1, v2, v3 = _sip_round(v0, v1, v2, v3)
    raw = struct.pack("<4Q", v0, v1, v2, v3)
    return hashlib.sha256(raw).hexdigest()


# ---------------------------------------------------------------------------
# Cache directory inspection (m_*.manifest, l_*.life, is_*.isl/.isld, b_*.bin)
# ---------------------------------------------------------------------------


def _verify_footer(raw):
    if len(raw) < 70 or raw[-1:] != b"\n":
        return None, None
    footer_start = len(raw) - 69
    if raw[footer_start:footer_start + 4] != b"END ":
        return None, None
    footer_hex = raw[footer_start + 4:footer_start + 68].decode("ascii", "replace")
    if len(footer_hex) != 64 or any(c not in "0123456789abcdef" for c in footer_hex):
        return None, None
    actual = hashlib.sha256(raw[:footer_start]).hexdigest()
    if actual != footer_hex:
        return None, None
    return raw[:footer_start], footer_hex


def parse_manifest_file(path):
    """Parse a goosew m_<key>.manifest file (GOOSEW_CACHE_V3)."""
    try:
        raw = path.read_bytes()
    except OSError:
        return None
    body, footer_hex = _verify_footer(raw)
    if body is None:
        return {"file": path.name, "bytes": len(raw), "valid": False}
    text = body.decode("utf-8", "replace")
    pos = 0
    end = len(text)

    def read_line():
        nonlocal pos
        nl = text.find("\n", pos)
        if nl < 0:
            line = text[pos:]
            pos = end
            return line
        line = text[pos:nl]
        pos = nl + 1
        return line

    if read_line() != "GOOSEW_CACHE_V3":
        return {"file": path.name, "bytes": len(raw), "valid": False}
    key_line = read_line()
    mode_line = read_line()
    blob_line = read_line()
    stats_line = read_line()
    entries_line = read_line()
    try:
        key_hex = key_line.split(" ", 1)[1]
        mode = int(mode_line.split(" ", 1)[1])
        blob_parts = blob_line.split(" ")
        blob_hex, blob_len = blob_parts[1], int(blob_parts[2])
        st = [int(x) for x in stats_line.split(" ")[1:]]
        entry_count = int(entries_line.split(" ", 1)[1])
    except (IndexError, ValueError):
        return {"file": path.name, "bytes": len(raw), "valid": False}

    entries = []
    body_bytes = body
    bpos = len("\n".join([
        "GOOSEW_CACHE_V3", key_line, mode_line, blob_line, stats_line, entries_line
    ]).encode("utf-8")) + 1
    for _ in range(entry_count):
        nl = body_bytes.find(b"\n", bpos)
        if nl < 0:
            break
        hdr = body_bytes[bpos:nl].decode("utf-8", "replace")
        bpos = nl + 1
        parts = hdr.split(" ")
        kind = parts[0]
        if kind == "F" and len(parts) == 4:
            flen = int(parts[1])
            fhex = parts[2]
            plen = int(parts[3])
            epath = body_bytes[bpos:bpos + plen].decode("utf-8", "replace")
            bpos += plen + 1
            entries.append({"kind": "F", "length": flen, "digest": fhex, "path": epath})
        elif kind in ("A", "D") and len(parts) == 2:
            plen = int(parts[1])
            epath = body_bytes[bpos:bpos + plen].decode("utf-8", "replace")
            bpos += plen + 1
            entries.append({"kind": kind, "path": epath})
        else:
            break

    try:
        mtime_ns = path.stat().st_mtime_ns
    except OSError:
        mtime_ns = 0
    return {
        "file": path.name,
        "bytes": len(raw),
        "mtime_ns": mtime_ns,
        "valid": True,
        "key": key_hex,
        "mode": mode,
        "blob_hex": blob_hex,
        "blob_bytes": blob_len,
        "stats": {
            "functions": st[0] if len(st) > 0 else 0,
            "module_bytes": st[1] if len(st) > 1 else 0,
            "source_files": st[2] if len(st) > 2 else 0,
            "nodes": st[3] if len(st) > 3 else 0,
            "types": st[4] if len(st) > 4 else 0,
        },
        "entries": entries,
        "footer_sha256": footer_hex,
    }


def _norm_path_str(path_str):
    if not path_str:
        return ""
    try:
        return str(Path(path_str).resolve())
    except OSError:
        return os.path.normpath(path_str)


def manifest_matches_entry(manifest, entry_path):
    """Return True if a valid manifest belongs to entry_path (first F entry is p.sources[0])."""
    if not manifest or not manifest.get("valid"):
        return False
    target_norm = _norm_path_str(str(entry_path))
    for ent in manifest.get("entries", []):
        if ent.get("kind") == "F":
            return _norm_path_str(ent.get("path", "")) == target_norm
    return False


def select_relevant_cache_state(before_snap, after_snap, entry_path, expected_mode, pre_mismatches_by_key, stats):
    """Restrict manifest diffing and disk mismatch attribution to manifests for entry_path."""
    before_manifests = before_snap["manifests"]
    after_manifests = after_snap["manifests"]
    before_entry_keys = {k for k, m in before_manifests.items() if manifest_matches_entry(m, entry_path)}
    after_entry_keys = {k for k, m in after_manifests.items() if manifest_matches_entry(m, entry_path)}

    new_entry_keys = sorted(after_entry_keys - before_entry_keys)
    updated_entry_keys = sorted(
        k
        for k in (before_entry_keys & after_entry_keys)
        if (
            after_manifests[k].get("footer_sha256") != before_manifests[k].get("footer_sha256")
            or after_manifests[k].get("mtime_ns") != before_manifests[k].get("mtime_ns")
        )
    )

    cache_hit = bool(stats.get("cache_hit", False))
    relevant_mismatches = []
    cold_for_entry = False
    manifest_key_changed = False

    if cache_hit:
        relevant_mismatches = []
    elif updated_entry_keys:
        for k in updated_entry_keys:
            relevant_mismatches.extend(pre_mismatches_by_key.get(k, []))
    elif new_entry_keys:
        if not before_entry_keys:
            cold_for_entry = True
        else:
            manifest_key_changed = True
    else:
        # Same key rewritten with identical bytes & mtime tick (e.g., corrupted blob repaired).
        same_mode_dirty = [
            k
            for k in sorted(before_entry_keys)
            if before_manifests[k].get("mode") == expected_mode and pre_mismatches_by_key.get(k)
        ]
        if same_mode_dirty:
            for k in same_mode_dirty:
                relevant_mismatches.extend(pre_mismatches_by_key.get(k, []))
        elif not before_entry_keys:
            cold_for_entry = True

    return {
        "before_entry_keys": sorted(before_entry_keys),
        "after_entry_keys": sorted(after_entry_keys),
        "new_entry_keys": new_entry_keys,
        "updated_entry_keys": updated_entry_keys,
        "cold_for_entry": cold_for_entry,
        "manifest_key_changed": manifest_key_changed,
        "disk_mismatches": relevant_mismatches,
    }


def check_manifest_against_disk(manifest, cache_dir):
    """Verify every F/A/D entry and blob of a manifest against current disk state."""
    mismatches = []
    for ent in manifest.get("entries", []):
        kind = ent["kind"]
        epath = Path(ent["path"])
        if kind == "F":
            if not epath.is_file():
                mismatches.append({"kind": "missing_file", "path": ent["path"]})
                continue
            try:
                data = epath.read_bytes()
            except OSError:
                mismatches.append({"kind": "unreadable_file", "path": ent["path"]})
                continue
            if len(data) != ent["length"]:
                mismatches.append({
                    "kind": "modified_file",
                    "path": ent["path"],
                    "detail": f"size changed ({ent['length']} -> {len(data)} bytes)",
                })
            else:
                digest = cache_sponge_hex(data)
                if digest != ent["digest"]:
                    mismatches.append({
                        "kind": "modified_file",
                        "path": ent["path"],
                        "detail": "content digest changed (same byte length)",
                    })
        elif kind == "A":
            if epath.exists():
                mismatches.append({
                    "kind": "absent_probe_appeared",
                    "path": ent["path"],
                    "detail": "previously absent probed path now exists",
                })
        elif kind == "D":
            if not epath.is_dir():
                mismatches.append({
                    "kind": "missing_dir",
                    "path": ent["path"],
                    "detail": "tracked directory no longer exists",
                })
    if manifest.get("mode") != 2 and manifest.get("blob_hex"):
        blob_path = Path(cache_dir) / f"b_{manifest['blob_hex']}.bin"
        if not blob_path.is_file():
            mismatches.append({
                "kind": "missing_blob",
                "path": str(blob_path),
                "detail": "cached output blob missing",
            })
        else:
            try:
                blob_data = blob_path.read_bytes()
            except OSError:
                mismatches.append({
                    "kind": "unreadable_blob",
                    "path": str(blob_path),
                    "detail": "cached output blob unreadable",
                })
            else:
                expected_len = manifest.get("blob_bytes")
                if expected_len is not None and len(blob_data) != expected_len:
                    mismatches.append({
                        "kind": "corrupt_blob",
                        "path": str(blob_path),
                        "detail": f"cached output blob length mismatch ({expected_len} expected, {len(blob_data)} on disk)",
                    })
                elif hashlib.sha256(blob_data).hexdigest() != manifest["blob_hex"]:
                    mismatches.append({
                        "kind": "corrupt_blob",
                        "path": str(blob_path),
                        "detail": "cached output blob SHA-256 digest mismatch",
                    })
    return mismatches


def parse_life_cert_file(path):
    """Parse header metadata of l_<fp>.life."""
    try:
        raw = path.read_bytes()
    except OSError:
        return None
    body, footer_hex = _verify_footer(raw)
    if body is None:
        return {"file": path.name, "bytes": len(raw), "valid": False}
    lines = body.split(b"\n", 4)
    if len(lines) < 3 or lines[0] != b"GOOSEW_LIFE_V1":
        return {"file": path.name, "bytes": len(raw), "valid": False}
    fp = lines[1].decode("ascii", "replace").split(" ", 1)[-1]
    try:
        syms = int(lines[2].decode("ascii", "replace").split(" ", 1)[-1])
    except ValueError:
        syms = 0
    return {
        "file": path.name,
        "bytes": len(raw),
        "valid": True,
        "fp": fp,
        "symbols": syms,
        "footer_sha256": footer_hex,
    }


def parse_island_file(path):
    """Parse header metadata of is_<ctx>.isl or is_<ctx>.isld."""
    try:
        raw = path.read_bytes()
    except OSError:
        return None
    if path.suffix == ".isl":
        if len(raw) < 9 + 64 + 69 or raw[:9] != b"GOOSEISL1":
            return {"file": path.name, "bytes": len(raw), "valid": False}
        body, footer_hex = _verify_footer(raw)
        ctx = raw[9:73].decode("ascii", "replace")
        return {
            "file": path.name,
            "bytes": len(raw),
            "valid": body is not None,
            "ctx_hex": ctx,
            "base_sha256": footer_hex,
        }
    if path.suffix == ".isld":
        if len(raw) < 141 or raw[:9] != b"GOOSEISD1":
            return {"file": path.name, "bytes": len(raw), "valid": False}
        ctx = raw[9:73].decode("ascii", "replace")
        base_sha = raw[73:137].decode("ascii", "replace")
        chunks = raw.count(b"GOOSEISD1")
        return {
            "file": path.name,
            "bytes": len(raw),
            "valid": True,
            "ctx_hex": ctx,
            "base_sha256": base_sha,
            "chunks": chunks,
        }
    return None


def snapshot_cache_dir(cache_dir):
    """Capture complete metadata of a goosew --cache-dir directory."""
    cdir = Path(cache_dir)
    manifests = {}
    life_certs = {}
    islands = {}
    island_deltas = {}
    blobs = {}
    total_bytes = 0
    if cdir.is_dir():
        for item in sorted(cdir.iterdir(), key=lambda p: p.name):
            if not item.is_file():
                continue
            try:
                sz = item.stat().st_size
            except OSError:
                continue
            total_bytes += sz
            name = item.name
            if name.startswith("m_") and name.endswith(".manifest"):
                parsed = parse_manifest_file(item)
                if parsed:
                    manifests[parsed.get("key", name)] = parsed
            elif name.startswith("l_") and name.endswith(".life"):
                parsed = parse_life_cert_file(item)
                if parsed:
                    life_certs[parsed.get("fp", name)] = parsed
            elif name.startswith("is_") and name.endswith(".isl"):
                parsed = parse_island_file(item)
                if parsed:
                    islands[parsed.get("ctx_hex", name)] = parsed
            elif name.startswith("is_") and name.endswith(".isld"):
                parsed = parse_island_file(item)
                if parsed:
                    island_deltas[parsed.get("ctx_hex", name)] = parsed
            elif name.startswith("b_") and name.endswith(".bin"):
                bhex = name[2:-4]
                blobs[bhex] = {"file": name, "bytes": sz}
    return {
        "dir": str(cdir),
        "exists": cdir.is_dir(),
        "total_bytes": total_bytes,
        "manifests": manifests,
        "life_certs": life_certs,
        "islands": islands,
        "island_deltas": island_deltas,
        "blobs": blobs,
    }


def summarize_cache_snapshot(snap):
    """Compact JSON-safe summary of a cache directory snapshot."""
    return {
        "dir": snap["dir"],
        "exists": snap["exists"],
        "total_bytes": snap["total_bytes"],
        "manifest_keys": sorted(snap["manifests"].keys()),
        "life_cert_fps": sorted(snap["life_certs"].keys()),
        "island_ctx_hexes": sorted(snap["islands"].keys()),
        "island_delta_ctx_hexes": sorted(snap["island_deltas"].keys()),
        "blob_count": len(snap["blobs"]),
    }


# ---------------------------------------------------------------------------
# Wasm binary parser for exact per-function body sizes (--wasm-names)
# ---------------------------------------------------------------------------


def _read_uleb(buf, pos):
    val = 0
    shift = 0
    n = len(buf)
    while pos < n:
        b = buf[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return val, pos
        shift += 7
    raise ValueError("truncated LEB128")


def _skip_limits(buf, pos):
    flags = buf[pos]
    pos += 1
    _, pos = _read_uleb(buf, pos)
    if flags & 1:
        _, pos = _read_uleb(buf, pos)
    if flags & 8:
        # Custom page size proposal adds a page size exponent
        _, pos = _read_uleb(buf, pos)
    return pos


_WASM_VALTYPES = {
    0x7F: "i32",
    0x7E: "i64",
    0x7D: "f32",
    0x7C: "f64",
    0x7B: "v128",
    0x70: "funcref",
    0x6F: "externref",
}


def parse_wasm_function_sizes(wasm_path):
    """Decode Wasm type/function/code sections and custom name section function names."""
    try:
        data = Path(wasm_path).read_bytes()
    except OSError:
        return None
    if len(data) < 8 or data[:4] != b"\x00asm":
        return None
    pos = 8
    imported_funcs = 0
    wasm_types = []
    func_type_indices = []
    code_sizes = []
    func_names = {}
    section_bytes = {}
    try:
        while pos < len(data):
            sec_id = data[pos]
            pos += 1
            sec_len, pos = _read_uleb(data, pos)
            end = pos + sec_len
            if end > len(data):
                break
            section_bytes[sec_id] = section_bytes.get(sec_id, 0) + sec_len
            if sec_id == 1:  # Type section
                cnt, p = _read_uleb(data, pos)
                for _ in range(cnt):
                    form = data[p]
                    p += 1
                    if form != 0x60:
                        wasm_types.append(None)
                        break
                    pc, p = _read_uleb(data, p)
                    params = tuple(_WASM_VALTYPES.get(data[p + i], f"0x{data[p + i]:02x}") for i in range(pc))
                    p += pc
                    rc, p = _read_uleb(data, p)
                    results = tuple(_WASM_VALTYPES.get(data[p + i], f"0x{data[p + i]:02x}") for i in range(rc))
                    p += rc
                    wasm_types.append((params, results))
            elif sec_id == 2:  # Import section
                cnt, p = _read_uleb(data, pos)
                for _ in range(cnt):
                    mlen, p = _read_uleb(data, p)
                    p += mlen
                    nlen, p = _read_uleb(data, p)
                    p += nlen
                    kind = data[p]
                    p += 1
                    if kind == 0:  # func
                        _, p = _read_uleb(data, p)
                        imported_funcs += 1
                    elif kind == 1:  # table
                        p += 1
                        p = _skip_limits(data, p)
                    elif kind == 2:  # memory
                        p = _skip_limits(data, p)
                    elif kind == 3:  # global
                        p += 2
                    elif kind == 4:  # tag
                        p += 1
                        _, p = _read_uleb(data, p)
                    else:
                        break
            elif sec_id == 3:  # Function section (type index per defined function)
                cnt, p = _read_uleb(data, pos)
                for _ in range(cnt):
                    tidx, p = _read_uleb(data, p)
                    func_type_indices.append(tidx)
            elif sec_id == 10:  # Code section
                cnt, p = _read_uleb(data, pos)
                for _ in range(cnt):
                    body_size, p = _read_uleb(data, p)
                    code_sizes.append(body_size)
                    p += body_size
            elif sec_id == 0:  # Custom section
                nlen, p = _read_uleb(data, pos)
                cname = data[p:p + nlen].decode("utf-8", "replace")
                p += nlen
                if cname == "name":
                    while p < end:
                        sub_id = data[p]
                        p += 1
                        sub_len, p = _read_uleb(data, p)
                        sub_end = p + sub_len
                        if sub_id == 1:  # Function names subsection
                            cnt, q = _read_uleb(data, p)
                            for _ in range(cnt):
                                fidx, q = _read_uleb(data, q)
                                flen, q = _read_uleb(data, q)
                                func_names[fidx] = data[q:q + flen].decode("utf-8", "replace")
                                q += flen
                        p = sub_end
            pos = end
    except (IndexError, ValueError):
        return None

    functions = []
    by_name = {}
    by_name_entries = {}
    for i, sz in enumerate(code_sizes):
        fidx = imported_funcs + i
        name = func_names.get(fidx, "")
        wsig = None
        if i < len(func_type_indices):
            ti = func_type_indices[i]
            if 0 <= ti < len(wasm_types):
                wsig = wasm_types[ti]
        rec = {"wasm_index": fidx, "name": name, "wasm_bytes": sz, "wasm_sig": wsig}
        functions.append(rec)
        if name:
            by_name.setdefault(name, []).append(sz)
            by_name_entries.setdefault(name, []).append(rec)

    return {
        "module_bytes": len(data),
        "code_section_bytes": section_bytes.get(10, 0),
        "imported_functions": imported_funcs,
        "defined_functions": len(code_sizes),
        "named_defined_functions": sum(1 for f in functions if f["name"]),
        "functions": functions,
        "by_name": by_name,
        "by_name_entries": by_name_entries,
    }


# ---------------------------------------------------------------------------
# goosew subprocess helpers (compile-only, never executes target code)
# ---------------------------------------------------------------------------


def find_goosew():
    env_bin = os.environ.get("GOOSEW")
    if env_bin and Path(env_bin).is_file():
        return env_bin
    found = shutil.which("goosew")
    if found:
        return found
    raise ProfileError("Cannot find goosew. Run through bin/goose-tools or set GOOSEW.")


def goosew_stdlib_dir(goosew_bin, stdlib_override):
    if stdlib_override:
        return Path(stdlib_override).resolve()
    cand = Path(goosew_bin).resolve().parent / "stdlib"
    return cand if cand.is_dir() else None


def _base_env():
    env = dict(os.environ)
    env["GOOSEW_DAEMON"] = "0"
    return env


def run_goosew_compile(
    goosew_bin,
    entry_path,
    *,
    opt="-O2",
    compiler="classic",
    check_only=False,
    stdlib=None,
    expansion_limit=None,
    cache_dir=None,
    stats_path=None,
    wasm_path=None,
):
    cmd = [goosew_bin, str(entry_path), "--no-daemon"]
    if compiler in ("classic", "gosling"):
        cmd.extend(["--compiler", compiler])
    if stdlib:
        cmd.extend(["--stdlib", str(stdlib)])
    if expansion_limit is not None and expansion_limit != DEFAULT_EXPANSION_LIMIT:
        cmd.extend(["--expansion-node-limit", str(expansion_limit)])
    if check_only:
        cmd.append("--check")
    else:
        cmd.extend(["--target", "wasm-direct", "--wasm-bundled-host", "--wasm-names", opt])
        if wasm_path is not None:
            cmd.extend(["-o", str(wasm_path)])
    if stats_path is not None:
        cmd.extend(["--wasm-stats", str(stats_path)])
    if cache_dir is not None:
        cmd.extend(["--cache-dir", str(cache_dir)])

    t0 = time.perf_counter_ns()
    proc = subprocess.run(cmd, env=_base_env(), capture_output=True, text=True, timeout=300)
    wall_ns = time.perf_counter_ns() - t0
    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout).strip()
        raise ProfileError(f"goosew failed (exit {proc.returncode}):\n{msg}")
    stats = json.loads(Path(stats_path).read_text()) if stats_path and Path(stats_path).is_file() else {}
    return stats, wall_ns, proc.stderr


def run_goosew_deps(goosew_bin, entry_path, deps_path, *, stdlib=None, expansion_limit=None):
    cmd = [goosew_bin, str(entry_path), "--no-daemon", "--compiler", "classic", "--check", "--wasm-deps", str(deps_path)]
    if stdlib:
        cmd.extend(["--stdlib", str(stdlib)])
    if expansion_limit is not None and expansion_limit != DEFAULT_EXPANSION_LIMIT:
        cmd.extend(["--expansion-node-limit", str(expansion_limit)])
    proc = subprocess.run(cmd, env=_base_env(), capture_output=True, text=True, timeout=300)
    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout).strip()
        raise ProfileError(f"goosew --wasm-deps failed (exit {proc.returncode}):\n{msg}")
    if not Path(deps_path).is_file():
        return []
    return json.loads(Path(deps_path).read_text())


def run_goosew_dump_ir(goosew_bin, entry_path, *, stdlib=None, expansion_limit=None):
    cmd = [goosew_bin, str(entry_path), "--no-daemon", "--dump-ir"]
    if stdlib:
        cmd.extend(["--stdlib", str(stdlib)])
    if expansion_limit is not None and expansion_limit != DEFAULT_EXPANSION_LIMIT:
        cmd.extend(["--expansion-node-limit", str(expansion_limit)])
    proc = subprocess.run(cmd, env=_base_env(), capture_output=True, text=True, timeout=300)
    if proc.returncode != 0:
        msg = (proc.stderr or proc.stdout).strip()
        raise ProfileError(f"goosew --dump-ir failed (exit {proc.returncode}):\n{msg}")
    try:
        return json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        raise ProfileError(f"Failed to parse goosew --dump-ir JSON: {exc}") from exc


# ---------------------------------------------------------------------------
# Phase timing aggregation
# ---------------------------------------------------------------------------


def aggregate_phase_timings(round_records):
    """Aggregate one or more timing rounds into median/min/max ms and % share."""
    phase_samples = {name: [] for name, _ in PHASES}
    total_samples = []
    wall_samples = []
    for stats, wall_ns in round_records:
        tot = 0
        for name, key in PHASES:
            ns = int(stats.get(key, 0) or 0)
            phase_samples[name].append(ns)
            tot += ns
        total_samples.append(tot)
        wall_samples.append(wall_ns)

    def summarize(samples_ns):
        med = statistics.median(samples_ns)
        return {
            "median_ns": int(round(med)),
            "min_ns": min(samples_ns),
            "max_ns": max(samples_ns),
            "median_ms": round(med / 1e6, 3),
            "min_ms": round(min(samples_ns) / 1e6, 3),
            "max_ms": round(max(samples_ns) / 1e6, 3),
        }

    total_sum = summarize(total_samples)
    total_med = total_sum["median_ns"]
    phases_out = {}
    for name, _ in PHASES:
        s = summarize(phase_samples[name])
        s["share_pct"] = round(100.0 * s["median_ns"] / total_med, 2) if total_med > 0 else 0.0
        phases_out[name] = s

    check_ns = phases_out["typecheck"]["median_ns"] + phases_out["lifetime"]["median_ns"]
    frontend_ns = phases_out["parse"]["median_ns"] + check_ns
    return {
        "rounds": len(round_records),
        "phases": phases_out,
        "total": total_sum,
        "wall": summarize(wall_samples),
        "lifetime_share_of_check_pct": round(100.0 * phases_out["lifetime"]["median_ns"] / check_ns, 2) if check_ns > 0 else 0.0,
        "lifetime_share_of_frontend_pct": round(100.0 * phases_out["lifetime"]["median_ns"] / frontend_ns, 2) if frontend_ns > 0 else 0.0,
    }


# ---------------------------------------------------------------------------
# AST / Generic / const-expansion / Lifetime complexity analysis from IR
# ---------------------------------------------------------------------------


def _is_stdlib_path(path_str, stdlib_dir):
    if not path_str:
        return False
    if stdlib_dir is not None:
        try:
            Path(path_str).resolve().relative_to(stdlib_dir)
            return True
        except (ValueError, OSError):
            pass
    norm = path_str.replace("\\", "/")
    return "/stdlib/" in norm or norm == "prelude"


def _display_path(path_str, project_root, stdlib_dir):
    if not path_str:
        return "<unknown>"
    if path_str == "prelude":
        return "prelude"
    p = Path(path_str)
    if stdlib_dir is not None:
        try:
            rel = p.resolve().relative_to(stdlib_dir)
            return f"stdlib/{rel.as_posix()}"
        except (ValueError, OSError):
            pass
    if project_root is not None:
        try:
            rel = p.resolve().relative_to(project_root)
            return rel.as_posix()
        except (ValueError, OSError):
            pass
    return path_str


def _walk_subtree_count_and_calls(nodes, root_id, *, stop_at_nested_fn=True):
    """Iteratively count nodes and collect called symbol IDs inside one subtree."""
    nlen = len(nodes)
    if root_id < 0 or root_id >= nlen:
        return 0, [], 0, 0
    seen = {root_id}
    calls = []
    defer_count = 0
    yield_count = 0
    root = nodes[root_id]
    stack = []
    # For the root node itself, do NOT follow root['next'] (sibling decl).
    for field in ("first", "left", "right", "third"):
        cid = root[field]
        if 0 <= cid < nlen and cid not in seen:
            seen.add(cid)
            stack.append(cid)
    while stack:
        nid = stack.pop()
        n = nodes[nid]
        kind = n["kind"]
        if kind == N_CALL and n["symbol"] >= 0:
            calls.append(n["symbol"])
        elif kind == N_DEFER:
            defer_count += 1
        elif kind == N_YIELD:
            yield_count += 1
        # Always follow sibling next inside the subtree (not for root_id).
        nxt = n["next"]
        if 0 <= nxt < nlen and nxt not in seen:
            seen.add(nxt)
            stack.append(nxt)
        if stop_at_nested_fn and kind == N_FUNCTION and nid != root_id:
            continue
        for field in ("first", "left", "right", "third"):
            cid = n[field]
            if 0 <= cid < nlen and cid not in seen:
                seen.add(cid)
                stack.append(cid)
    return len(seen), calls, defer_count, yield_count


def _type_signature_str(types, nodes, tokens, symbols, tid, depth=0, visiting=None):
    """Stable human-readable signature string for a type ID (for diffing)."""
    if tid < 0 or tid >= len(types):
        return "?"
    if visiting is None:
        visiting = set()
    if tid in visiting or depth > 12:
        return f"rec#{tid}"
    t = types[tid]
    kind = t["kind"]
    flags = t["flags"]
    pfx = ""
    if flags & TF_CONST:
        pfx += "const "
    if flags & TF_LINEAR:
        pfx += "linear "
    if kind == TY_VOID:
        return "void"
    if kind == TY_BOOL:
        return "bool"
    if kind == TY_INT:
        sign = "u" if (flags & TF_UNSIGNED) else "i"
        return f"{pfx}{sign}{t['size'] * 8}"
    if kind == TY_FLOAT:
        return f"{pfx}f{t['size'] * 8}"
    if kind == TY_REF:
        visiting.add(tid)
        inner = _type_signature_str(types, nodes, tokens, symbols, t["element"], depth + 1, visiting)
        visiting.discard(tid)
        opt = "?" if (flags & TF_OPTIONAL) else ""
        return f"{pfx}{inner}&{opt}"
    if kind == TY_SLICE:
        visiting.add(tid)
        inner = _type_signature_str(types, nodes, tokens, symbols, t["element"], depth + 1, visiting)
        visiting.discard(tid)
        return f"{pfx}{inner}[:]"
    if kind == TY_ARRAY:
        visiting.add(tid)
        inner = _type_signature_str(types, nodes, tokens, symbols, t["element"], depth + 1, visiting)
        visiting.discard(tid)
        ak = t["array_kind"]
        if ak == A_GROW:
            return f"{pfx}{inner}[>..]"
        if ak == A_GROWSHRINK:
            return f"{pfx}{inner}[<>..]"
        if ak == A_SLICE:
            return f"{pfx}{inner}[:]"
        return f"{pfx}{inner}[{t['count']}]"
    if kind in (TY_STRUCT, TY_ENUM):
        decl = t["declaration"]
        name = _decl_name(nodes, tokens, symbols, decl)
        tag = "struct" if kind == TY_STRUCT else "enum"
        return f"{pfx}{tag}:{name}"
    if kind == TY_TUPLE:
        visiting.add(tid)
        parts = []
        at = t["first"]
        while 0 <= at < len(nodes):
            parts.append(_type_signature_str(types, nodes, tokens, symbols, nodes[at]["type_id"], depth + 1, visiting))
            at = nodes[at]["next"]
        visiting.discard(tid)
        return f"({','.join(parts)})"
    if kind == TY_FN:
        visiting.add(tid)
        params = []
        at = t["first"]
        while 0 <= at < len(nodes):
            params.append(_type_signature_str(types, nodes, tokens, symbols, nodes[at]["type_id"], depth + 1, visiting))
            at = nodes[at]["next"]
        ret = _type_signature_str(types, nodes, tokens, symbols, t["element"], depth + 1, visiting)
        visiting.discard(tid)
        return f"fn({','.join(params)})->{ret}"
    return f"ty{kind}"


def _decl_name(nodes, tokens, symbols, nid):
    if nid < 0 or nid >= len(nodes):
        return "<unknown>"
    n = nodes[nid]
    sid = n["symbol"]
    if 0 <= sid < len(symbols):
        ntok = symbols[sid]["name_token"]
        if 0 <= ntok < len(tokens):
            return tokens[ntok]["text"]
    tok = n["token"]
    if 0 <= tok < len(tokens):
        return tokens[tok]["text"]
    return f"node#{nid}"


def _type_lifetime_properties(types, nodes):
    """Classify each type for reference/holder/root-struct lifetime complexity."""
    tlen = len(types)
    is_ref = [False] * tlen
    holds_ref = [False] * tlen
    has_root_struct = [False] * tlen
    has_growshrink = [False] * tlen
    memo_state = [0] * tlen  # 0 unvisited, 1 visiting, 2 done

    def visit(tid):
        if tid < 0 or tid >= tlen:
            return
        if memo_state[tid] != 0:
            return
        memo_state[tid] = 1
        t = types[tid]
        kind = t["kind"]
        if kind == TY_REF:
            is_ref[tid] = True
            holds_ref[tid] = True
            visit(t["element"])
            if 0 <= t["element"] < tlen:
                if has_root_struct[t["element"]]:
                    has_root_struct[tid] = True
                if has_growshrink[t["element"]]:
                    has_growshrink[tid] = True
        elif kind == TY_SLICE:
            is_ref[tid] = True
            holds_ref[tid] = True
            visit(t["element"])
            if 0 <= t["element"] < tlen and has_root_struct[t["element"]]:
                has_root_struct[tid] = True
        elif kind == TY_ARRAY:
            if t["array_kind"] in (A_GROW, A_GROWSHRINK):
                has_growshrink[tid] = True
            visit(t["element"])
            if 0 <= t["element"] < tlen:
                if holds_ref[t["element"]]:
                    holds_ref[tid] = True
                if has_root_struct[t["element"]]:
                    has_root_struct[tid] = True
                if has_growshrink[t["element"]]:
                    has_growshrink[tid] = True
        elif kind in (TY_STRUCT, TY_ENUM):
            decl = t["declaration"]
            if kind == TY_STRUCT and 0 <= decl < len(nodes) and (nodes[decl]["flags"] & F_ROOT):
                has_root_struct[tid] = True
            at = t["first"]
            while 0 <= at < len(nodes):
                ft = nodes[at]["type_id"]
                visit(ft)
                if 0 <= ft < tlen:
                    if holds_ref[ft]:
                        holds_ref[tid] = True
                    if has_root_struct[ft]:
                        has_root_struct[tid] = True
                    if has_growshrink[ft]:
                        has_growshrink[tid] = True
                at = nodes[at]["next"]
        elif kind == TY_TUPLE:
            at = t["first"]
            while 0 <= at < len(nodes):
                ft = nodes[at]["type_id"]
                visit(ft)
                if 0 <= ft < tlen:
                    if holds_ref[ft]:
                        holds_ref[tid] = True
                    if has_root_struct[ft]:
                        has_root_struct[tid] = True
                    if has_growshrink[ft]:
                        has_growshrink[tid] = True
                at = nodes[at]["next"]
        memo_state[tid] = 2

    for i in range(tlen):
        visit(i)
    return is_ref, holds_ref, has_root_struct, has_growshrink


def _tarjan_sccs(adj):
    """Iterative Tarjan's SCC over adjacency dict {u: [v, ...]}."""
    index = 0
    indices = {}
    lowlink = {}
    on_stack = set()
    stack = []
    sccs = []

    for start in adj:
        if start in indices:
            continue
        call_stack = [(start, 0)]
        indices[start] = lowlink[start] = index
        index += 1
        stack.append(start)
        on_stack.add(start)

        while call_stack:
            u, edge_i = call_stack[-1]
            nbrs = adj.get(u, ())
            if edge_i < len(nbrs):
                call_stack[-1] = (u, edge_i + 1)
                v = nbrs[edge_i]
                if v not in adj:
                    continue
                if v not in indices:
                    indices[v] = lowlink[v] = index
                    index += 1
                    stack.append(v)
                    on_stack.add(v)
                    call_stack.append((v, 0))
                elif v in on_stack:
                    if indices[v] < lowlink[u]:
                        lowlink[u] = indices[v]
            else:
                call_stack.pop()
                if call_stack:
                    parent = call_stack[-1][0]
                    if lowlink[u] < lowlink[parent]:
                        lowlink[parent] = lowlink[u]
                if lowlink[u] == indices[u]:
                    comp = []
                    while True:
                        w = stack.pop()
                        on_stack.remove(w)
                        comp.append(w)
                        if w == u:
                            break
                    sccs.append(comp)
    return sccs


def _clone_subtree_size(nodes, root_id):
    """Iteratively count exact AST nodes visited by checker.goose's check_clone(root_id)."""
    nlen = len(nodes)
    if root_id < 0 or root_id >= nlen:
        return 0
    seen = set()
    stack = [(root_id, False)]
    while stack:
        nid, follow_next = stack.pop()
        if nid < 0 or nid >= nlen or nid in seen:
            continue
        seen.add(nid)
        n = nodes[nid]
        kind = n["kind"]
        if follow_next and n["next"] >= 0:
            stack.append((n["next"], True))
        if n["first"] >= 0:
            stack.append((n["first"], True))
        if n["left"] >= 0:
            stack.append((n["left"], kind in (N_FUNCTION, N_FUNCTION_VALUE, N_TYPE_FN, N_CONST_FOR)))
        if n["right"] >= 0:
            stack.append((n["right"], False))
        if n["third"] >= 0:
            stack.append((n["third"], kind in (N_FUNCTION, N_STRUCT, N_ENUM)))
    return len(seen)


def _wasm_valtype_for_type(types, tid, pointer_bytes):
    if tid < 0 or tid >= len(types):
        return None
    t = types[tid]
    kind = t["kind"]
    if kind == TY_BOOL:
        return "i32"
    if kind == TY_INT:
        return "i64" if t["size"] == 8 else "i32"
    if kind == TY_FLOAT:
        return "f64" if t["size"] == 8 else "f32"
    if kind == TY_REF:
        return "i64" if pointer_bytes == 8 else "i32"
    if kind == TY_SLICE:
        return "i64" if pointer_bytes == 4 else None
    return None


def _expected_wasm_sig(types, nodes, fn_ty, pointer_bytes):
    """Return exact Wasm (params, results) tuple when ABI lowering is unambiguous, else None."""
    if fn_ty < 0 or fn_ty >= len(types) or types[fn_ty]["kind"] != TY_FN:
        return None
    ft = types[fn_ty]
    params = []
    at = ft["first"]
    while 0 <= at < len(nodes):
        vt = _wasm_valtype_for_type(types, nodes[at]["type_id"], pointer_bytes)
        if vt is None:
            return None
        params.append(vt)
        at = nodes[at]["next"]
    ret_tid = ft["element"]
    if ret_tid < 0 or (ret_tid < len(types) and types[ret_tid]["kind"] == TY_VOID):
        results = ()
    else:
        rt = _wasm_valtype_for_type(types, ret_tid, pointer_bytes)
        if rt is None:
            return None
        results = (rt,)
    return (tuple(params), results)


def analyze_ir(ir_data, stats_data, wasm_info, *, project_root, stdlib_dir, expansion_limit, top_n):
    """Analyze --dump-ir + --wasm-stats + parsed Wasm binary for complexity signals."""
    sources = ir_data.get("sources", [])
    tokens = ir_data.get("tokens", [])
    nodes = ir_data.get("nodes", [])
    types = ir_data.get("types", [])
    symbols = ir_data.get("symbols", [])
    pointer_bytes = int(ir_data.get("pointer_bytes", 4) or 4)

    nlen = len(nodes)
    tlen = len(tokens)
    slen = len(sources)
    symlen = len(symbols)

    # Map emitted functions from stats.json (node IDs in classic, names in gosling)
    emitted_by_id = {}
    emitted_by_source = {}
    for entry in stats_data.get("function_names", []):
        src = entry.get("source", "")
        emitted_by_source[src] = emitted_by_source.get(src, 0) + 1
        if stats_data.get("implementation") == "goose":
            emitted_by_id[entry.get("id", -1)] = entry

    # Prepare Wasm function entries lookup by name (preserving signature metadata)
    wasm_name_entries = {}
    if wasm_info:
        for nm, ent_list in wasm_info.get("by_name_entries", {}).items():
            wasm_name_entries[nm] = list(ent_list)

    # Map source path -> canonical index
    src_is_std = [_is_stdlib_path(s, stdlib_dir) for s in sources]
    src_disp = [_display_path(s, project_root, stdlib_dir) for s in sources]

    # Per-file stats accumulator
    file_stats = []
    for idx, spath in enumerate(sources):
        file_stats.append({
            "source_index": idx,
            "path": spath,
            "display_path": src_disp[idx],
            "is_stdlib": src_is_std[idx],
            "ast_nodes": 0,
            "declarations": 0,
            "functions_defined": 0,
            "generic_templates": 0,
            "generic_instantiations": 0,
            "emitted_functions": 0,
            "wasm_bytes": 0,
        })

    # Attribute emitted_functions count to file_stats (match by resolved or raw path)
    src_path_to_idx = {}
    for idx, spath in enumerate(sources):
        src_path_to_idx[spath] = idx
        try:
            src_path_to_idx[str(Path(spath).resolve())] = idx
        except OSError:
            pass
    for esrc, cnt in emitted_by_source.items():
        sidx = src_path_to_idx.get(esrc)
        if sidx is None and esrc:
            try:
                sidx = src_path_to_idx.get(str(Path(esrc).resolve()))
            except OSError:
                sidx = None
        if sidx is not None:
            file_stats[sidx]["emitted_functions"] += cnt

    # Single linear pass over nodes for file node counts, declarations, root structs,
    # unexpanded const nodes, and expanded const_for blocks
    root_structs = []
    unexpanded_const_if = 0
    unexpanded_const_for = 0
    unexpanded_const_assert = 0
    expanded_const_for_roots = []
    function_nodes = []
    capture_closures = 0

    for n in nodes:
        nid = n["id"]
        kind = n["kind"]
        flags = n["flags"]
        tok_id = n["token"]
        src_idx = -1
        line = 0
        if 0 <= tok_id < tlen:
            tok = tokens[tok_id]
            src_idx = tok["source"]
            line = tok["line"]
            if 0 <= src_idx < slen:
                file_stats[src_idx]["ast_nodes"] += 1

        if kind == N_FUNCTION:
            function_nodes.append(nid)
            if 0 <= src_idx < slen:
                oid = n["origin"]
                if oid >= 0:
                    orig_node = nodes[oid] if oid < nlen else None
                    if orig_node is not None and ((orig_node["flags"] & F_GENERIC) or orig_node["third"] >= 0):
                        file_stats[src_idx]["generic_instantiations"] += 1
                else:
                    file_stats[src_idx]["declarations"] += 1
                    file_stats[src_idx]["functions_defined"] += 1
                    if (flags & F_GENERIC) or n["third"] >= 0:
                        file_stats[src_idx]["generic_templates"] += 1
        elif kind == N_FUNCTION_VALUE:
            if flags & F_CAPTURE:
                capture_closures += 1
        elif kind in (N_STRUCT, N_ENUM, N_ALIAS, N_EXTERN):
            if 0 <= src_idx < slen and n["origin"] < 0:
                file_stats[src_idx]["declarations"] += 1
            if kind == N_STRUCT and (flags & F_ROOT) and n["origin"] < 0:
                root_structs.append({
                    "node_id": nid,
                    "name": _decl_name(nodes, tokens, symbols, nid),
                    "source": src_disp[src_idx] if 0 <= src_idx < slen else "<unknown>",
                    "line": line,
                })
        elif kind == N_VARIABLE:
            sid = n["symbol"]
            if 0 <= sid < symlen and (symbols[sid]["flags"] & S_GLOBAL) and 0 <= src_idx < slen and n["origin"] < 0:
                file_stats[src_idx]["declarations"] += 1
        elif kind == N_CONST_IF:
            unexpanded_const_if += 1
        elif kind == N_CONST_FOR:
            unexpanded_const_for += 1
        elif kind == N_CONST_ASSERT:
            unexpanded_const_assert += 1
        elif kind == N_BLOCK and 0 <= tok_id < tlen - 1:
            if tokens[tok_id]["kind"] == T_CONST and tokens[tok_id + 1]["kind"] == T_FOR and (flags & F_CHECKED):
                expanded_const_for_roots.append((nid, src_idx, line))

    # Count source-level const if / const for / const assert token sites
    const_if_sites = set()
    const_for_sites = set()
    const_assert_sites = set()
    for i in range(tlen - 1):
        if tokens[i]["kind"] == T_CONST:
            nxt = tokens[i + 1]
            key = (tokens[i]["source"], tokens[i]["line"], tokens[i]["column"])
            if nxt["kind"] == T_IF:
                const_if_sites.add(key)
            elif nxt["kind"] == T_FOR:
                const_for_sites.add(key)
            elif nxt["kind"] == T_IDENT and nxt["text"] == "assert":
                const_assert_sites.add(key)

    # Compute expanded const_for AST node pressure matching goosew's check_clone budget
    # (including intermediate nested const-for clones charged during outer iterations).
    tmpl_block_by_tok = {}
    for n in nodes:
        if n["kind"] == N_BLOCK and (n["flags"] & F_CHECKED) == 0 and n["token"] >= 0:
            if n["token"] not in tmpl_block_by_tok:
                tmpl_block_by_tok[n["token"]] = n["id"]
    tmpl_size_cache = {}
    site_totals = {}
    expanded_const_for_nodes = 0
    for root_id, src_idx, line in expanded_const_for_roots:
        first_child = nodes[root_id]["first"]
        iters = 0
        cur = first_child
        while 0 <= cur < nlen:
            iters += 1
            cur = nodes[cur]["next"]
        if iters == 0:
            continue
        body_tok = nodes[first_child]["token"]
        tmpl_id = tmpl_block_by_tok.get(body_tok, -1)
        if tmpl_id >= 0:
            if tmpl_id not in tmpl_size_cache:
                tmpl_size_cache[tmpl_id] = _clone_subtree_size(nodes, tmpl_id)
            charged = iters * tmpl_size_cache[tmpl_id]
        else:
            charged = 0
            cur = first_child
            while 0 <= cur < nlen:
                charged += _clone_subtree_size(nodes, cur)
                cur = nodes[cur]["next"]
        expanded_const_for_nodes += charged
        disp_src = src_disp[src_idx] if 0 <= src_idx < slen else "<unknown>"
        skey = (disp_src, line)
        rec = site_totals.get(skey)
        if rec is None:
            rec = {
                "node_id": root_id,
                "source": disp_src,
                "line": line,
                "expanded_nodes": 0,
                "expansions": 0,
                "iterations": 0,
            }
            site_totals[skey] = rec
        rec["expanded_nodes"] += charged
        rec["expansions"] += 1
        rec["iterations"] += iters
    const_for_expansions = sorted(site_totals.values(), key=lambda x: (-x["expanded_nodes"], x["source"], x["line"]))

    # Precompute type lifetime properties
    ty_is_ref, ty_holds_ref, ty_has_root, ty_has_gs = _type_lifetime_properties(types, nodes)

    # Count global variables holding references or root structs
    global_ref_or_holder_vars = 0
    for sym in symbols:
        if sym["flags"] & S_GLOBAL:
            tid = sym["type_id"]
            if 0 <= tid < len(types) and (ty_is_ref[tid] or ty_holds_ref[tid] or ty_has_root[tid] or ty_has_gs[tid]):
                global_ref_or_holder_vars += 1

    # Analyze every function declaration and specialization
    fn_records = []
    fn_by_node = {}
    sym_to_fn_node = {}
    generic_origins = {}  # origin_node_id -> dict
    checkfree_functions = []
    checked_checkfree_functions = []
    total_defers = 0
    total_yields = 0

    for nid in function_nodes:
        n = nodes[nid]
        flags = n["flags"]
        sid = n["symbol"]
        if sid >= 0:
            sym_to_fn_node[sid] = nid
        name = _decl_name(nodes, tokens, symbols, nid)
        tok_id = n["token"]
        src_idx = tokens[tok_id]["source"] if 0 <= tok_id < tlen else -1
        line = tokens[tok_id]["line"] if 0 <= tok_id < tlen else 0
        disp_src = src_disp[src_idx] if 0 <= src_idx < slen else "<unknown>"
        is_std = src_is_std[src_idx] if 0 <= src_idx < slen else False

        is_generic_tmpl = bool(flags & F_GENERIC) or (n["origin"] < 0 and n["third"] >= 0)
        is_checked = bool(flags & F_CHECKED)
        is_reachable = bool(flags & F_REACHABLE)
        is_checkfree = bool(flags & F_CHECKFREE)
        is_inline = bool(flags & F_INLINE)
        is_recursive = bool(flags & F_RECURSIVE)
        is_export = bool(flags & F_EXPORT)
        is_thread = bool(flags & F_THREAD)
        is_coro = bool(flags & (F_CORO | F_CORO_RESUME_FN))
        origin_id = n["origin"]
        is_generic_inst = False
        if 0 <= origin_id < nlen:
            on = nodes[origin_id]
            is_generic_inst = bool(on["flags"] & F_GENERIC) or on["third"] >= 0

        ast_nodes, called_syms, defers, yields = _walk_subtree_count_and_calls(nodes, nid, stop_at_nested_fn=True)
        total_defers += defers
        total_yields += yields

        # Count reference / holder / root-struct parameters and return refs
        param_count = 0
        ref_params = 0
        holder_params = 0
        root_struct_params = 0
        growshrink_params = 0
        pat = n["first"]
        while 0 <= pat < nlen:
            param_count += 1
            ptid = nodes[pat]["type_id"]
            if 0 <= ptid < len(types):
                if ty_is_ref[ptid]:
                    ref_params += 1
                elif ty_holds_ref[ptid]:
                    holder_params += 1
                if ty_has_root[ptid]:
                    root_struct_params += 1
                if ty_has_gs[ptid]:
                    growshrink_params += 1
            pat = nodes[pat]["next"]

        returns_ref = False
        fn_ty = n["type_id"]
        if 0 <= fn_ty < len(types) and types[fn_ty]["kind"] == TY_FN:
            ret_tid = types[fn_ty]["element"]
            if 0 <= ret_tid < len(types):
                returns_ref = ty_is_ref[ret_tid] or ty_holds_ref[ret_tid]

        # Match Wasm size if emitted (when stats.json gave exact classic node IDs)
        is_emitted = nid in emitted_by_id
        exp_wsig = _expected_wasm_sig(types, nodes, fn_ty, pointer_bytes)
        wasm_bytes = None
        if is_emitted and name in wasm_name_entries and wasm_name_entries[name]:
            entries = wasm_name_entries[name]
            pick_idx = 0
            if exp_wsig is not None and len(entries) > 1:
                for ei, went in enumerate(entries):
                    if went.get("wasm_sig") == exp_wsig:
                        pick_idx = ei
                        break
            wasm_bytes = entries.pop(pick_idx)["wasm_bytes"]
            if 0 <= src_idx < slen:
                file_stats[src_idx]["wasm_bytes"] += wasm_bytes

        rec = {
            "node_id": nid,
            "name": name,
            "source": disp_src,
            "source_path": sources[src_idx] if 0 <= src_idx < slen else "",
            "is_stdlib": is_std,
            "line": line,
            "ast_nodes": ast_nodes,
            "wasm_bytes": wasm_bytes,
            "is_emitted": is_emitted,
            "is_checked": is_checked,
            "is_reachable": is_reachable,
            "is_generic_template": is_generic_tmpl,
            "is_generic_instantiation": is_generic_inst,
            "origin_node_id": origin_id,
            "is_checkfree": is_checkfree,
            "is_inline": is_inline,
            "is_recursive": is_recursive,
            "is_export": is_export,
            "is_thread": is_thread,
            "is_coro": is_coro,
            "param_count": param_count,
            "ref_params": ref_params,
            "holder_params": holder_params,
            "root_struct_params": root_struct_params,
            "growshrink_params": growshrink_params,
            "returns_ref": returns_ref,
            "defer_count": defers,
            "call_count": len(called_syms),
            "_called_syms": called_syms,
            "_expected_wasm_sig": exp_wsig,
        }
        fn_by_node[nid] = rec
        fn_records.append(rec)

        if is_checkfree and not is_generic_tmpl:
            cf_entry = {"node_id": nid, "name": name, "source": disp_src, "line": line, "is_checked": is_checked}
            checkfree_functions.append(cf_entry)
            if is_checked:
                checked_checkfree_functions.append(cf_entry)

    # Recover Wasm function sizes & emitted counts when stats.json omits function_names
    # (classic whole-build cache hits) or when running gosling. Disambiguate overloads
    # strictly by unique Wasm signature; leave ambiguous same-name/same-signature overloads
    # explicitly unattributed rather than guessing a body for the wrong overload/file.
    has_stats_fn_names = bool(stats_data.get("function_names"))
    unattributed_wasm_functions = []
    if wasm_info and (not has_stats_fn_names or stats_data.get("implementation") != "goose"):
        cand_by_name = {}
        for rec in fn_records:
            if rec["is_checked"] and not rec["is_generic_template"] and rec["wasm_bytes"] is None:
                cand_by_name.setdefault(rec["name"], []).append(rec)
        # Prefer reachable candidates when any exist for a name (unreachable fns are not emitted)
        for nm, lst in list(cand_by_name.items()):
            reach = [r for r in lst if r["is_reachable"]]
            if reach:
                cand_by_name[nm] = reach

        def assign_wasm(rec, sz):
            rec["wasm_bytes"] = sz
            rec["is_emitted"] = True
            sidx = src_path_to_idx.get(rec["source_path"])
            if sidx is not None:
                file_stats[sidx]["wasm_bytes"] += sz
                if not has_stats_fn_names:
                    file_stats[sidx]["emitted_functions"] += 1

        for nm, w_entries in wasm_name_entries.items():
            if not w_entries:
                continue
            ir_cands = cand_by_name.get(nm, [])
            if not ir_cands:
                continue
            if len(ir_cands) == 1 and len(w_entries) == 1:
                assign_wasm(ir_cands[0], w_entries[0]["wasm_bytes"])
                continue
            # Multiple IR candidates or multiple Wasm bodies: disambiguate strictly via Wasm signature.
            ir_by_sig = {}
            unknown_sig_count = 0
            for r in ir_cands:
                esig = r.get("_expected_wasm_sig")
                if esig is None:
                    unknown_sig_count += 1
                else:
                    ir_by_sig.setdefault(esig, []).append(r)
            w_by_sig = {}
            for w in w_entries:
                w_by_sig.setdefault(w.get("wasm_sig"), []).append(w)
            for w in w_entries:
                wsig = w.get("wasm_sig")
                if (
                    wsig is not None
                    and unknown_sig_count == 0
                    and len(ir_by_sig.get(wsig, ())) == 1
                    and len(w_by_sig.get(wsig, ())) == 1
                ):
                    assign_wasm(ir_by_sig[wsig][0], w["wasm_bytes"])
                else:
                    unattributed_wasm_functions.append({
                        "wasm_index": w["wasm_index"],
                        "name": nm,
                        "wasm_bytes": w["wasm_bytes"],
                        "wasm_sig": [list(wsig[0]), list(wsig[1])] if wsig is not None else None,
                        "candidate_count": len(ir_cands),
                        "reason": "ambiguous_overload",
                    })

    # Build generic monomorphization fan-out groups (exclude non-generic lazy stdlib clones)
    for rec in fn_records:
        oid = rec["origin_node_id"]
        if rec["is_generic_instantiation"] and oid in fn_by_node:
            orig = fn_by_node[oid]
            grp = generic_origins.get(oid)
            if grp is None:
                grp = {
                    "origin_node_id": oid,
                    "name": orig["name"],
                    "source": orig["source"],
                    "is_stdlib": orig["is_stdlib"],
                    "line": orig["line"],
                    "template_nodes": orig["ast_nodes"],
                    "instantiations": 0,
                    "total_instantiated_nodes": 0,
                    "emitted_instantiations": 0,
                    "wasm_bytes": 0,
                }
                generic_origins[oid] = grp
            grp["instantiations"] += 1
            grp["total_instantiated_nodes"] += rec["ast_nodes"]
            if rec["is_emitted"]:
                grp["emitted_instantiations"] += 1
            if rec["wasm_bytes"] is not None:
                grp["wasm_bytes"] += rec["wasm_bytes"]

    # Also count generic struct/enum instantiations by tracing declaration.origin back to the generic template
    type_decl_counts = {}
    for t in types:
        if t["kind"] in (TY_STRUCT, TY_ENUM) and 0 <= t["declaration"] < nlen:
            decl = t["declaration"]
            orig = nodes[decl]["origin"]
            if 0 <= orig < nlen and ((nodes[orig]["flags"] & F_GENERIC) or nodes[orig]["third"] >= 0):
                type_decl_counts[orig] = type_decl_counts.get(orig, 0) + 1
    generic_type_instantiations = []
    for decl, cnt in type_decl_counts.items():
        tok_id = nodes[decl]["token"]
        src_idx = tokens[tok_id]["source"] if 0 <= tok_id < tlen else -1
        line = tokens[tok_id]["line"] if 0 <= tok_id < tlen else 0
        generic_type_instantiations.append({
            "node_id": decl,
            "name": _decl_name(nodes, tokens, symbols, decl),
            "kind": "struct" if nodes[decl]["kind"] == N_STRUCT else "enum",
            "source": src_disp[src_idx] if 0 <= src_idx < slen else "<unknown>",
            "line": line,
            "instantiations": cnt,
        })
    generic_type_instantiations.sort(key=lambda x: (-x["instantiations"], x["name"]))

    # Build checked-function call graph & Tarjan SCCs for recursion/cycle detection
    call_adj = {}
    for rec in fn_records:
        if rec["is_checked"] and not rec["is_generic_template"]:
            u = rec["node_id"]
            nbrs = []
            seen_nbr = set()
            for csym in rec["_called_syms"]:
                v = sym_to_fn_node.get(csym, -1)
                if v >= 0 and v not in seen_nbr:
                    seen_nbr.add(v)
                    nbrs.append(v)
            call_adj[u] = nbrs

    sccs = _tarjan_sccs(call_adj)
    mutual_sccs = []
    self_recursive_nodes = set()
    cycle_nodes = set()
    for comp in sccs:
        if len(comp) >= 2:
            cycle_nodes.update(comp)
            mutual_sccs.append(sorted(fn_by_node[u]["name"] for u in comp))
        elif len(comp) == 1:
            u = comp[0]
            if u in call_adj.get(u, ()):
                self_recursive_nodes.add(u)
                cycle_nodes.add(u)

    # Lifetime complexity scoring for checked functions
    checked_fns = []
    total_ref_params = 0
    ref_returning_fns = 0
    recursive_fn_count = 0

    for rec in fn_records:
        rec.pop("_called_syms", None)
        rec.pop("_expected_wasm_sig", None)
        if not rec["is_checked"] or rec["is_generic_template"]:
            continue
        in_cycle = rec["node_id"] in cycle_nodes or rec["is_recursive"]
        rec["in_recursive_cycle"] = in_cycle
        total_ref_params += rec["ref_params"]
        if rec["returns_ref"]:
            ref_returning_fns += 1
        if in_cycle:
            recursive_fn_count += 1
        # Transparent complexity score reflecting lifetime-checker work drivers:
        # reference/holder parameters, root-struct params, returning references,
        # recursive cycles, checkfree annotation, and AST size.
        score = (
            rec["ref_params"] * 4
            + rec["holder_params"] * 3
            + rec["root_struct_params"] * 6
            + rec["growshrink_params"] * 2
            + (8 if rec["returns_ref"] else 0)
            + (10 if in_cycle else 0)
            + (6 if rec["is_checkfree"] else 0)
            + min(rec["ast_nodes"] // 25, 40)
        )
        rec["lifetime_complexity_score"] = score
        checked_fns.append(rec)

    top_files = sorted(file_stats, key=lambda x: (-x["ast_nodes"], -x["emitted_functions"], x["display_path"]))[:top_n]
    top_functions_by_nodes = sorted(checked_fns, key=lambda x: (-x["ast_nodes"], x["name"], x["node_id"]))[:top_n]
    top_functions_by_wasm = sorted(
        [f for f in checked_fns if f["wasm_bytes"] is not None],
        key=lambda x: (-x["wasm_bytes"], x["name"], x["node_id"]),
    )[:top_n]
    generic_fanout = sorted(
        generic_origins.values(),
        key=lambda x: (-x["total_instantiated_nodes"], -x["instantiations"], x["name"]),
    )
    top_lifetime_functions = sorted(
        checked_fns,
        key=lambda x: (-x["lifetime_complexity_score"], -x["ref_params"], -x["ast_nodes"], x["name"]),
    )[:top_n]

    expansion_pressure_pct = round(100.0 * expanded_const_for_nodes / expansion_limit, 3) if expansion_limit > 0 else 0.0

    return {
        "totals": {
            "source_files": slen,
            "user_source_files": sum(1 for x in src_is_std if not x),
            "stdlib_source_files": sum(1 for x in src_is_std if x),
            "tokens": tlen,
            "ast_nodes": nlen,
            "types": len(types),
            "symbols": symlen,
            "checked_functions": len(checked_fns),
            "generic_templates": sum(1 for r in fn_records if r["is_generic_template"]),
            "generic_instantiations": sum(1 for r in fn_records if r["is_generic_instantiation"]),
            "total_generic_instantiated_nodes": sum(g["total_instantiated_nodes"] for g in generic_fanout),
        },
        "top_files": top_files,
        "top_functions": top_functions_by_nodes,
        "top_wasm_functions": top_functions_by_wasm,
        "unattributed_wasm_functions": unattributed_wasm_functions,
        "generics": {
            "template_count": sum(1 for r in fn_records if r["is_generic_template"]),
            "instantiated_origin_count": len(generic_fanout),
            "total_instantiations": sum(g["instantiations"] for g in generic_fanout),
            "total_instantiated_nodes": sum(g["total_instantiated_nodes"] for g in generic_fanout),
            "top_origins": generic_fanout[:top_n],
            "generic_types": generic_type_instantiations[:top_n],
        },
        "const_expansion": {
            "const_if_sites": len(const_if_sites),
            "const_for_sites": len(const_for_sites),
            "const_assert_sites": len(const_assert_sites),
            "unexpanded_const_if_nodes": unexpanded_const_if,
            "unexpanded_const_for_nodes": unexpanded_const_for,
            "unexpanded_const_assert_nodes": unexpanded_const_assert,
            "expanded_const_for_sites": len(const_for_expansions),
            "expanded_const_for_nodes": expanded_const_for_nodes,
            "expansion_limit": expansion_limit,
            "expansion_pressure_pct": expansion_pressure_pct,
            "top_const_for_sites": const_for_expansions[:top_n],
        },
        "lifetime_complexity": {
            "has_checked_checkfree": len(checked_checkfree_functions) > 0,
            "checkfree_functions": checkfree_functions,
            "checked_checkfree_functions": checked_checkfree_functions,
            "root_struct_count": len(root_structs),
            "root_structs": root_structs[:top_n],
            "recursive_function_count": recursive_fn_count,
            "self_recursive_count": len(self_recursive_nodes),
            "mutual_recursion_sccs": mutual_sccs[:top_n],
            "total_ref_params": total_ref_params,
            "ref_returning_functions": ref_returning_fns,
            "global_ref_or_holder_vars": global_ref_or_holder_vars,
            "capture_closures": capture_closures,
            "defer_count": total_defers,
            "yield_count": total_yields,
            "top_functions": [
                {
                    "name": f["name"],
                    "source": f["source"],
                    "line": f["line"],
                    "score": f["lifetime_complexity_score"],
                    "ref_params": f["ref_params"],
                    "holder_params": f["holder_params"],
                    "root_struct_params": f["root_struct_params"],
                    "returns_ref": f["returns_ref"],
                    "in_recursive_cycle": f["in_recursive_cycle"],
                    "is_checkfree": f["is_checkfree"],
                    "ast_nodes": f["ast_nodes"],
                }
                for f in top_lifetime_functions
            ],
        },
    }


# ---------------------------------------------------------------------------
# Structural IR fingerprint summary & diffing (for cache invalidation reasons)
# ---------------------------------------------------------------------------


# Node kinds whose `integer` field is a semantic value/operator/array-kind (not a position-dependent token/node ID).
# Verified against parse_rebase_node in src/frontend/parser.goose.
_SEMANTIC_INT_NODE_KINDS = frozenset((
    N_FIELD,       # 6: bitfield/pad width
    12,            # N_INTEGER
    13,            # N_FLOAT
    15,            # N_BOOL
    18,            # N_UNARY operator
    19,            # N_BINARY operator
    36,            # N_ASSIGN operator
    N_TYPE_ARRAY,  # 39: array kind (A_FIXED/A_VAR/A_LIMITED/A_GROW/A_GROWSHRINK/A_SLICE)
    N_TYPE_PARAM,  # 42: extent vs type generic param
    45,            # N_CAST
    N_RANGE,       # 46: range operator
    N_CONST_FOR,   # 53: reflection source kind
    N_CONST_IF,    # 60: fragment context
))
_SEMANTIC_NODE_FLAG_MASK = (
    F_VAR | F_CONST | F_REFERENCE | F_UNSIGNED | F_INCLUSIVE
    | F_REUSABLE | F_REUSABLE_SLICES | F_FROM_END | F_TO_END
)


def _subtree_structural_digest(nodes, tokens, root_id):
    """Deterministic position-independent structural hash and node count of an AST subtree."""
    nlen = len(nodes)
    tlen = len(tokens)
    if root_id < 0 or root_id >= nlen:
        return "", 0
    hasher = hashlib.sha256()
    seen = {root_id}
    stack = [root_id]
    count = 0
    while stack:
        cid = stack.pop()
        cn = nodes[cid]
        count += 1
        kind = cn["kind"]
        ctok = cn["token"]
        ctext = tokens[ctok]["text"] if 0 <= ctok < tlen else ""
        sflags = cn["flags"] & _SEMANTIC_NODE_FLAG_MASK
        if kind in _SEMANTIC_INT_NODE_KINDS:
            hasher.update(f"{kind}:{ctext}:{cn['integer']}:{sflags};".encode("utf-8"))
        else:
            hasher.update(f"{kind}:{ctext}:{sflags};".encode("utf-8"))
        for field in ("third", "right", "left", "first"):
            sub = cn[field]
            if 0 <= sub < nlen and sub not in seen:
                seen.add(sub)
                stack.append(sub)
        if cid != root_id:
            nxt = cn["next"]
            if 0 <= nxt < nlen and nxt not in seen:
                seen.add(nxt)
                stack.append(nxt)
    return hasher.hexdigest(), count


def extract_ir_structural_summary(ir_data, *, project_root, stdlib_dir):
    """Extract compact structural signatures from IR for accurate before/after diffing."""
    sources = ir_data.get("sources", [])
    tokens = ir_data.get("tokens", [])
    nodes = ir_data.get("nodes", [])
    types = ir_data.get("types", [])
    symbols = ir_data.get("symbols", [])

    nlen = len(nodes)
    tlen = len(tokens)
    slen = len(sources)

    src_disp = [_display_path(s, project_root, stdlib_dir) for s in sources]
    src_std = [_is_stdlib_path(s, stdlib_dir) for s in sources]

    # Per-file token stream digest (excludes comments & whitespace because tokens omit them)
    file_tok_hashers = [hashlib.sha256() for _ in range(slen)]
    for tok in tokens:
        sidx = tok["source"]
        if 0 <= sidx < slen:
            file_tok_hashers[sidx].update(f"{tok['kind']}:{tok['text']}\0".encode("utf-8"))
    file_token_digests = {
        src_disp[i]: file_tok_hashers[i].hexdigest()
        for i in range(slen)
        if not src_std[i]
    }

    # Global variables (track type/flags separately from initializer expression digest)
    globals_map = {}
    for sym in symbols:
        if sym["flags"] & S_GLOBAL:
            nid = sym["node"]
            if 0 <= nid < nlen and nodes[nid]["kind"] == N_VARIABLE and nodes[nid]["origin"] < 0:
                tok_id = nodes[nid]["token"]
                sidx = tokens[tok_id]["source"] if 0 <= tok_id < tlen else -1
                if 0 <= sidx < slen and src_std[sidx]:
                    continue
                nm = _decl_name(nodes, tokens, symbols, nid)
                key = f"{src_disp[sidx]}::{nm}" if 0 <= sidx < slen else nm
                init_digest, _ = _subtree_structural_digest(nodes, tokens, nodes[nid]["right"])
                globals_map[key] = {
                    "name": nm,
                    "source": src_disp[sidx] if 0 <= sidx < slen else "<unknown>",
                    "type": _type_signature_str(types, nodes, tokens, symbols, sym["type_id"]),
                    "flags": sym["flags"],
                    "init_digest": init_digest,
                }

    # Struct / enum / alias declarations (including resolved target type & syntax for N_ALIAS)
    types_map = {}
    for n in nodes:
        kind = n["kind"]
        if kind not in (N_STRUCT, N_ENUM, N_ALIAS) or n["origin"] >= 0:
            continue
        tok_id = n["token"]
        sidx = tokens[tok_id]["source"] if 0 <= tok_id < tlen else -1
        if 0 <= sidx < slen and src_std[sidx]:
            continue
        nm = _decl_name(nodes, tokens, symbols, n["id"])
        key = f"{src_disp[sidx]}::{nm}" if 0 <= sidx < slen else nm
        members = []
        at = n["first"]
        while 0 <= at < nlen:
            mn = nodes[at]
            mname = _decl_name(nodes, tokens, symbols, at)
            mty = _type_signature_str(types, nodes, tokens, symbols, mn["type_id"])
            members.append(f"{mname}:{mty}:{mn['flags'] & (F_ROOT | F_REFERENCE)}")
            at = mn["next"]
        entry = {
            "name": nm,
            "source": src_disp[sidx] if 0 <= sidx < slen else "<unknown>",
            "kind": "struct" if kind == N_STRUCT else ("enum" if kind == N_ENUM else "alias"),
            "is_root": bool(n["flags"] & F_ROOT),
            "members": members,
        }
        if kind == N_ALIAS:
            sym_id = n["symbol"]
            target_tid = symbols[sym_id]["type_id"] if 0 <= sym_id < len(symbols) else -1
            if target_tid < 0 and 0 <= n["left"] < nlen:
                target_tid = nodes[n["left"]]["type_id"]
            entry["target"] = _type_signature_str(types, nodes, tokens, symbols, target_tid)
            target_syntax, _ = _subtree_structural_digest(nodes, tokens, n["left"])
            entry["target_syntax"] = target_syntax
        types_map[key] = entry

    # Top-level non-stdlib functions (disambiguating overloaded functions by signature)
    sig_flag_mask = F_EXPORT | F_EXTERN | F_RECURSIVE | F_GENERIC | F_THREAD | F_CHECKFREE | F_INLINE | F_CORO
    grouped_fns = {}
    for n in nodes:
        if n["kind"] != N_FUNCTION or n["origin"] >= 0:
            continue
        tok_id = n["token"]
        sidx = tokens[tok_id]["source"] if 0 <= tok_id < tlen else -1
        if 0 <= sidx < slen and src_std[sidx]:
            continue
        nm = _decl_name(nodes, tokens, symbols, n["id"])
        base_key = f"{src_disp[sidx]}::{nm}" if 0 <= sidx < slen else nm
        params = []
        param_types = []
        pat = n["first"]
        while 0 <= pat < nlen:
            pn = nodes[pat]
            pname = _decl_name(nodes, tokens, symbols, pat)
            pty = _type_signature_str(types, nodes, tokens, symbols, pn["type_id"])
            params.append(f"{pname}:{pty}")
            param_types.append(pty)
            pat = pn["next"]
        ret = "?"
        ft = n["type_id"]
        if 0 <= ft < len(types) and types[ft]["kind"] == TY_FN:
            ret = _type_signature_str(types, nodes, tokens, symbols, types[ft]["element"])
        sig_str = f"({','.join(params)})->{ret}#flags={n['flags'] & sig_flag_mask}"
        body_digest, body_nodes = _subtree_structural_digest(nodes, tokens, n["right"])
        is_checked = bool(n["flags"] & F_CHECKED)
        is_cf = bool(n["flags"] & F_CHECKFREE)
        grouped_fns.setdefault(base_key, []).append({
            "name": nm,
            "base_key": base_key,
            "source": src_disp[sidx] if 0 <= sidx < slen else "<unknown>",
            "param_types": ",".join(param_types),
            "signature": sig_str,
            "body_digest": body_digest,
            "body_nodes": body_nodes,
            "is_checked": is_checked,
            "is_checkfree": is_cf,
        })

    functions_map = {}
    checked_checkfree = []
    for base_key, items in grouped_fns.items():
        if len(items) == 1:
            rec = items[0]
            rec.pop("param_types", None)
            functions_map[base_key] = rec
            if rec["is_checked"] and rec["is_checkfree"]:
                checked_checkfree.append(base_key)
        else:
            seen_keys = {}
            for rec in items:
                ptypes = rec.pop("param_types", "")
                cand = f"{base_key}({ptypes})"
                idx = seen_keys.get(cand, 0)
                seen_keys[cand] = idx + 1
                fkey = cand if idx == 0 else f"{cand}#{idx + 1}"
                functions_map[fkey] = rec
                if rec["is_checked"] and rec["is_checkfree"]:
                    checked_checkfree.append(fkey)

    return {
        "structural_version": STRUCTURAL_VERSION,
        "file_token_digests": file_token_digests,
        "globals": globals_map,
        "types": types_map,
        "functions": functions_map,
        "checked_checkfree": sorted(checked_checkfree),
    }


def diff_ir_structural_summaries(before, after):
    """Compare two IR structural summaries to classify semantic impact of edits."""
    changed_token_files = []
    all_files = sorted(set(before["file_token_digests"]) | set(after["file_token_digests"]))
    for f in all_files:
        if before["file_token_digests"].get(f) != after["file_token_digests"].get(f):
            changed_token_files.append(f)

    changed_globals = []
    changed_global_initializers = []
    for k in sorted(set(before["globals"]) | set(after["globals"])):
        bg = before["globals"].get(k)
        ag = after["globals"].get(k)
        if bg is None or ag is None:
            changed_globals.append(k)
        elif bg.get("type") != ag.get("type") or bg.get("flags") != ag.get("flags"):
            changed_globals.append(k)
        elif bg.get("init_digest", "") != ag.get("init_digest", ""):
            changed_global_initializers.append(k)

    changed_types = []
    for k in sorted(set(before["types"]) | set(after["types"])):
        if before["types"].get(k) != after["types"].get(k):
            changed_types.append(k)

    # Group functions by base_key so overloaded functions are matched accurately by signature
    # while single-definition functions still report signature edits as signature_changed_functions.
    def group_by_base(fn_map):
        out = {}
        for k, rec in fn_map.items():
            bkey = rec.get("base_key") or k.split("(", 1)[0]
            out.setdefault(bkey, []).append((k, rec))
        return out

    bgroups = group_by_base(before["functions"])
    agroups = group_by_base(after["functions"])
    added_fns = []
    removed_fns = []
    sig_changed_fns = []
    body_only_fns = []

    for bkey in sorted(set(bgroups) | set(agroups)):
        blist = bgroups.get(bkey, [])
        alist = agroups.get(bkey, [])
        if len(blist) == 1 and len(alist) == 1:
            bk, bf = blist[0]
            ak, af = alist[0]
            if bf["signature"] != af["signature"]:
                sig_changed_fns.append(ak)
            elif bf["body_digest"] != af["body_digest"]:
                body_only_fns.append(ak)
            continue

        # Match overloads by exact signature first (handling duplicate signatures via queues).
        by_sig_b = {}
        for bk, bf in blist:
            by_sig_b.setdefault(bf["signature"], []).append((bk, bf))
        unmatched_a = []
        for ak, af in alist:
            q = by_sig_b.get(af["signature"])
            if q:
                _, bf = q.pop(0)
                if bf["body_digest"] != af["body_digest"]:
                    body_only_fns.append(ak)
            else:
                unmatched_a.append((ak, af))
        unmatched_b = [item for q in by_sig_b.values() for item in q]
        # Next match remaining overloads by their stable overload key (source::name(param_types))
        # so editing parameter names, return types, or flags across multiple overloads reports
        # signature changes rather than spurious removed/added functions.
        by_key_b = {}
        for bk, bf in unmatched_b:
            by_key_b.setdefault(bk, []).append((bk, bf))
        rem_a = []
        for ak, af in unmatched_a:
            q = by_key_b.get(ak)
            if q:
                q.pop(0)
                sig_changed_fns.append(ak)
            else:
                rem_a.append((ak, af))
        rem_b = [item for q in by_key_b.values() for item in q]
        if len(rem_b) == 1 and len(rem_a) == 1:
            sig_changed_fns.append(rem_a[0][0])
        else:
            for bk, _ in rem_b:
                removed_fns.append(bk)
            for ak, _ in rem_a:
                added_fns.append(ak)

    return {
        "tokens_identical_all_files": len(changed_token_files) == 0,
        "changed_token_files": changed_token_files,
        "changed_globals": changed_globals,
        "changed_global_initializers": changed_global_initializers,
        "changed_types": changed_types,
        "added_functions": sorted(added_fns),
        "removed_functions": sorted(removed_fns),
        "signature_changed_functions": sorted(sig_changed_fns),
        "body_only_changed_functions": sorted(body_only_fns),
        "before_checked_checkfree": before.get("checked_checkfree", []),
        "after_checked_checkfree": after.get("checked_checkfree", []),
    }


def explain_cache_transition(
    before_snap,
    after_snap,
    stats,
    *,
    disk_mismatches_before=None,
    ir_diff=None,
    dep_changes=None,
    has_checked_checkfree=False,
    checkfree_names=None,
    cold_for_entry=None,
    manifest_key_changed_override=None,
    new_manifest_keys_override=None,
):
    """Derive concrete human-readable and machine-readable cache invalidation reasons."""
    reasons = []
    impl = stats.get("implementation", "")
    cache_complete = bool(stats.get("cache_complete", False))
    cache_hit = bool(stats.get("cache_hit", False))
    life_cache_hit = bool(stats.get("life_cache_hit", False))
    isl_hits = int(stats.get("life_isl_hits", 0) or 0)
    isl_total = int(stats.get("life_isl_total", 0) or 0)

    before_mkeys = set(before_snap["manifests"].keys())
    after_mkeys = set(after_snap["manifests"].keys())
    new_mkeys = sorted(after_mkeys - before_mkeys) if new_manifest_keys_override is None else list(new_manifest_keys_override)
    is_cold = (not before_mkeys) if cold_for_entry is None else bool(cold_for_entry)
    manifest_key_changed = bool(before_mkeys and new_mkeys) if manifest_key_changed_override is None else bool(manifest_key_changed_override)

    before_lfps = set(before_snap["life_certs"].keys())
    after_lfps = set(after_snap["life_certs"].keys())
    new_lfps = sorted(after_lfps - before_lfps)

    before_ctxs = set(before_snap["islands"].keys())
    after_ctxs = set(after_snap["islands"].keys())
    new_ctxs = sorted(after_ctxs - before_ctxs)

    before_deltas = {k: v.get("bytes", 0) for k, v in before_snap["island_deltas"].items()}
    after_deltas = {k: v.get("bytes", 0) for k, v in after_snap["island_deltas"].items()}
    delta_appended = any(after_deltas.get(k, 0) > before_deltas.get(k, 0) for k in after_deltas)

    # Classify whether Goose source files vs non-source deps (.build / embed_file) changed.
    source_file_changed = False
    non_source_changed = False
    for mm in (disk_mismatches_before or []):
        if mm["kind"] in ("modified_file", "missing_file", "absent_probe_appeared"):
            p = mm.get("path", "")
            if p.endswith(".goose"):
                source_file_changed = True
            else:
                non_source_changed = True
    for ch in (dep_changes or []):
        if "source file" in ch or ch.endswith(".goose"):
            source_file_changed = True
        elif ".build" in ch or "embed_file" in ch:
            non_source_changed = True

    if not cache_complete:
        if impl == "gosling":
            reasons.append(
                "Compiler implementation 'gosling' does not populate --cache-dir (cache_complete=false); "
                "use --compiler classic for incremental build cache and lifetime-island profiling."
            )
        else:
            reasons.append("Build cache was not populated (cache_complete=false).")
    elif cache_hit:
        reasons.append(
            "Whole-build cache hit (m_<key>.manifest matched all tracked sources, .build/embed files, and absent probes)."
        )
    else:
        if is_cold:
            reasons.append("Cold build: cache directory had no prior manifest for this entry.")
        elif manifest_key_changed:
            reasons.append(
                "Manifest build key changed (compiler binary, opt level, target, entry path, stdlib, or build flags differed from prior cache entries)."
            )
        if disk_mismatches_before:
            for mm in disk_mismatches_before:
                kind = mm["kind"]
                path = mm["path"]
                detail = mm.get("detail", "")
                if kind == "modified_file":
                    tag = ".build file" if path.endswith(".build") else ("source file" if path.endswith(".goose") else "embedded/tracked file")
                    reasons.append(f"Manifest invalidated: {tag} modified: {path} ({detail}).")
                elif kind == "absent_probe_appeared":
                    reasons.append(f"Manifest invalidated: previously absent probed path now exists: {path}.")
                elif kind == "missing_file":
                    reasons.append(f"Manifest invalidated: tracked file removed: {path}.")
                elif kind == "missing_dir":
                    reasons.append(f"Manifest invalidated: tracked directory missing: {path}.")
                elif kind == "missing_blob":
                    reasons.append(f"Manifest invalidated: cached output blob missing ({path}).")
                elif kind in ("corrupt_blob", "unreadable_blob"):
                    reasons.append(f"Manifest invalidated: cached output blob corrupted ({path}: {detail}).")

        if dep_changes:
            for ch in dep_changes:
                reasons.append(f"Dependency graph change: {ch}.")

        # Lifetime certificate & island explanation
        if life_cache_hit:
            if non_source_changed and not source_file_changed:
                reasons.append(
                    "Lifetime certificate hit (l_<fp>.life reused): non-source dependencies (.build / embed_file) changed while the semantic Goose AST fingerprint stayed identical."
                )
            elif non_source_changed and source_file_changed and ir_diff and ir_diff["tokens_identical_all_files"]:
                reasons.append(
                    "Lifetime certificate hit (l_<fp>.life reused): non-source dependencies and comments/whitespace changed while Goose token streams and AST fingerprint stayed identical."
                )
            elif source_file_changed and ir_diff and ir_diff["tokens_identical_all_files"]:
                reasons.append(
                    "Lifetime certificate hit (l_<fp>.life reused): edit changed comments/whitespace only; token streams and AST fingerprint stayed identical."
                )
            else:
                reasons.append(
                    "Lifetime certificate hit (l_<fp>.life reused): semantic lifetime AST fingerprint matched despite file-hash miss."
                )
        elif before_lfps and new_lfps:
            reasons.append("Lifetime certificate missed: new l_<fp>.life generated because semantic lifetime fingerprint changed.")

        if ir_diff:
            if ir_diff["changed_globals"]:
                reasons.append(
                    f"Global variable declaration/type change ({', '.join(ir_diff['changed_globals'][:5])}): alters lifetime island global context (ctx_hex) and invalidates cached islands."
                )
            if ir_diff.get("changed_global_initializers"):
                g_names = ", ".join(ir_diff["changed_global_initializers"][:5])
                if life_cache_hit:
                    reasons.append(
                        f"Global initializer change ({g_names}): inert initializer edit; semantic lifetime certificate l_<fp>.life was still reused."
                    )
                else:
                    reasons.append(
                        f"Global initializer change ({g_names}): modifies global initialization AST (invalidated lifetime certificate l_<fp>.life without changing global type layout in ctx_hex)."
                    )
            if ir_diff["changed_types"]:
                reasons.append(
                    f"Type/struct/enum/alias change ({', '.join(ir_diff['changed_types'][:5])}): alters type definitions/digests, invalidating lifetime islands referencing those types."
                )
            if ir_diff["signature_changed_functions"]:
                reasons.append(
                    f"Function signature/flag change ({', '.join(ir_diff['signature_changed_functions'][:5])}): invalidates edited functions and transitive callers."
                )
            if (
                ir_diff["body_only_changed_functions"]
                and not ir_diff["changed_globals"]
                and not ir_diff["changed_types"]
                and not ir_diff["signature_changed_functions"]
            ):
                reasons.append(
                    f"Body-only function edit ({', '.join(ir_diff['body_only_changed_functions'][:5])}): preserves lifetime island global context (ctx_hex); unrelated islands can reuse cached summaries."
                )
            if ir_diff["added_functions"] or ir_diff["removed_functions"]:
                parts = []
                if ir_diff["added_functions"]:
                    parts.append(f"added {', '.join(ir_diff['added_functions'][:3])}")
                if ir_diff["removed_functions"]:
                    parts.append(f"removed {', '.join(ir_diff['removed_functions'][:3])}")
                reasons.append(f"Top-level function set changed ({'; '.join(parts)}).")

        if new_ctxs and before_ctxs:
            reasons.append(
                "Lifetime island context hash changed (new is_<ctx>.isl created): global context invalidation."
            )
        elif isl_total > 0:
            ratio = round(100.0 * isl_hits / isl_total, 1)
            extra = " (delta appended to is_<ctx>.isld)" if delta_appended else ""
            reasons.append(
                f"Lifetime island cache: {isl_hits}/{isl_total} islands hit ({ratio}%){extra}."
            )
        elif before_ctxs and not life_cache_hit:
            reasons.append("No class-keyed lifetime islands queried on this rebuild (all functions handled by modular fast-path or inert).")

    if has_checked_checkfree:
        names = ", ".join((checkfree_names or [])[:5])
        suffix = f" ({names})" if names else ""
        reasons.append(
            f"Program has checked F_CHECKFREE function(s){suffix}: disables checker_lifetimes.goose's O(edited-fn) watch/daemon fast-path (ws_life_try_fast); disk cache still falls back to per-island summaries."
        )

    island_hit_ratio = round(isl_hits / isl_total, 4) if isl_total > 0 else None
    return {
        "cache_complete": cache_complete,
        "cache_hit": cache_hit,
        "life_cache_hit": life_cache_hit,
        "life_isl_hits": isl_hits,
        "life_isl_total": isl_total,
        "life_isl_hit_ratio": island_hit_ratio,
        "manifest_key_changed": manifest_key_changed,
        "new_manifests": new_mkeys,
        "new_life_certs": new_lfps,
        "island_ctx_changed": bool(before_ctxs and new_ctxs),
        "island_delta_appended": delta_appended,
        "disk_mismatches_before": disk_mismatches_before or [],
        "has_checked_checkfree": has_checked_checkfree,
        "reasons": reasons,
    }


def _diff_deps(before_deps, after_deps, project_root, stdlib_dir):
    """Compare deps.json entries to flag .build / embed_file / added / removed deps."""
    def norm(deps):
        out = {}
        for d in deps:
            if d.get("kind") == "build":
                p = d.get("path", "")
                if p:
                    out[f"build:{_display_path(p, project_root, stdlib_dir)}"] = (d.get("exists"), d.get("text", ""))
                continue
            p = d.get("path", "")
            if not p or _is_stdlib_path(p, stdlib_dir):
                continue
            disp = _display_path(p, project_root, stdlib_dir)
            out[disp] = hashlib.sha256(d.get("text", "").encode("utf-8")).hexdigest()
        return out

    b = norm(before_deps)
    a = norm(after_deps)
    changes = []
    for k in sorted(set(b) | set(a)):
        if k not in b:
            changes.append(f"added dependency {k}")
        elif k not in a:
            changes.append(f"removed dependency {k}")
        elif b[k] != a[k]:
            if k.endswith(".build") or k.startswith("build:"):
                changes.append(f".build file changed ({k})")
            elif not k.endswith(".goose"):
                changes.append(f"embed_file changed ({k})")
            else:
                changes.append(f"source file changed ({k})")
    return changes


# ---------------------------------------------------------------------------
# Compare-edit & Check-warm orchestration (isolated in scratch temp dirs)
# ---------------------------------------------------------------------------


def _discover_overlay_deps(
    goosew_bin,
    entry_path,
    orig_to_edited,
    before_deps,
    *,
    stdlib,
    expansion_limit,
    stdlib_dir,
):
    """Discover all real project dependencies of an edited version using a temporary symlink overlay.

    Delegates import and embed_file/embed_shader resolution directly to `goosew --check --wasm-deps`
    so relative imports (`import .a;`), multi-import lines, local packages, and constant-path
    `embed_file(CONST)` / `embed_shader(CONST)` are resolved identically to the compiler.
    """
    entry_res = entry_path.resolve()
    edits_norm = {Path(k).resolve(): Path(v).resolve() for k, v in orig_to_edited.items()}

    anchor_paths = {entry_res} | set(edits_norm.keys())
    for d in before_deps:
        p = d.get("path", "")
        if p:
            rp = Path(p).resolve()
            if not _is_stdlib_path(str(rp), stdlib_dir) and rp.is_file():
                anchor_paths.add(rp)

    base_dir = Path(os.path.commonpath([str(p.parent) for p in anchor_paths])).resolve()
    sys_roots = {Path("/"), Path("/tmp"), Path(tempfile.gettempdir()).resolve()}

    expand_dirs = {base_dir}
    for p in ({entry_res} | set(edits_norm.keys())):
        cur = p.parent
        while True:
            expand_dirs.add(cur)
            if cur == base_dir or cur == cur.parent:
                break
            cur = cur.parent

    # Ancestor directories needed when base_dir is a shared system directory like /tmp
    needed_children = {}
    for p in anchor_paths:
        cur = p
        while cur != base_dir and cur != cur.parent:
            needed_children.setdefault(cur.parent, set()).add(cur)
            cur = cur.parent

    with tempfile.TemporaryDirectory(prefix="goose-profile-overlay-") as otd:
        overlay_tmp = Path(otd).resolve()
        overlay_root = overlay_tmp / "proj"
        overlay_root.mkdir()

        for d in sorted(expand_dirs, key=lambda x: len(x.parts)):
            rel_d = d.relative_to(base_dir)
            ov_d = overlay_root / rel_d
            ov_d.mkdir(parents=True, exist_ok=True)
            restricted = d in sys_roots
            allowed_here = needed_children.get(d, set())
            if d.is_dir():
                for child in d.iterdir():
                    child_res = child.resolve()
                    if child_res == overlay_tmp or child_res == overlay_root:
                        continue
                    if restricted and child_res not in allowed_here and child_res not in expand_dirs and child_res not in edits_norm:
                        continue
                    dst = ov_d / child.name
                    if child_res in edits_norm:
                        shutil.copy2(edits_norm[child_res], dst)
                    elif child.is_dir() and child_res in expand_dirs:
                        dst.mkdir(exist_ok=True)
                    else:
                        try:
                            os.symlink(child, dst)
                        except FileExistsError:
                            pass
            # Also materialize edited targets that do not yet exist in the real tree (e.g. new .build)
            for orig_p, edited_p in edits_norm.items():
                if orig_p.parent == d:
                    dst = ov_d / orig_p.name
                    if not dst.exists() and not dst.is_symlink():
                        shutil.copy2(edited_p, dst)

        overlay_entry = overlay_root / entry_res.relative_to(base_dir)
        overlay_deps = run_goosew_deps(
            goosew_bin, overlay_entry, overlay_tmp / "overlay_deps.json",
            stdlib=stdlib, expansion_limit=expansion_limit,
        )

        discovered_real_files = set()
        consumed_targets = set()
        for d in overlay_deps:
            p_str = d.get("path", "")
            if not p_str:
                continue
            p_obj = Path(p_str)
            try:
                rel = p_obj.relative_to(overlay_root)
                mapped_real = (base_dir / rel).resolve()
            except ValueError:
                mapped_real = p_obj.resolve()

            if mapped_real in edits_norm:
                consumed_targets.add(mapped_real)
                continue
            real_resolved = p_obj.resolve()
            if real_resolved.is_file() and not _is_stdlib_path(str(real_resolved), stdlib_dir):
                try:
                    real_resolved.relative_to(overlay_root)
                except ValueError:
                    discovered_real_files.add(real_resolved)
                    if real_resolved.suffix == ".goose":
                        bf = real_resolved.with_suffix(".build")
                        if bf.is_file():
                            discovered_real_files.add(bf.resolve())
        return discovered_real_files, consumed_targets


def _stage_project_copy(entry_path, deps, extra_paths, scratch_proj, stdlib_dir, *, extra_stage_files=()):
    """Copy tracked non-stdlib project files into scratch_proj preserving relative layout."""
    tracked = {entry_path.resolve()}
    for d in deps:
        p = d.get("path", "")
        if not p:
            continue
        rp = Path(p).resolve()
        if _is_stdlib_path(str(rp), stdlib_dir):
            continue
        if rp.is_file():
            tracked.add(rp)
    for sf in extra_stage_files:
        rp = Path(sf).resolve()
        if rp.is_file() and not _is_stdlib_path(str(rp), stdlib_dir):
            tracked.add(rp)
    # Also include existing companion .build files for tracked .goose files
    for p in list(tracked):
        if p.suffix == ".goose":
            bf = p.with_suffix(".build")
            if bf.is_file():
                tracked.add(bf.resolve())
    for ep in extra_paths:
        if ep.is_file():
            tracked.add(ep.resolve())

    parents = [str(p.parent) for p in tracked] + [str(ep.parent) for ep in extra_paths]
    common_root = Path(os.path.commonpath(parents))

    for src in tracked:
        rel = src.relative_to(common_root)
        dst = scratch_proj / rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)

    return common_root, scratch_proj / entry_path.resolve().relative_to(common_root)


def run_check_warm(goosew_bin, entry_path, deps, *, opt, compiler, check_only, stdlib, expansion_limit, stdlib_dir):
    """Run cold + warm no-op builds in an isolated scratch cache dir."""
    with tempfile.TemporaryDirectory(prefix="goose-profile-warm-") as td:
        tmp = Path(td)
        cache_dir = tmp / "cache"
        cache_dir.mkdir()
        out_wasm = tmp / "out.wasm"

        snap0 = snapshot_cache_dir(cache_dir)
        cold_stats, cold_wall, _ = run_goosew_compile(
            goosew_bin, entry_path,
            opt=opt, compiler=compiler, check_only=check_only,
            stdlib=stdlib, expansion_limit=expansion_limit,
            cache_dir=cache_dir, stats_path=tmp / "cold_stats.json", wasm_path=out_wasm,
        )
        snap1 = snapshot_cache_dir(cache_dir)
        warm_stats, warm_wall, _ = run_goosew_compile(
            goosew_bin, entry_path,
            opt=opt, compiler=compiler, check_only=check_only,
            stdlib=stdlib, expansion_limit=expansion_limit,
            cache_dir=cache_dir, stats_path=tmp / "warm_stats.json", wasm_path=out_wasm,
        )
        snap2 = snapshot_cache_dir(cache_dir)

        warm_explanation = explain_cache_transition(snap1, snap2, warm_stats)
        cold_total_ms = round(sum(int(cold_stats.get(k, 0) or 0) for _, k in PHASES) / 1e6, 3)
        warm_total_ms = round(sum(int(warm_stats.get(k, 0) or 0) for _, k in PHASES) / 1e6, 3)
        return {
            "cold": {
                "total_ms": cold_total_ms,
                "wall_ms": round(cold_wall / 1e6, 3),
                "cache_complete": bool(cold_stats.get("cache_complete", False)),
                "cache_hit": bool(cold_stats.get("cache_hit", False)),
                "life_cache_hit": bool(cold_stats.get("life_cache_hit", False)),
                "life_isl_hits": int(cold_stats.get("life_isl_hits", 0) or 0),
                "life_isl_total": int(cold_stats.get("life_isl_total", 0) or 0),
                "cache_after": summarize_cache_snapshot(snap1),
            },
            "warm": {
                "total_ms": warm_total_ms,
                "wall_ms": round(warm_wall / 1e6, 3),
                "cache_complete": bool(warm_stats.get("cache_complete", False)),
                "cache_hit": bool(warm_stats.get("cache_hit", False)),
                "life_cache_hit": bool(warm_stats.get("life_cache_hit", False)),
                "life_isl_hits": int(warm_stats.get("life_isl_hits", 0) or 0),
                "life_isl_total": int(warm_stats.get("life_isl_total", 0) or 0),
                "cache_after": summarize_cache_snapshot(snap2),
            },
            "verified_warm_hit": bool(warm_stats.get("cache_complete", False) and warm_stats.get("cache_hit", False)),
            "before_cache": summarize_cache_snapshot(snap0),
            "explanation": warm_explanation,
        }


def _collect_consumed_paths(deps, cache_snap):
    """Return all resolved file paths read or probed by a build (deps.json + manifests)."""
    consumed = set()
    for d in deps:
        p = d.get("path", "")
        if p:
            consumed.add(_norm_path_str(p))
    for m in cache_snap.get("manifests", {}).values():
        if not m.get("valid"):
            continue
        for ent in m.get("entries", []):
            if ent.get("kind") in ("F", "A") and ent.get("path"):
                consumed.add(_norm_path_str(ent["path"]))
    return consumed


def run_compare_edits(
    goosew_bin,
    entry_path,
    deps,
    edit_pairs,
    *,
    opt,
    compiler,
    check_only,
    stdlib,
    expansion_limit,
    stdlib_dir,
    extra_stage_files=None,
):
    """Run cold -> warm -> edited incremental rebuild in a scratch copy and attribute invalidation."""
    with tempfile.TemporaryDirectory(prefix="goose-profile-edit-") as td:
        tmp = Path(td)
        scratch_proj = tmp / "proj"
        scratch_proj.mkdir()
        cache_dir = tmp / "cache"
        cache_dir.mkdir()
        out_wasm = tmp / "out.wasm"

        # Discover all real project dependencies of the edited version via compiler overlay
        # when not already precomputed by the caller, so scratch_proj holds the union of
        # dependencies from BOTH before & after versions.
        if extra_stage_files is None:
            ov_files, _ = _discover_overlay_deps(
                goosew_bin, entry_path, dict(edit_pairs), deps,
                stdlib=stdlib, expansion_limit=expansion_limit, stdlib_dir=stdlib_dir,
            )
            discovered_after = set(ov_files)
        else:
            discovered_after = set(extra_stage_files)

        orig_paths = [orig for orig, _ in edit_pairs]
        common_root, scratch_entry = _stage_project_copy(
            entry_path, deps, orig_paths, scratch_proj, stdlib_dir,
            extra_stage_files=discovered_after,
        )
        expected_mode = 2 if check_only else 0

        # 1. Cold build + baseline deps & IR
        cold_stats, cold_wall, _ = run_goosew_compile(
            goosew_bin, scratch_entry,
            opt=opt, compiler=compiler, check_only=check_only,
            stdlib=stdlib, expansion_limit=expansion_limit,
            cache_dir=cache_dir, stats_path=tmp / "cold_stats.json", wasm_path=out_wasm,
        )
        before_deps = run_goosew_deps(goosew_bin, scratch_entry, tmp / "deps_before.json", stdlib=stdlib, expansion_limit=expansion_limit)
        before_ir = run_goosew_dump_ir(goosew_bin, scratch_entry, stdlib=stdlib, expansion_limit=expansion_limit)
        before_struct = extract_ir_structural_summary(before_ir, project_root=scratch_proj, stdlib_dir=stdlib_dir)

        # 2. Warm no-op build (verify baseline warm hit!)
        warm_stats, warm_wall, _ = run_goosew_compile(
            goosew_bin, scratch_entry,
            opt=opt, compiler=compiler, check_only=check_only,
            stdlib=stdlib, expansion_limit=expansion_limit,
            cache_dir=cache_dir, stats_path=tmp / "warm_stats.json", wasm_path=out_wasm,
        )
        snap_before_edit = snapshot_cache_dir(cache_dir)

        # 3. Apply edits ONLY inside scratch_proj
        applied = []
        staged_targets = []
        for orig, edited in edit_pairs:
            orig_res = orig.resolve()
            rel = orig_res.relative_to(common_root)
            dst = (scratch_proj / rel).resolve()
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(edited, dst)
            staged_targets.append((orig_res, dst))
            applied.append({
                "target": rel.as_posix(),
                "original": str(orig),
                "modified": str(edited),
            })

        # Precompute disk mismatches per manifest matching scratch_entry BEFORE rebuild
        pre_mismatches_by_key = {}
        for k, m in snap_before_edit["manifests"].items():
            if manifest_matches_entry(m, scratch_entry):
                pre_mismatches_by_key[k] = check_manifest_against_disk(m, cache_dir)

        # 4. Incremental rebuild after edit
        incr_stats, incr_wall, _ = run_goosew_compile(
            goosew_bin, scratch_entry,
            opt=opt, compiler=compiler, check_only=check_only,
            stdlib=stdlib, expansion_limit=expansion_limit,
            cache_dir=cache_dir, stats_path=tmp / "incr_stats.json", wasm_path=out_wasm,
        )
        snap_after_edit = snapshot_cache_dir(cache_dir)
        after_deps = run_goosew_deps(goosew_bin, scratch_entry, tmp / "deps_after.json", stdlib=stdlib, expansion_limit=expansion_limit)

        # Verify every edited target was actually consumed from scratch_proj (and not
        # bypassed via an outside absolute path such as embed_file("/abs/path/data.bin")).
        before_consumed = _collect_consumed_paths(before_deps, snap_before_edit)
        after_consumed = _collect_consumed_paths(after_deps, snap_after_edit)
        has_manifests = bool(snap_after_edit["manifests"] or snap_before_edit["manifests"])
        for orig_res, dst_res in staged_targets:
            orig_s = str(orig_res)
            dst_s = str(dst_res)
            if orig_s in after_consumed and orig_s != dst_s:
                raise ProfileError(
                    f"Edited target {orig_s} was read from outside the scratch workspace (e.g., via an absolute path); "
                    "absolute-path references cannot be isolated in --compare-edit / --snapshot-before."
                )
            if dst_s not in after_consumed and dst_s not in before_consumed:
                if orig_res.suffix != ".build" or has_manifests:
                    raise ProfileError(
                        f"Edited target {orig_s} (staged at {dst_s}) was not consumed by the scratch build; "
                        "check for absolute-path references or unreachable files."
                    )

        after_ir = run_goosew_dump_ir(goosew_bin, scratch_entry, stdlib=stdlib, expansion_limit=expansion_limit)
        after_struct = extract_ir_structural_summary(after_ir, project_root=scratch_proj, stdlib_dir=stdlib_dir)

        ir_diff = diff_ir_structural_summaries(before_struct, after_struct)
        dep_changes = _diff_deps(before_deps, after_deps, scratch_proj, stdlib_dir)

        rel_state = select_relevant_cache_state(
            snap_before_edit, snap_after_edit, scratch_entry, expected_mode, pre_mismatches_by_key, incr_stats
        )

        # Normalize scratch_proj paths inside disk_mismatches for clean output
        norm_mismatches = []
        for mm in rel_state["disk_mismatches"]:
            copy_mm = dict(mm)
            copy_mm["path"] = _display_path(mm["path"], scratch_proj, stdlib_dir)
            norm_mismatches.append(copy_mm)

        cf_names = sorted(set(ir_diff["before_checked_checkfree"]) | set(ir_diff["after_checked_checkfree"]))
        explanation = explain_cache_transition(
            snap_before_edit,
            snap_after_edit,
            incr_stats,
            disk_mismatches_before=norm_mismatches,
            ir_diff=ir_diff,
            dep_changes=dep_changes,
            has_checked_checkfree=len(cf_names) > 0,
            checkfree_names=cf_names,
            cold_for_entry=rel_state["cold_for_entry"],
            manifest_key_changed_override=rel_state["manifest_key_changed"],
            new_manifest_keys_override=rel_state["new_entry_keys"],
        )

        def build_summary(st, wall_ns):
            phases = {name: round(int(st.get(key, 0) or 0) / 1e6, 3) for name, key in PHASES}
            phases["total"] = round(sum(int(st.get(key, 0) or 0) for _, key in PHASES) / 1e6, 3)
            phases["wall"] = round(wall_ns / 1e6, 3)
            return {
                "timings_ms": phases,
                "nodes": int(st.get("nodes", 0) or 0),
                "types": int(st.get("types", 0) or 0),
                "functions": int(st.get("functions", 0) or 0),
                "module_bytes": int(st.get("module_bytes", 0) or 0),
                "cache_complete": bool(st.get("cache_complete", False)),
                "cache_hit": bool(st.get("cache_hit", False)),
                "life_cache_hit": bool(st.get("life_cache_hit", False)),
                "life_isl_hits": int(st.get("life_isl_hits", 0) or 0),
                "life_isl_total": int(st.get("life_isl_total", 0) or 0),
            }

        return {
            "edits": applied,
            "cold": build_summary(cold_stats, cold_wall),
            "warm_noop": build_summary(warm_stats, warm_wall),
            "incremental_after_edit": build_summary(incr_stats, incr_wall),
            "cache_before_edit": summarize_cache_snapshot(snap_before_edit),
            "cache_after_edit": summarize_cache_snapshot(snap_after_edit),
            "ir_diff": ir_diff,
            "dep_changes": dep_changes,
            "explanation": explanation,
        }


# ---------------------------------------------------------------------------
# Terminal formatting
# ---------------------------------------------------------------------------


def _fmt_bytes(n):
    if n is None:
        return "-"
    if n < 1024:
        return f"{n} B"
    if n < 1024 * 1024:
        return f"{n / 1024:.1f} KiB"
    return f"{n / (1024 * 1024):.2f} MiB"


def _render_table(headers, rows, right_align=()):
    widths = [len(h) for h in headers]
    for r in rows:
        for i, cell in enumerate(r):
            widths[i] = max(widths[i], len(cell))
    lines = []

    def fmt_row(vals):
        parts = []
        for i, v in enumerate(vals):
            parts.append(v.rjust(widths[i]) if i in right_align else v.ljust(widths[i]))
        return "  " + "  ".join(parts)

    lines.append(fmt_row(headers))
    lines.append("  " + "  ".join("-" * w for w in widths))
    for r in rows:
        lines.append(fmt_row(r))
    return "\n".join(lines)


def format_terminal_report(report):
    lines = []
    meta = report["meta"]
    summary = report["summary"]
    timings = report["timings"]
    ir = report["ir"]

    mode_str = "check-only" if meta["check_only"] else f"wasm-direct ({meta['opt']})"
    lines.append(f"Goose Compile Profile: {meta['entry']}")
    lines.append(
        f"  compiler={summary['implementation']} ({meta['compiler']}), mode={mode_str}, "
        f"rounds={timings['rounds']}, files={summary['source_files']}, "
        f"nodes={summary['nodes']}, types={summary['types']}, "
        f"functions={summary['functions']}, wasm={_fmt_bytes(summary['module_bytes'])}"
    )

    # 1. Phase timings
    lines.append("")
    tmode = timings.get("mode")
    lines.append(f"Phase Timings ({tmode})" if tmode else "Phase Timings")
    phase_rows = []
    multi = timings["rounds"] > 1
    for name, _ in PHASES:
        p = timings["phases"][name]
        if multi:
            phase_rows.append([name, f"{p['median_ms']:.2f}", f"{p['min_ms']:.2f}", f"{p['max_ms']:.2f}", f"{p['share_pct']:.1f}%"])
        else:
            phase_rows.append([name, f"{p['median_ms']:.2f}", f"{p['share_pct']:.1f}%"])
    tot = timings["total"]
    wall = timings["wall"]
    if multi:
        phase_rows.append(["total (compiler)", f"{tot['median_ms']:.2f}", f"{tot['min_ms']:.2f}", f"{tot['max_ms']:.2f}", "100.0%"])
        phase_rows.append(["wall (process)", f"{wall['median_ms']:.2f}", f"{wall['min_ms']:.2f}", f"{wall['max_ms']:.2f}", "-"])
        lines.append(_render_table(["phase", "median ms", "min ms", "max ms", "share"], phase_rows, right_align=(1, 2, 3, 4)))
    else:
        phase_rows.append(["total (compiler)", f"{tot['median_ms']:.2f}", "100.0%"])
        phase_rows.append(["wall (process)", f"{wall['median_ms']:.2f}", "-"])
        lines.append(_render_table(["phase", "ms", "share"], phase_rows, right_align=(1, 2)))

    # 2. Top source files
    if ir["top_files"]:
        lines.append("")
        lines.append(f"Top Source Files (by AST nodes, top {len(ir['top_files'])})")
        rows = [
            [
                f["display_path"],
                str(f["ast_nodes"]),
                str(f["declarations"]),
                str(f["generic_instantiations"]),
                str(f["emitted_functions"]),
                _fmt_bytes(f["wasm_bytes"]) if f["wasm_bytes"] > 0 else "-",
            ]
            for f in ir["top_files"]
        ]
        lines.append(_render_table(["file", "nodes", "decls", "gen inst", "emitted", "wasm"], rows, right_align=(1, 2, 3, 4, 5)))

    # 3. Top functions by AST nodes
    if ir["top_functions"]:
        lines.append("")
        lines.append(f"Top Functions (by AST nodes, top {len(ir['top_functions'])})")
        rows = []
        for f in ir["top_functions"]:
            tags = []
            if f["is_generic_instantiation"]:
                tags.append("generic-inst")
            if f["is_checkfree"]:
                tags.append("checkfree")
            if f["is_recursive"]:
                tags.append("recursive")
            if f["is_inline"]:
                tags.append("inline")
            rows.append([
                f["name"],
                f"{f['source']}:{f['line']}",
                str(f["ast_nodes"]),
                _fmt_bytes(f["wasm_bytes"]),
                ",".join(tags) if tags else "-",
            ])
        lines.append(_render_table(["function", "location", "nodes", "wasm", "flags"], rows, right_align=(2, 3)))

    # 4. Generic monomorphization fan-out
    gen = ir["generics"]
    lines.append("")
    lines.append(
        f"Generic Monomorphization: {gen['template_count']} templates, "
        f"{gen['instantiated_origin_count']} instantiated origins, "
        f"{gen['total_instantiations']} specializations ({gen['total_instantiated_nodes']} AST nodes)"
    )
    if gen["top_origins"]:
        rows = [
            [
                g["name"],
                f"{g['source']}:{g['line']}",
                str(g["instantiations"]),
                str(g["template_nodes"]),
                str(g["total_instantiated_nodes"]),
                _fmt_bytes(g["wasm_bytes"]) if g["wasm_bytes"] > 0 else "-",
            ]
            for g in gen["top_origins"]
        ]
        lines.append(_render_table(["generic origin", "location", "insts", "tmpl nodes", "total nodes", "wasm"], rows, right_align=(2, 3, 4, 5)))

    # 5. const if / const for expansion pressure
    ce = ir["const_expansion"]
    lines.append("")
    lines.append(
        f"Compile-Time Expansion: const-if sites={ce['const_if_sites']}, const-for sites={ce['const_for_sites']}, "
        f"const-assert sites={ce['const_assert_sites']}; "
        f"expanded const-for nodes={ce['expanded_const_for_nodes']} / {ce['expansion_limit']} ({ce['expansion_pressure_pct']:.3f}%)"
    )
    if ce["top_const_for_sites"]:
        rows = [
            [f"{s['source']}:{s['line']}", str(s["expanded_nodes"])]
            for s in ce["top_const_for_sites"]
        ]
        lines.append(_render_table(["const-for site", "expanded nodes"], rows, right_align=(1,)))

    # 6. Lifetime complexity signals
    lc = ir["lifetime_complexity"]
    lines.append("")
    lines.append("Lifetime Checker Complexity")
    lines.append(
        f"  lifetime_ns share: {timings['lifetime_share_of_check_pct']:.1f}% of check (typecheck+lifetime), "
        f"{timings['lifetime_share_of_frontend_pct']:.1f}% of frontend"
    )
    lines.append(
        f"  ref params={lc['total_ref_params']}, ref-returning fns={lc['ref_returning_functions']}, "
        f"root structs={lc['root_struct_count']}, recursive fns={lc['recursive_function_count']} "
        f"(mutual SCCs={len(lc['mutual_recursion_sccs'])}), global ref/holders={lc['global_ref_or_holder_vars']}, "
        f"checkfree fns={len(lc['checked_checkfree_functions'])} checked / {len(lc['checkfree_functions'])} total"
    )
    if lc["has_checked_checkfree"]:
        names = ", ".join(f"{c['name']} ({c['source']}:{c['line']})" for c in lc["checked_checkfree_functions"][:5])
        lines.append(
            f"  [!] F_CHECKFREE active ({names}): disables checker_lifetimes.goose's ws_life_try_fast incremental fast-path."
        )
    if lc["top_functions"]:
        rows = [
            [
                f["name"],
                f"{f['source']}:{f['line']}",
                str(f["score"]),
                str(f["ref_params"]),
                str(f["root_struct_params"]),
                "yes" if f["returns_ref"] else "no",
                "yes" if f["in_recursive_cycle"] else "no",
                "yes" if f["is_checkfree"] else "no",
            ]
            for f in lc["top_functions"]
        ]
        lines.append(_render_table(
            ["function", "location", "score", "ref-p", "root-p", "ret-ref", "rec", "checkfree"],
            rows,
            right_align=(2, 3, 4),
        ))

    # 7. Cache analysis (--cache-dir / --explain-cache)
    if report.get("cache"):
        c = report["cache"]
        ex = c["explanation"]
        lines.append("")
        lines.append(f"Cache Analysis ({c['dir']})")
        isl_str = f"{ex['life_isl_hits']}/{ex['life_isl_total']}" if ex["life_isl_total"] > 0 else "0/0"
        lines.append(
            f"  cache_complete={ex['cache_complete']}, cache_hit={ex['cache_hit']}, "
            f"life_cache_hit={ex['life_cache_hit']}, life_islands={isl_str}"
        )
        if c.get("run"):
            cr = c["run"]["timings_ms"]
            lines.append(f"  cached pass: total={cr['total']:.2f} ms (wall {cr['wall']:.2f} ms)")
        lines.append(
            f"  artifacts: manifests {len(c['before']['manifest_keys'])} -> {len(c['after']['manifest_keys'])}, "
            f"life certs {len(c['before']['life_cert_fps'])} -> {len(c['after']['life_cert_fps'])}, "
            f"island stores {len(c['before']['island_ctx_hexes'])} -> {len(c['after']['island_ctx_hexes'])}, "
            f"size {_fmt_bytes(c['before']['total_bytes'])} -> {_fmt_bytes(c['after']['total_bytes'])}"
        )
        for reason in ex["reasons"]:
            lines.append(f"  - {reason}")

    # 8. Warm check (--check-warm)
    if report.get("warm_check"):
        wc = report["warm_check"]
        lines.append("")
        lines.append("Warm Cache Check (--check-warm)")
        lines.append(
            f"  cold={wc['cold']['total_ms']:.2f} ms (wall {wc['cold']['wall_ms']:.2f} ms) -> "
            f"warm={wc['warm']['total_ms']:.2f} ms (wall {wc['warm']['wall_ms']:.2f} ms), "
            f"verified_warm_hit={wc['verified_warm_hit']}"
        )
        for reason in wc["explanation"]["reasons"]:
            lines.append(f"  - {reason}")

    # 9. Edit comparison (--compare-edit / --snapshot-before FILE.goose)
    if report.get("edit_comparison"):
        ec = report["edit_comparison"]
        ex = ec["explanation"]
        lines.append("")
        lines.append("Incremental Edit Comparison")
        for ed in ec["edits"]:
            lines.append(f"  edit: {ed['target']} <= {ed['modified']}")
        rows = []
        for label, key in (("cold", "cold"), ("warm no-op", "warm_noop"), ("after edit", "incremental_after_edit")):
            b = ec[key]
            isl = f"{b['life_isl_hits']}/{b['life_isl_total']}"
            rows.append([
                label,
                f"{b['timings_ms']['total']:.2f}",
                f"{b['timings_ms']['lifetime']:.2f}",
                "hit" if b["cache_hit"] else "miss",
                "hit" if b["life_cache_hit"] else "miss",
                isl,
            ])
        lines.append(_render_table(["build", "total ms", "life ms", "build cache", "life cert", "life islands"], rows, right_align=(1, 2, 5)))
        lines.append("  Invalidation reasons:")
        for reason in ex["reasons"]:
            lines.append(f"  - {reason}")

    # 10. Snapshot comparison (--snapshot-before report.json)
    if report.get("snapshot_comparison"):
        sc = report["snapshot_comparison"]
        lines.append("")
        lines.append(f"Snapshot Comparison (vs {sc['snapshot_file']})")
        td = sc["totals_delta"]
        lines.append(
            f"  delta: total={sc['total_ms_delta']:+.2f} ms, nodes={td['nodes']:+d}, "
            f"types={td['types']:+d}, functions={td['functions']:+d}, wasm={td['module_bytes']:+d} B"
        )
        for reason in sc["reasons"]:
            lines.append(f"  - {reason}")

    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# Argument parsing & main entry point
# ---------------------------------------------------------------------------


def parse_edit_spec(spec, entry_dir):
    if "=" not in spec:
        raise ProfileError(f"Invalid --compare-edit value {spec!r}; expected ORIG=MODIFIED_FILE")
    orig_raw, mod_raw = spec.split("=", 1)
    if not orig_raw or not mod_raw:
        raise ProfileError(f"Invalid --compare-edit value {spec!r}; both ORIG and MODIFIED_FILE are required")
    orig = Path(orig_raw)
    if not orig.exists():
        cand = entry_dir / orig_raw
        if cand.exists() or orig.suffix == ".build":
            orig = cand
    orig = orig.resolve()
    mod = Path(mod_raw).resolve()
    if not mod.is_file():
        raise ProfileError(f"Modified file does not exist: {mod_raw}")
    return orig, mod


def build_parser():
    epilog = (
        "Safety: compile-profile ONLY compiles and inspects IR/stats (it never executes\n"
        "the compiled target program). However, goosew itself runs with the caller's\n"
        "filesystem and environment access, reads embed_file paths, and can fetch remote\n"
        "package imports; run compile-profile only on trusted inputs or in an isolated\n"
        "environment.\n\n"
        "Examples:\n"
        "  goose-tools compile-profile src/main.goose\n"
        "  goose-tools compile-profile --rounds 3 --top 15 --opt -O2 src/main.goose\n"
        "  goose-tools compile-profile --cache-dir build/cache --explain-cache src/main.goose\n"
        "  goose-tools compile-profile --check-warm src/main.goose\n"
        "  goose-tools compile-profile --compare-edit lib.goose=lib_v2.goose main.goose\n"
        "  goose-tools compile-profile --json main.goose > before.json\n"
        "  goose-tools compile-profile --snapshot-before before.json main.goose\n"
    )
    parser = argparse.ArgumentParser(
        prog="goose-tools compile-profile",
        description="Profile goosew compile phases, AST/generic/lifetime complexity, and incremental cache invalidation.",
        epilog=epilog,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("entry", help="Entry .goose source file to profile.")
    parser.add_argument("--opt", choices=("-O0", "-O1", "-O2"), default="-O2", help="Optimization level (default: -O2).")
    parser.add_argument(
        "--compiler",
        choices=("classic", "gosling", "auto"),
        default="classic",
        help="goosew compiler pipeline (default: classic, which supports --cache-dir and lifetime islands).",
    )
    parser.add_argument("--check-only", action="store_true", help="Profile frontend --check only (skip Wasm codegen).")
    parser.add_argument("--stdlib", metavar="DIR", help="Override Goose standard library directory.")
    parser.add_argument(
        "--expansion-node-limit",
        type=int,
        default=DEFAULT_EXPANSION_LIMIT,
        help=f"const-for expansion node limit for pressure calculation (default: {DEFAULT_EXPANSION_LIMIT}).",
    )
    parser.add_argument("--cache-dir", metavar="DIR", help="Incremental cache directory to inspect before/after compilation.")
    parser.add_argument(
        "--explain-cache",
        action="store_true",
        help="Verify and explain manifest/certificate/island cache transitions in --cache-dir.",
    )
    parser.add_argument(
        "--check-warm",
        action="store_true",
        help="Run a cold build followed by a warm no-op build in a scratch cache dir to verify cache hits.",
    )
    parser.add_argument(
        "--compare-edit",
        action="append",
        metavar="FILE=MODIFIED_FILE",
        help="Run cold -> warm -> edited incremental rebuild in a scratch copy and explain invalidation (repeatable).",
    )
    parser.add_argument(
        "--snapshot-before",
        metavar="FILE",
        help="Compare against a previous `compile-profile --json` report or an earlier .goose snapshot of ENTRY.",
    )
    parser.add_argument("--top", type=int, default=10, help="Number of top rows per breakdown table (default: 10).")
    parser.add_argument("--rounds", type=int, default=1, help="Number of timed compilation rounds (default: 1).")
    parser.add_argument("--json", action="store_true", help="Emit complete machine-readable JSON report to stdout.")
    return parser


def _normalize_argv(argv):
    """Allow `--opt -O0` / `--opt -O1` / `--opt -O2` without argparse treating `-O*` as a flag."""
    raw = list(sys.argv[1:] if argv is None else argv)
    out = []
    i = 0
    while i < len(raw):
        tok = raw[i]
        if tok == "--opt" and i + 1 < len(raw) and raw[i + 1] in ("-O0", "-O1", "-O2"):
            out.append(f"--opt={raw[i + 1]}")
            i += 2
            continue
        out.append(tok)
        i += 1
    return out


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(_normalize_argv(argv))

    if args.top < 1:
        parser.error("--top must be >= 1")
    if args.rounds < 1:
        parser.error("--rounds must be >= 1")
    if args.expansion_node_limit < 1:
        parser.error("--expansion-node-limit must be >= 1")
    if args.explain_cache and not args.cache_dir:
        parser.error("--explain-cache requires --cache-dir DIR")
    if args.compare_edit and args.snapshot_before:
        parser.error("--compare-edit and --snapshot-before cannot be used together")

    entry_path = Path(args.entry).resolve()
    if not entry_path.is_file():
        raise ProfileError(f"Entry file not found: {args.entry}")

    goosew_bin = find_goosew()
    effective_stdlib = args.stdlib
    if not effective_stdlib:
        env_stdlib = os.environ.get("GOOSE_TOOLS_STDLIB")
        if env_stdlib and Path(env_stdlib).is_dir():
            effective_stdlib = env_stdlib
    stdlib_dir = goosew_stdlib_dir(goosew_bin, effective_stdlib)
    args.stdlib = effective_stdlib
    project_root = entry_path.parent

    # Parse --compare-edit specs early so bad arguments fail immediately
    edit_pairs = []
    if args.compare_edit:
        for spec in args.compare_edit:
            edit_pairs.append(parse_edit_spec(spec, entry_path.parent))

    # Inspect --snapshot-before early
    snapshot_json = None
    snapshot_goose = None
    if args.snapshot_before:
        snap_path = Path(args.snapshot_before).resolve()
        if not snap_path.is_file():
            raise ProfileError(f"Snapshot file not found: {args.snapshot_before}")
        try:
            parsed = json.loads(snap_path.read_text())
            if isinstance(parsed, dict) and str(parsed.get("schema", "")).startswith("goose-compile-profile"):
                snapshot_json = parsed
        except (OSError, json.JSONDecodeError):
            parsed = None
        if snapshot_json is None:
            if snap_path.suffix == ".goose":
                snapshot_goose = snap_path
            else:
                raise ProfileError(
                    f"--snapshot-before expects a prior `compile-profile --json` report or a .goose file: {args.snapshot_before}"
                )

    with tempfile.TemporaryDirectory(prefix="goose-compile-profile-") as td:
        tmp = Path(td)
        out_wasm = tmp / "out.wasm"

        # 1. Dependency discovery (separate call so --wasm-deps never disables --cache-dir)
        deps = run_goosew_deps(
            goosew_bin, entry_path, tmp / "deps.json",
            stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
        )

        # Validate --compare-edit targets belong to tracked deps (or companion .build,
        # or dependencies introduced by the edited versions via compiler-assisted overlay).
        edit_extra_stage_files = set()
        if edit_pairs:
            tracked_resolved = {entry_path}
            for d in deps:
                if d.get("path"):
                    tracked_resolved.add(Path(d["path"]).resolve())
            ov_files, ov_consumed_targets = _discover_overlay_deps(
                goosew_bin, entry_path, dict(edit_pairs), deps,
                stdlib=args.stdlib, expansion_limit=args.expansion_node_limit, stdlib_dir=stdlib_dir,
            )
            edit_extra_stage_files = ov_files
            allowed_targets = tracked_resolved | ov_files | ov_consumed_targets
            for orig, _ in edit_pairs:
                if orig not in allowed_targets:
                    is_companion_build = (
                        orig.suffix == ".build"
                        and orig.with_suffix(".goose") in allowed_targets
                    )
                    if not is_companion_build:
                        raise ProfileError(
                            f"--compare-edit target {orig} is not a tracked dependency of {entry_path}"
                        )

        # 2. Compilation timing & optional --cache-dir snapshot
        cache_report = None
        cache_before_snap = None
        cache_after_snap = None
        cache_pre_mismatches = {}
        cache_stats = None
        cache_wall_ns = 0
        round_records = []
        timings_mode = "uncached"
        expected_mode = 2 if args.check_only else 0

        if args.cache_dir:
            cdir = Path(args.cache_dir).resolve()
            cdir.mkdir(parents=True, exist_ok=True)
            cache_before_snap = snapshot_cache_dir(cdir)
            for k, m in cache_before_snap["manifests"].items():
                if manifest_matches_entry(m, entry_path):
                    cache_pre_mismatches[k] = check_manifest_against_disk(m, cdir)
            cache_stats, cache_wall_ns, _ = run_goosew_compile(
                goosew_bin, entry_path,
                opt=args.opt, compiler=args.compiler, check_only=args.check_only,
                stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
                cache_dir=cdir, stats_path=tmp / "cache_stats.json", wasm_path=out_wasm,
            )
            cache_after_snap = snapshot_cache_dir(cdir)
            if args.rounds == 1:
                round_records.append((cache_stats, cache_wall_ns))
                timings_mode = "cached"
                primary_stats = cache_stats
            elif cache_stats.get("cache_hit"):
                # Warm cache hit: time all N rounds consistently against the warm cache.
                round_records.append((cache_stats, cache_wall_ns))
                for r in range(1, args.rounds):
                    rst, rwns, _ = run_goosew_compile(
                        goosew_bin, entry_path,
                        opt=args.opt, compiler=args.compiler, check_only=args.check_only,
                        stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
                        cache_dir=cdir, stats_path=tmp / f"round_{r}.json", wasm_path=out_wasm,
                    )
                    round_records.append((rst, rwns))
                timings_mode = "cached"
                primary_stats = cache_stats
            else:
                # Cache miss on initial pass: keep cached pass metrics in report["cache"]["run"]
                # and measure N clean uncached rounds so summary.cache_hit matches timings.
                for r in range(args.rounds):
                    rst, rwns, _ = run_goosew_compile(
                        goosew_bin, entry_path,
                        opt=args.opt, compiler=args.compiler, check_only=args.check_only,
                        stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
                        cache_dir=None, stats_path=tmp / f"round_{r}.json", wasm_path=out_wasm,
                    )
                    round_records.append((rst, rwns))
                timings_mode = "uncached"
                primary_stats = round_records[0][0]
        else:
            for r in range(args.rounds):
                rst, rwns, _ = run_goosew_compile(
                    goosew_bin, entry_path,
                    opt=args.opt, compiler=args.compiler, check_only=args.check_only,
                    stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
                    cache_dir=None, stats_path=tmp / f"round_{r}.json", wasm_path=out_wasm,
                )
                round_records.append((rst, rwns))
            primary_stats = round_records[0][0]

        timings = aggregate_phase_timings(round_records)
        timings["mode"] = timings_mode

        # 3. Parse Wasm binary for exact per-function code sizes
        wasm_info = None
        if not args.check_only and out_wasm.is_file():
            wasm_info = parse_wasm_function_sizes(out_wasm)

        # 4. Dump IR and run AST / generic / const-expansion / lifetime complexity analysis
        ir_data = run_goosew_dump_ir(
            goosew_bin, entry_path,
            stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
        )
        ir_analysis = analyze_ir(
            ir_data, primary_stats, wasm_info,
            project_root=project_root, stdlib_dir=stdlib_dir,
            expansion_limit=args.expansion_node_limit, top_n=args.top,
        )
        ir_structural = extract_ir_structural_summary(ir_data, project_root=project_root, stdlib_dir=stdlib_dir)

        # Build cache report restricted to manifests belonging to entry_path
        if args.cache_dir:
            cf_list = ir_analysis["lifetime_complexity"]["checked_checkfree_functions"]
            rel_state = select_relevant_cache_state(
                cache_before_snap, cache_after_snap, entry_path, expected_mode, cache_pre_mismatches, cache_stats
            )
            cache_expl = explain_cache_transition(
                cache_before_snap,
                cache_after_snap,
                cache_stats,
                disk_mismatches_before=rel_state["disk_mismatches"],
                has_checked_checkfree=len(cf_list) > 0,
                checkfree_names=[c["name"] for c in cf_list],
                cold_for_entry=rel_state["cold_for_entry"],
                manifest_key_changed_override=rel_state["manifest_key_changed"],
                new_manifest_keys_override=rel_state["new_entry_keys"],
            )
            c_phases = {name: round(int(cache_stats.get(key, 0) or 0) / 1e6, 3) for name, key in PHASES}
            c_phases["total"] = round(sum(int(cache_stats.get(key, 0) or 0) for _, key in PHASES) / 1e6, 3)
            c_phases["wall"] = round(cache_wall_ns / 1e6, 3)
            cache_report = {
                "dir": str(Path(args.cache_dir).resolve()),
                "explain_requested": bool(args.explain_cache),
                "before": summarize_cache_snapshot(cache_before_snap),
                "after": summarize_cache_snapshot(cache_after_snap),
                "run": {
                    "timings_ms": c_phases,
                    "cache_complete": bool(cache_stats.get("cache_complete", False)),
                    "cache_hit": bool(cache_stats.get("cache_hit", False)),
                    "life_cache_hit": bool(cache_stats.get("life_cache_hit", False)),
                    "life_isl_hits": int(cache_stats.get("life_isl_hits", 0) or 0),
                    "life_isl_total": int(cache_stats.get("life_isl_total", 0) or 0),
                },
                "explanation": cache_expl,
            }

        # 5. Optional --check-warm
        warm_report = None
        if args.check_warm:
            warm_report = run_check_warm(
                goosew_bin, entry_path, deps,
                opt=args.opt, compiler=args.compiler, check_only=args.check_only,
                stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
                stdlib_dir=stdlib_dir,
            )

        # 6. Optional --compare-edit (or --snapshot-before FILE.goose)
        edit_report = None
        if edit_pairs:
            edit_report = run_compare_edits(
                goosew_bin, entry_path, deps, edit_pairs,
                opt=args.opt, compiler=args.compiler, check_only=args.check_only,
                stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
                stdlib_dir=stdlib_dir,
                extra_stage_files=edit_extra_stage_files,
            )
        elif snapshot_goose is not None:
            # Stage union of dependencies from BOTH snapshot_goose (before) and entry_path (after)
            # using compiler-assisted overlay discovery on snapshot_goose.
            before_extra, _ = _discover_overlay_deps(
                goosew_bin, entry_path, {entry_path: snapshot_goose}, deps,
                stdlib=args.stdlib, expansion_limit=args.expansion_node_limit, stdlib_dir=stdlib_dir,
            )
            with tempfile.TemporaryDirectory(prefix="goose-profile-snap-") as snap_td:
                snap_tmp = Path(snap_td)
                cur_copy = snap_tmp / entry_path.name
                shutil.copy2(entry_path, cur_copy)
                proj_tmp = snap_tmp / "base_proj"
                proj_tmp.mkdir()
                _, staged_entry = _stage_project_copy(
                    entry_path, deps, [], proj_tmp, stdlib_dir, extra_stage_files=before_extra
                )
                shutil.copy2(snapshot_goose, staged_entry)
                base_deps = run_goosew_deps(
                    goosew_bin, staged_entry, snap_tmp / "base_deps.json",
                    stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
                )
                edit_report = run_compare_edits(
                    goosew_bin, staged_entry, base_deps, [(staged_entry, cur_copy)],
                    opt=args.opt, compiler=args.compiler, check_only=args.check_only,
                    stdlib=args.stdlib, expansion_limit=args.expansion_node_limit,
                    stdlib_dir=stdlib_dir,
                )

        # 7. Optional --snapshot-before report.json comparison
        snapshot_report = None
        if snapshot_json is not None:
            prev_summary = snapshot_json.get("summary", {})
            prev_timings = snapshot_json.get("timings", {})
            prev_struct = snapshot_json.get("ir_structural")
            prev_sver = prev_struct.get("structural_version") if isinstance(prev_struct, dict) else None
            structural_compatible = prev_sver == STRUCTURAL_VERSION
            ir_diff = diff_ir_structural_summaries(prev_struct, ir_structural) if structural_compatible else None
            reasons = []
            if not structural_compatible:
                reasons.append(
                    f"Skipped structural IR diff: snapshot structural_version={prev_sver!r} is incompatible with current structural_version={STRUCTURAL_VERSION}; regenerate the snapshot with this version of compile-profile."
                )
            elif ir_diff:
                if ir_diff["tokens_identical_all_files"]:
                    reasons.append("No token changes in user source files since snapshot (comment/whitespace-only or unchanged).")
                if ir_diff["changed_globals"]:
                    reasons.append(f"Globals changed: {', '.join(ir_diff['changed_globals'][:5])}.")
                if ir_diff.get("changed_global_initializers"):
                    reasons.append(f"Global initializers changed: {', '.join(ir_diff['changed_global_initializers'][:5])}.")
                if ir_diff["changed_types"]:
                    reasons.append(f"Types/structs/enums/aliases changed: {', '.join(ir_diff['changed_types'][:5])}.")
                if ir_diff["signature_changed_functions"]:
                    reasons.append(f"Function signatures changed: {', '.join(ir_diff['signature_changed_functions'][:5])}.")
                if ir_diff["body_only_changed_functions"]:
                    reasons.append(f"Body-only function edits: {', '.join(ir_diff['body_only_changed_functions'][:5])}.")
            if cache_report:
                reasons.extend(cache_report["explanation"]["reasons"])
            prev_total_ms = prev_timings.get("total", {}).get("median_ms", 0.0)
            cur_total_ms = timings["total"]["median_ms"]
            snapshot_report = {
                "snapshot_file": str(Path(args.snapshot_before).resolve()),
                "structural_compatible": structural_compatible,
                "snapshot_structural_version": prev_sver,
                "current_structural_version": STRUCTURAL_VERSION,
                "total_ms_delta": round(cur_total_ms - prev_total_ms, 3),
                "totals_delta": {
                    "nodes": int(primary_stats.get("nodes", 0) or 0) - int(prev_summary.get("nodes", 0) or 0),
                    "types": int(primary_stats.get("types", 0) or 0) - int(prev_summary.get("types", 0) or 0),
                    "functions": int(primary_stats.get("functions", 0) or 0) - int(prev_summary.get("functions", 0) or 0),
                    "module_bytes": int(primary_stats.get("module_bytes", 0) or 0) - int(prev_summary.get("module_bytes", 0) or 0),
                },
                "ir_diff": ir_diff,
                "reasons": reasons,
            }

        # Clean deps metadata (omit full source text; measure exact on-disk raw bytes for binary assets)
        deps_summary = []
        for d in deps:
            if d.get("kind") == "build":
                deps_summary.append({
                    "kind": "build",
                    "path": d.get("path", ""),
                    "exists": bool(d.get("exists", False)),
                    "complete": bool(d.get("complete", False)),
                })
            else:
                p = d.get("path", "")
                p_obj = Path(p) if p else None
                if p_obj is not None and p_obj.is_file():
                    try:
                        byte_len = p_obj.stat().st_size
                    except OSError:
                        byte_len = len(d.get("text", "").encode("utf-8"))
                else:
                    byte_len = len(d.get("text", "").encode("utf-8"))
                deps_summary.append({
                    "kind": "source" if p.endswith(".goose") else "embed_file",
                    "path": p,
                    "display_path": _display_path(p, project_root, stdlib_dir),
                    "is_stdlib": _is_stdlib_path(p, stdlib_dir),
                    "bytes": byte_len,
                })

        report = {
            "schema": SCHEMA_VERSION,
            "meta": {
                "entry": str(entry_path),
                "opt": args.opt,
                "compiler": args.compiler,
                "check_only": bool(args.check_only),
                "expansion_limit": args.expansion_node_limit,
                "top": args.top,
                "executes_target": False,
            },
            "summary": {
                "implementation": primary_stats.get("implementation", ""),
                "backend": primary_stats.get("backend", ""),
                "functions": int(primary_stats.get("functions", 0) or 0),
                "module_bytes": int(primary_stats.get("module_bytes", 0) or 0),
                "source_files": int(primary_stats.get("source_files", 0) or 0),
                "nodes": int(primary_stats.get("nodes", 0) or 0),
                "types": int(primary_stats.get("types", 0) or 0),
                "cache_complete": bool(primary_stats.get("cache_complete", False)),
                "cache_hit": bool(primary_stats.get("cache_hit", False)),
                "life_cache_hit": bool(primary_stats.get("life_cache_hit", False)),
                "life_isl_hits": int(primary_stats.get("life_isl_hits", 0) or 0),
                "life_isl_total": int(primary_stats.get("life_isl_total", 0) or 0),
            },
            "timings": timings,
            "wasm": {
                "module_bytes": wasm_info["module_bytes"],
                "code_section_bytes": wasm_info["code_section_bytes"],
                "imported_functions": wasm_info["imported_functions"],
                "defined_functions": wasm_info["defined_functions"],
                "named_defined_functions": wasm_info["named_defined_functions"],
                "unattributed_functions": len(ir_analysis.get("unattributed_wasm_functions", [])),
            } if wasm_info else None,
            "deps": deps_summary,
            "ir": ir_analysis,
            "ir_structural": ir_structural,
            "cache": cache_report,
            "warm_check": warm_report,
            "edit_comparison": edit_report,
            "snapshot_comparison": snapshot_report,
        }

        if args.json:
            sys.stdout.write(json.dumps(report, indent=2) + "\n")
        else:
            sys.stdout.write(format_terminal_report(report))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except ProfileError as err:
        sys.stderr.write(f"compile-profile: {err}\n")
        sys.exit(2)
