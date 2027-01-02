"""CLI implementation for `goose-tools bloat`.

Wasm and wtime-aot x64 binary code-size attribution by function, source file
(user vs stdlib), generic monomorphization (`origin` chains from `--dump-ir`),
`const for` / `inline` expansions, and Wasm/ELF sections + `embed_file`/`embed_shader`
data segments.
"""

from __future__ import annotations

import os
import sys

# Keep repo root (not tools/) on sys.path so tools/inspect.py never shadows stdlib `inspect`.
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
_REPO_ROOT = os.path.dirname(_SCRIPT_DIR)
sys.path[:] = [p for p in sys.path if os.path.abspath(p or ".") != _SCRIPT_DIR]
if _REPO_ROOT not in sys.path:
    sys.path.append(_REPO_ROOT)

import argparse
import json
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

from tools import analyze as az
from tools import wasm_decode as wd


USAGE_EPILOG = """examples:
  goose-tools bloat main.goose
  goose-tools bloat --group-by file --top 20 main.goose
  goose-tools bloat --group-by origin main.goose
  goose-tools bloat --group-by section main.goose
  goose-tools bloat --wasm-only --json main.goose
"""


def _parse_args(argv: Sequence[str]) -> argparse.Namespace:
    norm = az.normalize_cli_argv(argv, {"--opt", "--goosew-flag", "--top", "--group-by"})
    parser = argparse.ArgumentParser(
        prog="goose-tools bloat",
        description="Analyze Wasm and wtime-aot x64 code and data size attribution.",
        epilog=USAGE_EPILOG,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("entry", help="Entry .goose source file")
    parser.add_argument(
        "--opt",
        default="-O2",
        choices=("-O0", "-O2", "O0", "O2"),
        help="Compiler optimization level (default: -O2)",
    )
    parser.add_argument(
        "--top",
        type=int,
        default=25,
        metavar="N",
        help="Maximum rows to display (0 for all; default: 25)",
    )
    parser.add_argument(
        "--group-by",
        default="fn",
        choices=("fn", "file", "origin", "section"),
        help="Aggregation mode (default: fn)",
    )
    parser.add_argument(
        "--wasm-only",
        action="store_true",
        help="Skip wtime-aot compilation and report Wasm size attribution only",
    )
    parser.add_argument(
        "--goosew-flag",
        action="append",
        default=[],
        metavar="FLAG",
        help="Extra flag passed through to goosew (repeatable)",
    )
    parser.add_argument("--json", action="store_true", help="Emit structured JSON output")
    args = parser.parse_args(norm)
    if args.opt in ("O0", "O2"):
        args.opt = "-" + args.opt
    if args.top < 0:
        parser.error("--top must be >= 0")
    return args


def _pct(part: int, whole: int) -> float:
    return (100.0 * part / whole) if whole > 0 else 0.0


def _fn_notes(rec: az.FunctionRecord) -> str:
    notes: List[str] = []
    if rec.is_runtime_helper:
        notes.append("runtime-helper")
    if rec.is_specialization and rec.origin_name:
        notes.append(f"from {rec.origin_name}<...>")
    if rec.const_for_count:
        notes.append(f"const-for x{rec.const_for_iterations}")
    if rec.inline_calls:
        notes.append(f"inline x{len(rec.inline_calls)}")
    if rec.x64_status == "inlined":
        notes.append("x64:inlined")
    elif rec.x64_status == "eliminated":
        notes.append("x64:eliminated")
    elif rec.x64_status == "shared":
        notes.append(f"x64:icf({len(rec.x64_shared_with) + 1})")
    elif rec.x64_shared_with:
        notes.append(f"x64:icf-owner({len(rec.x64_shared_with) + 1})")
    return ", ".join(notes)


def _category_breakdown(analysis: az.ProgramAnalysis) -> List[Dict[str, Any]]:
    cats: Dict[str, Dict[str, Any]] = {}
    for cat in ("user", "stdlib", "prelude", "runtime"):
        cats[cat] = {
            "category": cat,
            "functions": 0,
            "specializations": 0,
            "wasm_bytes": 0,
            "x64_bytes": 0,
        }
    for rec in analysis.functions:
        row = cats.setdefault(
            rec.file_category,
            {
                "category": rec.file_category,
                "functions": 0,
                "specializations": 0,
                "wasm_bytes": 0,
                "x64_bytes": 0,
            },
        )
        row["functions"] += 1
        if rec.is_specialization:
            row["specializations"] += 1
        row["wasm_bytes"] += rec.wasm_bytes
        row["x64_bytes"] += rec.x64_unique_bytes

    total_w = analysis.total_wasm_code_bytes
    total_x = analysis.total_x64_bytes
    out = []
    for row in cats.values():
        if row["functions"] == 0:
            continue
        row["wasm_pct"] = round(_pct(row["wasm_bytes"], total_w), 2)
        row["x64_pct"] = round(_pct(row["x64_bytes"], total_x), 2)
        out.append(row)
    return out


def _expansion_summary(analysis: az.ProgramAnalysis) -> Dict[str, Any]:
    cf_funcs = [f for f in analysis.functions if f.const_for_count > 0]
    inl_callers = [f for f in analysis.functions if f.inline_calls]
    embed_attrs = [d for d in analysis.data_attributions if d.kind in ("embed_file", "embed_shader")]
    return {
        "generic_specializations": sum(1 for f in analysis.functions if f.is_specialization),
        "const_for_functions": len(cf_funcs),
        "const_for_loops": sum(f.const_for_count for f in cf_funcs),
        "const_for_iterations": sum(f.const_for_iterations for f in cf_funcs),
        "const_for_wasm_bytes": sum(f.wasm_bytes for f in cf_funcs),
        "const_for_x64_bytes": sum(f.x64_unique_bytes for f in cf_funcs),
        "inline_call_sites": sum(len(f.inline_calls) for f in inl_callers),
        "inlined_away_functions": len(analysis.inlined_functions),
        "embed_payload_count": len(embed_attrs),
        "embed_payload_bytes": sum(d.size for d in embed_attrs),
    }


def _build_fn_rows(analysis: az.ProgramAnalysis, wasm_only: bool) -> List[Dict[str, Any]]:
    total_w = analysis.total_wasm_code_bytes
    total_x = analysis.total_x64_bytes
    rows: List[Dict[str, Any]] = []
    for rec in analysis.functions:
        rows.append(
            {
                "wasm_index": rec.wasm_index,
                "name": rec.name,
                "display_name": rec.display_name,
                "source": rec.source,
                "display_source": rec.display_source,
                "file_category": rec.file_category,
                "line": rec.line,
                "wasm_bytes": rec.wasm_bytes,
                "wasm_pct": round(_pct(rec.wasm_bytes, total_w), 2),
                "wasm_insns": rec.wasm_insns,
                "x64_bytes": rec.x64_bytes,
                "x64_unique_bytes": rec.x64_unique_bytes,
                "x64_pct": round(_pct(rec.x64_unique_bytes, total_x), 2),
                "x64_status": rec.x64_status,
                "is_specialization": rec.is_specialization,
                "origin_name": rec.origin_name,
                "const_for_iterations": rec.const_for_iterations,
                "inline_call_count": len(rec.inline_calls),
                "notes": _fn_notes(rec),
            }
        )
    if wasm_only:
        rows.sort(key=lambda r: (-r["wasm_bytes"], r["display_name"], r["wasm_index"]))
    else:
        rows.sort(key=lambda r: (-r["x64_unique_bytes"], -r["wasm_bytes"], r["display_name"]))
    return rows


def _build_file_rows(analysis: az.ProgramAnalysis, wasm_only: bool) -> List[Dict[str, Any]]:
    total_w = analysis.total_wasm_code_bytes
    total_x = analysis.total_x64_bytes
    grouped: Dict[Tuple[str, str], Dict[str, Any]] = {}
    for rec in analysis.functions:
        key = (rec.file_category, rec.display_source)
        row = grouped.get(key)
        if row is None:
            row = {
                "file_category": rec.file_category,
                "display_source": rec.display_source,
                "source": rec.source,
                "functions": 0,
                "specializations": 0,
                "const_for_iterations": 0,
                "inline_call_count": 0,
                "wasm_bytes": 0,
                "x64_bytes": 0,
            }
            grouped[key] = row
        row["functions"] += 1
        if rec.is_specialization:
            row["specializations"] += 1
        row["const_for_iterations"] += rec.const_for_iterations
        row["inline_call_count"] += len(rec.inline_calls)
        row["wasm_bytes"] += rec.wasm_bytes
        row["x64_bytes"] += rec.x64_unique_bytes

    rows = list(grouped.values())
    for r in rows:
        r["wasm_pct"] = round(_pct(r["wasm_bytes"], total_w), 2)
        r["x64_pct"] = round(_pct(r["x64_bytes"], total_x), 2)
    if wasm_only:
        rows.sort(key=lambda r: (-r["wasm_bytes"], r["display_source"]))
    else:
        rows.sort(key=lambda r: (-r["x64_bytes"], -r["wasm_bytes"], r["display_source"]))
    return rows


def _build_origin_rows(analysis: az.ProgramAnalysis, wasm_only: bool) -> List[Dict[str, Any]]:
    total_w = analysis.total_wasm_code_bytes
    total_x = analysis.total_x64_bytes
    grouped: Dict[Tuple[str, str, int], Dict[str, Any]] = {}

    for rec in analysis.functions:
        if rec.is_specialization and rec.origin_name:
            orig_cat, orig_disp = az.classify_source(rec.origin_source, analysis.stdlib_dir)
            key = (rec.origin_name, orig_disp, rec.origin_line)
            orig_name = rec.origin_name
            orig_src = rec.origin_source
            orig_line = rec.origin_line
            is_generic = True
        else:
            orig_cat, orig_disp = rec.file_category, rec.display_source
            key = (rec.name, orig_disp, rec.line)
            orig_name = rec.name
            orig_src = rec.source
            orig_line = rec.line
            is_generic = False

        row = grouped.get(key)
        if row is None:
            row = {
                "origin_name": orig_name,
                "source": orig_src,
                "display_source": orig_disp,
                "file_category": orig_cat,
                "line": orig_line,
                "is_generic": is_generic,
                "functions": 0,
                "specializations": 0,
                "instances": [],
                "const_for_iterations": 0,
                "inline_call_count": 0,
                "wasm_bytes": 0,
                "x64_bytes": 0,
            }
            grouped[key] = row
        row["is_generic"] = row["is_generic"] or is_generic
        row["functions"] += 1
        if is_generic:
            row["specializations"] += 1
        row["instances"].append(rec.display_name)
        row["const_for_iterations"] += rec.const_for_iterations
        row["inline_call_count"] += len(rec.inline_calls)
        row["wasm_bytes"] += rec.wasm_bytes
        row["x64_bytes"] += rec.x64_unique_bytes

    rows = list(grouped.values())
    for r in rows:
        if r["functions"] > 1 and r["line"] > 0 and r["origin_name"].strip() != "block":
            r["is_generic"] = True
            r["specializations"] = max(r["specializations"], r["functions"])
        r["wasm_pct"] = round(_pct(r["wasm_bytes"], total_w), 2)
        r["x64_pct"] = round(_pct(r["x64_bytes"], total_x), 2)
    if wasm_only:
        rows.sort(key=lambda r: (-r["wasm_bytes"], -r["specializations"], r["origin_name"]))
    else:
        rows.sort(key=lambda r: (-r["x64_bytes"], -r["wasm_bytes"], -r["specializations"], r["origin_name"]))
    return rows


def _build_section_report(analysis: az.ProgramAnalysis) -> Dict[str, Any]:
    total_w = analysis.total_wasm_bytes
    wasm_sections = [
        {
            "id": s.id,
            "name": s.display_name,
            "payload_bytes": s.payload_size,
            "total_bytes": s.total_size,
            "wasm_pct": round(_pct(s.total_size, total_w), 2),
        }
        for s in analysis.wasm_module.sections
    ]
    wasm_sections.sort(key=lambda s: -s["total_bytes"])

    total_data = analysis.total_wasm_data_bytes
    data_rows = []
    for d in analysis.data_attributions:
        _, disp_src = az.classify_source(d.source, analysis.stdlib_dir) if d.source else ("", "")
        data_rows.append(
            {
                "kind": d.kind,
                "label": d.label,
                "binding": d.binding,
                "path": d.path,
                "source": d.source,
                "display_source": disp_src,
                "line": d.line,
                "segment_index": d.segment_index,
                "segment_offset": d.segment_offset,
                "bytes": d.size,
                "data_pct": round(_pct(d.size, total_data), 2),
                "wasm_pct": round(_pct(d.size, total_w), 2),
            }
        )
    data_rows.sort(key=lambda d: (-d["bytes"], d["segment_index"], d["segment_offset"]))

    elf_report: Optional[Dict[str, Any]] = None
    if analysis.elf is not None:
        elf = analysis.elf
        total_elf = elf.total_bytes
        segments = [
            {
                "index": seg.index,
                "perms": seg.perm_str,
                "vaddr": f"0x{seg.vaddr:x}",
                "offset": f"0x{seg.offset:x}",
                "filesz": seg.filesz,
                "memsz": seg.memsz,
                "elf_pct": round(_pct(seg.filesz, total_elf), 2),
            }
            for seg in elf.segments
        ]
        sections = [
            {
                "name": sec.name,
                "addr": f"0x{sec.addr:x}",
                "offset": f"0x{sec.offset:x}",
                "size": sec.size,
                "elf_pct": round(_pct(sec.size, total_elf), 2),
            }
            for sec in elf.sections
        ]
        import_x64 = sum(
            fc.unique_size
            for widx, fc in elf.func_map.items()
            if widx < analysis.wasm_module.import_func_count
        )
        defined_x64 = analysis.total_x64_bytes
        runtime_stub_bytes = max(0, elf.exec_size - defined_x64 - import_x64)
        elf_report = {
            "total_bytes": total_elf,
            "exec_bytes": elf.exec_size,
            "defined_funcs_x64_bytes": defined_x64,
            "import_thunks_x64_bytes": import_x64,
            "wtime_runtime_stubs_bytes": runtime_stub_bytes,
            "segments": segments,
            "sections": sections,
        }

    return {
        "wasm_sections": wasm_sections,
        "data_segments": data_rows,
        "elf": elf_report,
    }


def _render_header(analysis: az.ProgramAnalysis, wasm_only: bool, exp: Dict[str, Any]) -> List[str]:
    lines = [
        f"Bloat: {analysis.entry} ({analysis.opt})"
        + (" [wasm-only]" if wasm_only else "")
        + (f"  flags={' '.join(analysis.goosew_flags)}" if analysis.goosew_flags else "")
    ]
    if wasm_only:
        lines.append(
            f"  Wasm total: {analysis.total_wasm_bytes:,} B  "
            f"(code {analysis.total_wasm_code_bytes:,} B, data {analysis.total_wasm_data_bytes:,} B)"
        )
    else:
        lines.append(
            f"  Wasm total: {analysis.total_wasm_bytes:,} B  "
            f"(code {analysis.total_wasm_code_bytes:,} B, data {analysis.total_wasm_data_bytes:,} B)  |  "
            f"AOT x64 code: {analysis.total_x64_bytes:,} B  |  "
            f"ELF total: {analysis.total_elf_bytes:,} B"
        )
    lines.append(
        f"  Functions: {len(analysis.functions)} defined "
        f"(+{analysis.wasm_module.import_func_count} imports, "
        f"{exp['generic_specializations']} generic specs, "
        f"{exp['inlined_away_functions']} inlined away)"
    )
    extra_parts = []
    if exp["const_for_loops"]:
        extra_parts.append(
            f"const for: {exp['const_for_loops']} loops ({exp['const_for_iterations']} iters)"
        )
    if exp["inline_call_sites"]:
        extra_parts.append(f"inline call sites: {exp['inline_call_sites']}")
    if exp["embed_payload_count"]:
        extra_parts.append(
            f"embedded assets: {exp['embed_payload_count']} ({exp['embed_payload_bytes']:,} B)"
        )
    if extra_parts:
        lines.append("  Expansions & data: " + "  |  ".join(extra_parts))
    return lines


def _slice_top(rows: List[Dict[str, Any]], top: int) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]]]:
    if top == 0 or len(rows) <= top:
        return rows, []
    return rows[:top], rows[top:]


def _render_text(
    analysis: az.ProgramAnalysis,
    group_by: str,
    top: int,
    wasm_only: bool,
) -> str:
    exp = _expansion_summary(analysis)
    cats = _category_breakdown(analysis)
    lines = _render_header(analysis, wasm_only, exp)

    if group_by == "fn":
        rows = _build_fn_rows(analysis, wasm_only)
        shown, rest = _slice_top(rows, top)
        lines.append("")
        if wasm_only:
            lines.append(
                f"{'#':>3s}  {'Wasm B':>9s}  {'Wasm%':>6s}  {'Function':<34s}  {'Location':<28s}  Notes"
            )
            lines.append("-" * 105)
            for idx, r in enumerate(shown, 1):
                loc = f"{r['display_source']}:{r['line']}" if r["line"] else r["display_source"]
                lines.append(
                    f"{idx:>3d}  {r['wasm_bytes']:>9,d}  {r['wasm_pct']:>5.1f}%  "
                    f"{r['display_name']:<34s}  {loc:<28s}  {r['notes']}"
                )
        else:
            lines.append(
                f"{'#':>3s}  {'Wasm B':>9s}  {'Wasm%':>6s}  {'x64 B':>9s}  {'x64%':>6s}  "
                f"{'Function':<32s}  {'Location':<26s}  Notes"
            )
            lines.append("-" * 122)
            for idx, r in enumerate(shown, 1):
                loc = f"{r['display_source']}:{r['line']}" if r["line"] else r["display_source"]
                x64_s = (
                    f"{r['x64_unique_bytes']:,}"
                    if r["x64_unique_bytes"] > 0
                    else r["x64_status"]
                )
                lines.append(
                    f"{idx:>3d}  {r['wasm_bytes']:>9,d}  {r['wasm_pct']:>5.1f}%  "
                    f"{x64_s:>9s}  {r['x64_pct']:>5.1f}%  "
                    f"{r['display_name']:<32s}  {loc:<26s}  {r['notes']}"
                )
        if rest:
            rem_w = sum(r["wasm_bytes"] for r in rest)
            rem_x = sum(r["x64_unique_bytes"] for r in rest)
            extra_x = "" if wasm_only else f", {rem_x:,} B x64"
            lines.append(f"  ... and {len(rest)} more functions ({rem_w:,} B wasm{extra_x})")

    elif group_by == "file":
        lines.append("")
        lines.append("Category breakdown (user vs stdlib vs prelude vs runtime):")
        if wasm_only:
            lines.append(f"  {'Category':<10s}  {'Funcs':>5s}  {'Specs':>5s}  {'Wasm B':>9s}  {'Wasm%':>6s}")
            for c in cats:
                lines.append(
                    f"  {c['category']:<10s}  {c['functions']:>5d}  {c['specializations']:>5d}  "
                    f"{c['wasm_bytes']:>9,d}  {c['wasm_pct']:>5.1f}%"
                )
        else:
            lines.append(
                f"  {'Category':<10s}  {'Funcs':>5s}  {'Specs':>5s}  "
                f"{'Wasm B':>9s}  {'Wasm%':>6s}  {'x64 B':>9s}  {'x64%':>6s}"
            )
            for c in cats:
                lines.append(
                    f"  {c['category']:<10s}  {c['functions']:>5d}  {c['specializations']:>5d}  "
                    f"{c['wasm_bytes']:>9,d}  {c['wasm_pct']:>5.1f}%  "
                    f"{c['x64_bytes']:>9,d}  {c['x64_pct']:>5.1f}%"
                )

        rows = _build_file_rows(analysis, wasm_only)
        shown, rest = _slice_top(rows, top)
        lines.append("")
        if wasm_only:
            lines.append(
                f"{'#':>3s}  {'Wasm B':>9s}  {'Wasm%':>6s}  {'Funcs':>5s}  {'Specs':>5s}  {'Kind':<8s}  File"
            )
            lines.append("-" * 88)
            for idx, r in enumerate(shown, 1):
                lines.append(
                    f"{idx:>3d}  {r['wasm_bytes']:>9,d}  {r['wasm_pct']:>5.1f}%  "
                    f"{r['functions']:>5d}  {r['specializations']:>5d}  "
                    f"[{r['file_category']:<7s}]  {r['display_source']}"
                )
        else:
            lines.append(
                f"{'#':>3s}  {'Wasm B':>9s}  {'Wasm%':>6s}  {'x64 B':>9s}  {'x64%':>6s}  "
                f"{'Funcs':>5s}  {'Specs':>5s}  {'Kind':<9s}  File"
            )
            lines.append("-" * 108)
            for idx, r in enumerate(shown, 1):
                lines.append(
                    f"{idx:>3d}  {r['wasm_bytes']:>9,d}  {r['wasm_pct']:>5.1f}%  "
                    f"{r['x64_bytes']:>9,d}  {r['x64_pct']:>5.1f}%  "
                    f"{r['functions']:>5d}  {r['specializations']:>5d}  "
                    f"[{r['file_category']:<7s}]  {r['display_source']}"
                )
        if rest:
            rem_w = sum(r["wasm_bytes"] for r in rest)
            rem_x = sum(r["x64_bytes"] for r in rest)
            extra_x = "" if wasm_only else f", {rem_x:,} B x64"
            lines.append(f"  ... and {len(rest)} more files ({rem_w:,} B wasm{extra_x})")

    elif group_by == "origin":
        rows = _build_origin_rows(analysis, wasm_only)
        shown, rest = _slice_top(rows, top)
        lines.append("")
        if wasm_only:
            lines.append(
                f"{'#':>3s}  {'Wasm B':>9s}  {'Wasm%':>6s}  {'Specs':>5s}  "
                f"{'Origin':<30s}  {'Location':<26s}  Instantiations / Notes"
            )
            lines.append("-" * 116)
            for idx, r in enumerate(shown, 1):
                loc = f"{r['display_source']}:{r['line']}" if r["line"] else r["display_source"]
                notes = _origin_notes(r)
                lines.append(
                    f"{idx:>3d}  {r['wasm_bytes']:>9,d}  {r['wasm_pct']:>5.1f}%  "
                    f"{r['specializations']:>5d}  {r['origin_name']:<30s}  {loc:<26s}  {notes}"
                )
        else:
            lines.append(
                f"{'#':>3s}  {'Wasm B':>9s}  {'Wasm%':>6s}  {'x64 B':>9s}  {'x64%':>6s}  "
                f"{'Specs':>5s}  {'Origin':<28s}  {'Location':<24s}  Instantiations / Notes"
            )
            lines.append("-" * 130)
            for idx, r in enumerate(shown, 1):
                loc = f"{r['display_source']}:{r['line']}" if r["line"] else r["display_source"]
                notes = _origin_notes(r)
                lines.append(
                    f"{idx:>3d}  {r['wasm_bytes']:>9,d}  {r['wasm_pct']:>5.1f}%  "
                    f"{r['x64_bytes']:>9,d}  {r['x64_pct']:>5.1f}%  "
                    f"{r['specializations']:>5d}  {r['origin_name']:<28s}  {loc:<24s}  {notes}"
                )
        if rest:
            rem_w = sum(r["wasm_bytes"] for r in rest)
            rem_x = sum(r["x64_bytes"] for r in rest)
            extra_x = "" if wasm_only else f", {rem_x:,} B x64"
            lines.append(f"  ... and {len(rest)} more origins ({rem_w:,} B wasm{extra_x})")

        # Dedicated generic monomorphization summary if any generics were instantiated
        generics = [r for r in rows if r["is_generic"]]
        if generics:
            gen_w = sum(r["wasm_bytes"] for r in generics)
            gen_x = sum(r["x64_bytes"] for r in generics)
            gen_specs = sum(r["specializations"] for r in generics)
            lines.append("")
            lines.append(
                f"Generic monomorphization total: {len(generics)} generic origins, "
                f"{gen_specs} specializations, {gen_w:,} B wasm ({_pct(gen_w, analysis.total_wasm_code_bytes):.1f}%)"
                + (
                    ""
                    if wasm_only
                    else f", {gen_x:,} B x64 ({_pct(gen_x, analysis.total_x64_bytes):.1f}%)"
                )
            )

    elif group_by == "section":
        sec_rep = _build_section_report(analysis)
        lines.append("")
        lines.append("Wasm sections:")
        lines.append(f"  {'ID':>3s}  {'Section':<18s}  {'Payload B':>10s}  {'Total B':>10s}  {'Wasm%':>6s}")
        lines.append("  " + "-" * 55)
        for s in sec_rep["wasm_sections"]:
            lines.append(
                f"  {s['id']:>3d}  {s['name']:<18s}  {s['payload_bytes']:>10,d}  "
                f"{s['total_bytes']:>10,d}  {s['wasm_pct']:>5.1f}%"
            )

        data_rows = sec_rep["data_segments"]
        shown_d, rest_d = _slice_top(data_rows, top)
        lines.append("")
        lines.append("Wasm data segments & embedded payloads:")
        if not shown_d:
            lines.append("  <no data segments>")
        else:
            lines.append(
                f"  {'Seg':>4s}  {'Offset':>8s}  {'Bytes':>10s}  {'Data%':>6s}  {'Kind':<12s}  Attribution"
            )
            lines.append("  " + "-" * 96)
            for d in shown_d:
                loc = f" ({d['display_source']}:{d['line']})" if d["display_source"] and d["line"] else ""
                off_s = "-" if d["kind"] == "static_data" else str(d["segment_offset"])
                lines.append(
                    f"  {d['segment_index']:>4d}  {off_s:>8s}  {d['bytes']:>10,d}  "
                    f"{d['data_pct']:>5.1f}%  {d['kind']:<12s}  {d['label']}{loc}"
                )
            if rest_d:
                rem_b = sum(d["bytes"] for d in rest_d)
                lines.append(f"  ... and {len(rest_d)} more data entries ({rem_b:,} B)")

        if sec_rep["elf"] is not None:
            elf = sec_rep["elf"]
            lines.append("")
            lines.append("ELF layout:")
            lines.append(
                f"  Total ELF: {elf['total_bytes']:,} B  |  "
                f"Exec PT_LOAD: {elf['exec_bytes']:,} B  "
                f"(compiled funcs {elf['defined_funcs_x64_bytes']:,} B, "
                f"import thunks {elf['import_thunks_x64_bytes']:,} B, "
                f"wtime runtime/stubs {elf['wtime_runtime_stubs_bytes']:,} B)"
            )
            lines.append(f"  {'PHDR':>4s}  {'Perm':<5s}  {'VirtAddr':<12s}  {'FileSz':>10s}  {'MemSz':>10s}  {'ELF%':>6s}")
            for seg in elf["segments"]:
                lines.append(
                    f"  {seg['index']:>4d}  {seg['perms']:<5s}  {seg['vaddr']:<12s}  "
                    f"{seg['filesz']:>10,d}  {seg['memsz']:>10,d}  {seg['elf_pct']:>5.1f}%"
                )
            if elf["sections"]:
                lines.append("  ELF sections:")
                for sec in elf["sections"]:
                    lines.append(
                        f"    {sec['name']:<16s}  {sec['size']:>10,d} B ({sec['elf_pct']:>5.1f}%)"
                    )

    return "\n".join(lines) + "\n"


def _origin_notes(row: Dict[str, Any]) -> str:
    parts: List[str] = []
    if row["is_generic"]:
        insts = row["instances"]
        preview = ", ".join(insts[:4])
        if len(insts) > 4:
            preview += f", +{len(insts) - 4} more"
        parts.append(f"generic: {preview}")
    if row["const_for_iterations"]:
        parts.append(f"const-for x{row['const_for_iterations']}")
    if row["inline_call_count"]:
        parts.append(f"inline x{row['inline_call_count']}")
    return "; ".join(parts)


def main(argv: Optional[Sequence[str]] = None) -> int:
    try:
        args = _parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2

    try:
        analysis = az.compile_and_analyze(
            args.entry,
            opt=args.opt,
            goosew_flags=args.goosew_flag,
            need_ir=True,
            need_aot=not args.wasm_only,
            need_wasm_disasm=False,
            need_x64_disasm=False,
        )

        if args.json:
            exp = _expansion_summary(analysis)
            cats = _category_breakdown(analysis)
            sec_rep = _build_section_report(analysis)
            if args.group_by == "fn":
                rows = _build_fn_rows(analysis, args.wasm_only)
            elif args.group_by == "file":
                rows = _build_file_rows(analysis, args.wasm_only)
            elif args.group_by == "origin":
                rows = _build_origin_rows(analysis, args.wasm_only)
            else:
                rows = sec_rep["wasm_sections"]
            if args.top > 0 and args.group_by != "section":
                rows = rows[: args.top]

            payload: Dict[str, Any] = {
                "entry": analysis.entry,
                "opt": analysis.opt,
                "wasm_only": args.wasm_only,
                "group_by": args.group_by,
                "summary": {
                    "total_wasm_bytes": analysis.total_wasm_bytes,
                    "wasm_code_bytes": analysis.total_wasm_code_bytes,
                    "wasm_data_bytes": analysis.total_wasm_data_bytes,
                    "total_x64_bytes": 0 if args.wasm_only else analysis.total_x64_bytes,
                    "total_elf_bytes": 0 if args.wasm_only else analysis.total_elf_bytes,
                    "import_func_count": analysis.wasm_module.import_func_count,
                    "defined_func_count": len(analysis.functions),
                    "inlined_away_func_count": len(analysis.inlined_functions),
                    "data_segment_count": len(analysis.wasm_module.data_segments),
                },
                "expansions": exp,
                "categories": cats,
                "rows": rows,
                "sections": sec_rep,
            }
            print(json.dumps(payload, indent=2))
            return 0

        print(_render_text(analysis, args.group_by, args.top, args.wasm_only), end="")
        return 0
    except (FileNotFoundError, az.CompileError, wd.WasmDecodeError, RuntimeError) as exc:
        print(f"goose-tools bloat: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
