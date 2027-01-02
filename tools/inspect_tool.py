"""CLI implementation for `goose-tools inspect`.

Source-mapped view and diff of Goose IR (`goosew --dump-ir`), Wasm bytecode
(`--wasm-names --wasm-stats`), and `wtime-aot` native x64 machine code
(`wtime-aot --backend x64 --function-map` + `objdump`).
"""

from __future__ import annotations

import os
import sys

# Avoid shadowing Python's stdlib `inspect` module when invoked directly as a script.
_SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
_REPO_ROOT = os.path.dirname(_SCRIPT_DIR)
sys.path[:] = [p for p in sys.path if os.path.abspath(p or ".") != _SCRIPT_DIR]
if _REPO_ROOT not in sys.path:
    sys.path.append(_REPO_ROOT)

import argparse
import difflib
import json
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

from tools import analyze as az
from tools import wasm_decode as wd


USAGE_EPILOG = """examples:
  goose-tools inspect main.goose
  goose-tools inspect --wasm --asm --fn scale_sum main.goose
  goose-tools inspect --ir --fn sum_fields main.goose
  goose-tools inspect --diff-opt --fn work main.goose
  goose-tools inspect --diff after.goose --wasm --asm before.goose
  goose-tools inspect --json main.goose
"""


def _parse_args(argv: Sequence[str]) -> argparse.Namespace:
    norm = az.normalize_cli_argv(argv, {"--opt", "--goosew-flag", "--fn", "--diff"})
    parser = argparse.ArgumentParser(
        prog="goose-tools inspect",
        description="Inspect Goose IR, Wasm bytecode, and wtime-aot x64 machine code.",
        epilog=USAGE_EPILOG,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("entry", help="Entry .goose source file")
    parser.add_argument("--ir", action="store_true", help="Show source-mapped Goose IR")
    parser.add_argument("--wasm", action="store_true", help="Show Wasm bytecode disassembly and histogram")
    parser.add_argument("--asm", action="store_true", help="Show wtime-aot x64 disassembly")
    parser.add_argument(
        "--fn",
        action="append",
        default=[],
        metavar="NAME",
        help="Filter functions by name (exact or substring; repeatable)",
    )
    parser.add_argument(
        "--opt",
        default="-O2",
        choices=("-O0", "-O2", "O0", "O2"),
        help="Compiler optimization level (default: -O2)",
    )
    parser.add_argument(
        "--diff-opt",
        action="store_true",
        help="Compare -O0 vs -O2 on ENTRY.goose",
    )
    parser.add_argument(
        "--diff",
        metavar="OTHER.goose",
        default=None,
        help="Compare ENTRY.goose against OTHER.goose at --opt",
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
    if args.diff_opt and args.diff is not None:
        parser.error("--diff-opt cannot be combined with --diff")
    return args


def _source_line(path: str, line: int) -> str:
    if not path or line <= 0 or path == "prelude":
        return ""
    try:
        lines = Path(path).read_text(encoding="utf-8", errors="replace").splitlines()
        if 1 <= line <= len(lines):
            return lines[line - 1].rstrip()
    except OSError:
        return ""
    return ""


def _fn_notes(rec: az.FunctionRecord) -> str:
    notes: List[str] = []
    if rec.is_inlined_away:
        notes.append("inlined-in-wasm")
    elif rec.is_runtime_helper:
        notes.append("runtime-helper")
    if rec.is_specialization and rec.origin_name:
        notes.append(f"from {rec.origin_name}<...>")
    if rec.const_for_count:
        notes.append(f"const-for x{rec.const_for_iterations}")
    if rec.inline_calls:
        notes.append(f"inline-calls={len(rec.inline_calls)}")
    if rec.x64_status == "inlined" and not rec.is_inlined_away:
        notes.append("x64:inlined")
    elif rec.x64_status == "eliminated":
        notes.append("x64:eliminated")
    elif rec.x64_status == "shared":
        notes.append(f"x64:icf({len(rec.x64_shared_with) + 1})")
    elif rec.x64_shared_with:
        notes.append(f"x64:icf-owner({len(rec.x64_shared_with) + 1})")
    return ", ".join(notes)


def _select_functions(
    analysis: az.ProgramAnalysis, fn_filters: Sequence[str]
) -> Tuple[List[az.FunctionRecord], List[az.FunctionRecord]]:
    if not fn_filters:
        return list(analysis.functions), []
    emitted = [f for f in analysis.functions if az.match_function_filter(f, fn_filters)]
    inlined = [f for f in analysis.inlined_functions if az.match_function_filter(f, fn_filters)]
    return emitted, inlined


def _record_to_json(
    rec: az.FunctionRecord,
    *,
    include_ir: bool,
    include_wasm: bool,
    include_asm: bool,
) -> Dict[str, Any]:
    obj: Dict[str, Any] = {
        "wasm_index": rec.wasm_index,
        "name": rec.name,
        "display_name": rec.display_name,
        "source": rec.source,
        "display_source": rec.display_source,
        "file_category": rec.file_category,
        "line": rec.line,
        "wasm_bytes": rec.wasm_bytes,
        "wasm_encoded_bytes": rec.wasm_encoded_bytes,
        "wasm_insns": rec.wasm_insns,
        "wasm_locals": rec.wasm_locals,
        "wasm_params": list(rec.wasm_params),
        "wasm_results": list(rec.wasm_results),
        "wasm_histogram": rec.wasm_histogram,
        "x64_bytes": rec.x64_bytes,
        "x64_unique_bytes": rec.x64_unique_bytes,
        "x64_insns": rec.x64_insns,
        "x64_addr": f"0x{rec.x64_addr:x}" if rec.x64_addr else None,
        "x64_status": rec.x64_status,
        "x64_shared_with": list(rec.x64_shared_with),
        "is_runtime_helper": rec.is_runtime_helper,
        "is_inlined_away": rec.is_inlined_away,
        "is_inline": rec.is_inline,
        "is_specialization": rec.is_specialization,
        "origin": (
            {
                "name": rec.origin_name,
                "source": rec.origin_source,
                "line": rec.origin_line,
                "type_args": list(rec.type_args),
            }
            if rec.is_specialization
            else None
        ),
        "expansions": {
            "ir_nodes": rec.ir_node_count,
            "const_for_count": rec.const_for_count,
            "const_for_iterations": rec.const_for_iterations,
            "const_for_nodes": rec.const_for_nodes,
            "inline_calls": list(rec.inline_calls),
        },
    }
    if include_ir:
        obj["ir"] = rec.ir_text
    if include_wasm:
        obj["wasm_disasm"] = rec.wasm_disasm
    if include_asm:
        obj["x64_disasm"] = list(rec.x64_disasm)
    return obj


def _analysis_summary_dict(a: az.ProgramAnalysis) -> Dict[str, Any]:
    return {
        "entry": a.entry,
        "opt": a.opt,
        "goosew_flags": list(a.goosew_flags),
        "total_wasm_bytes": a.total_wasm_bytes,
        "wasm_code_bytes": a.total_wasm_code_bytes,
        "wasm_data_bytes": a.total_wasm_data_bytes,
        "total_x64_bytes": a.total_x64_bytes,
        "total_elf_bytes": a.total_elf_bytes,
        "import_func_count": a.wasm_module.import_func_count,
        "defined_func_count": len(a.functions),
        "inlined_away_func_count": len(a.inlined_functions),
        "specialization_count": sum(1 for f in a.functions if f.is_specialization),
        "data_segment_count": len(a.wasm_module.data_segments),
    }


def _render_single_text(
    analysis: az.ProgramAnalysis,
    *,
    show_ir: bool,
    show_wasm: bool,
    show_asm: bool,
    default_mode: bool,
    fn_filters: Sequence[str],
) -> str:
    lines: List[str] = []
    emitted, inlined = _select_functions(analysis, fn_filters)

    lines.append(
        f"Inspect: {analysis.entry} ({analysis.opt})"
        + (f"  flags={' '.join(analysis.goosew_flags)}" if analysis.goosew_flags else "")
    )
    lines.append(
        f"  Wasm: {analysis.total_wasm_bytes:,} B "
        f"(code {analysis.total_wasm_code_bytes:,} B, data {analysis.total_wasm_data_bytes:,} B)  |  "
        f"x64 code: {analysis.total_x64_bytes:,} B  |  "
        f"ELF: {analysis.total_elf_bytes:,} B"
    )
    lines.append(
        f"  Functions: {len(analysis.functions)} defined "
        f"(+{analysis.wasm_module.import_func_count} imports, "
        f"{len(analysis.inlined_functions)} inlined away, "
        f"{sum(1 for f in analysis.functions if f.is_specialization)} generic specializations)"
    )

    if fn_filters and not emitted and not inlined:
        lines.append(f"\nNo functions matched filter: {', '.join(fn_filters)}")
        return "\n".join(lines) + "\n"

    # Per-function summary table
    all_rows = emitted + inlined
    lines.append("")
    lines.append(
        f"{'Wasm#':>5s}  {'Wasm B':>7s}  {'W-Insn':>6s}  {'x64 B':>7s}  {'x64-I':>5s}  "
        f"{'Function':<32s}  {'Location':<28s}  Notes"
    )
    lines.append("-" * 116)
    for rec in all_rows:
        widx_s = str(rec.wasm_index) if rec.wasm_index >= 0 else "-"
        x64_s = (
            f"{rec.x64_bytes:,}"
            if rec.x64_bytes > 0
            else (rec.x64_status if rec.x64_status != "none" else "-")
        )
        x64i_s = (
            str(rec.x64_insns)
            if rec.x64_insns is not None and rec.x64_insns > 0
            else "-"
        )
        loc = f"{rec.display_source}:{rec.line}" if rec.line else rec.display_source
        notes = _fn_notes(rec)
        lines.append(
            f"{widx_s:>5s}  {rec.wasm_bytes:>7,d}  {rec.wasm_insns:>6,d}  {x64_s:>7s}  {x64i_s:>5s}  "
            f"{rec.display_name:<32s}  {loc:<28s}  {notes}"
        )

    # Detailed views per function
    want_detail = show_ir or show_wasm or show_asm or (default_mode and bool(fn_filters))
    if want_detail:
        detail_ir = show_ir
        detail_wasm = show_wasm or (default_mode and bool(fn_filters))
        detail_asm = show_asm or (default_mode and bool(fn_filters))
        for rec in all_rows:
            lines.append("")
            loc = f"{rec.display_source}:{rec.line}" if rec.line else rec.display_source
            header = f"=== {rec.display_name} ({loc})"
            if rec.wasm_index >= 0:
                header += f"  [wasm#{rec.wasm_index}, {rec.wasm_bytes} B wasm, {rec.x64_bytes} B x64"
                if rec.x64_addr:
                    header += f" @ 0x{rec.x64_addr:x}"
                header += "]"
            else:
                header += "  [inlined away in Wasm]"
            header += " ==="
            lines.append(header)

            src_line = _source_line(rec.source, rec.line)
            if src_line:
                lines.append(f"  source: {src_line}")
            if rec.is_specialization and rec.origin_name:
                _, orig_disp = az.classify_source(rec.origin_source, analysis.stdlib_dir)
                lines.append(
                    f"  origin: {rec.origin_name} ({orig_disp}:{rec.origin_line})"
                    + (f"  args=<{', '.join(rec.type_args)}>" if rec.type_args else "")
                )
            if rec.const_for_count or rec.inline_calls:
                parts = []
                if rec.const_for_count:
                    parts.append(
                        f"const for: {rec.const_for_count} loop(s), "
                        f"{rec.const_for_iterations} unrolled iterations ({rec.const_for_nodes} IR nodes)"
                    )
                if rec.inline_calls:
                    parts.append(
                        f"inline calls ({len(rec.inline_calls)}): {', '.join(sorted(set(rec.inline_calls)))}"
                    )
                lines.append("  expansions: " + "; ".join(parts))

            if detail_ir:
                lines.append("--- Goose IR ---")
                lines.append(rec.ir_text if rec.ir_text else "  <no IR available for synthetic/runtime function>")

            if detail_wasm:
                lines.append("--- Wasm Bytecode ---")
                if rec.is_inlined_away:
                    lines.append("  <function was inlined/eliminated before Wasm emission>")
                else:
                    hist_s = ", ".join(f"{k}={v}" for k, v in rec.wasm_histogram.items())
                    lines.append(
                        f"  body={rec.wasm_bytes} B (encoded={rec.wasm_encoded_bytes} B), "
                        f"insns={rec.wasm_insns}, locals={rec.wasm_locals}"
                        + (f"  [{hist_s}]" if hist_s else "")
                    )
                    if rec.wasm_disasm:
                        lines.append(rec.wasm_disasm)

            if detail_asm:
                lines.append("--- AOT x64 Machine Code ---")
                if rec.x64_disasm:
                    shared_note = ""
                    if rec.x64_shared_with:
                        shared_note = f" (ICF shared with wasm#{list(rec.x64_shared_with)})"
                    lines.append(
                        f"  addr=0x{rec.x64_addr:x}, size={rec.x64_bytes} B, "
                        f"insns={rec.x64_insns}{shared_note}"
                    )
                    lines.extend(rec.x64_disasm)
                else:
                    lines.append(f"  <no dedicated x64 body: status={rec.x64_status}>")

    return "\n".join(lines) + "\n"


# ---------------------------------------------------------------------------
# Diff mode (--diff-opt and --diff OTHER.goose)
# ---------------------------------------------------------------------------


def _canonical_user_source(rec: az.FunctionRecord, entry_norm: str) -> Optional[str]:
    if rec.file_category == "user" and rec.source and rec.source != "prelude":
        try:
            rec_norm = str(Path(rec.source).resolve())
            if rec_norm != entry_norm:
                return rec_norm
        except OSError:
            pass
    return None


def _diff_source_key(
    rec: az.FunctionRecord, entry_norm: str, shared_canon: set
) -> Tuple[str, str]:
    """Return (pairing_key, short_display_label) for a function's source file.

    Shared canonical user dependencies (imported from different depths by before/after)
    pair by canonical path first; separate checkouts fall back to entry-relative path.
    """
    if rec.file_category == "user" and rec.source and rec.source != "prelude":
        try:
            rec_norm = str(Path(rec.source).resolve())
            if rec_norm == entry_norm:
                return "<entry>", "<entry>"
            if rec_norm in shared_canon:
                return rec_norm, rec.display_source or Path(rec_norm).name
            rel = Path(os.path.relpath(rec_norm, str(Path(entry_norm).parent))).as_posix()
            return rel, rel
        except (OSError, ValueError):
            pass
    return rec.display_source, rec.display_source


def _diff_sig_key(rec: az.FunctionRecord) -> str:
    """Concrete signature key used to pair same-named overloads independently of declaration order."""
    if rec.ir_type_sig:
        return rec.ir_type_sig
    if rec.wasm_params or rec.wasm_results:
        return f"({', '.join(rec.wasm_params)}) -> ({', '.join(rec.wasm_results)})"
    return ""


def _pair_functions(
    before: az.ProgramAnalysis,
    after: az.ProgramAnalysis,
    fn_filters: Sequence[str],
) -> List[Tuple[str, Optional[az.FunctionRecord], Optional[az.FunctionRecord]]]:
    b_emitted, b_inlined = _select_functions(before, fn_filters)
    a_emitted, a_inlined = _select_functions(after, fn_filters)
    b_list = b_emitted + b_inlined
    a_list = a_emitted + a_inlined

    try:
        b_entry_norm = str(Path(before.entry).resolve())
    except OSError:
        b_entry_norm = before.entry
    try:
        a_entry_norm = str(Path(after.entry).resolve())
    except OSError:
        a_entry_norm = after.entry

    b_canon = {p for r in b_list if (p := _canonical_user_source(r, b_entry_norm)) is not None}
    a_canon = {p for r in a_list if (p := _canonical_user_source(r, a_entry_norm)) is not None}
    shared_canon = b_canon & a_canon

    # Group by (display_name, file_category, source_key) preserving encounter order.
    b_groups: Dict[Tuple[str, str, str], List[az.FunctionRecord]] = {}
    a_groups: Dict[Tuple[str, str, str], List[az.FunctionRecord]] = {}
    group_source_label: Dict[Tuple[str, str, str], str] = {}
    group_order: List[Tuple[str, str, str]] = []
    seen_groups = set()
    for rec in b_list:
        skey, slbl = _diff_source_key(rec, b_entry_norm, shared_canon)
        gk = (rec.display_name, rec.file_category, skey)
        b_groups.setdefault(gk, []).append(rec)
        group_source_label.setdefault(gk, slbl)
        if gk not in seen_groups:
            seen_groups.add(gk)
            group_order.append(gk)
    for rec in a_list:
        skey, slbl = _diff_source_key(rec, a_entry_norm, shared_canon)
        gk = (rec.display_name, rec.file_category, skey)
        a_groups.setdefault(gk, []).append(rec)
        group_source_label.setdefault(gk, slbl)
        if gk not in seen_groups:
            seen_groups.add(gk)
            group_order.append(gk)

    raw_pairs: List[
        Tuple[Tuple[str, str, str], bool, Optional[az.FunctionRecord], Optional[az.FunctionRecord]]
    ] = []
    for gk in group_order:
        bl = list(b_groups.get(gk, []))
        al = list(a_groups.get(gk, []))
        matched_pairs: List[Tuple[Optional[az.FunctionRecord], Optional[az.FunctionRecord]]] = []

        # Phase 1: match by concrete signature (ir_type_sig or Wasm signature) before occurrence order.
        a_by_sig: Dict[str, List[int]] = {}
        for ai, ar in enumerate(al):
            sig = _diff_sig_key(ar)
            if sig:
                a_by_sig.setdefault(sig, []).append(ai)

        used_a = set()
        rem_b: List[az.FunctionRecord] = []
        for br in bl:
            sig = _diff_sig_key(br)
            cand_indices = a_by_sig.get(sig, []) if sig else []
            picked = None
            while cand_indices:
                ai = cand_indices.pop(0)
                if ai not in used_a:
                    picked = ai
                    break
            if picked is not None:
                used_a.add(picked)
                matched_pairs.append((br, al[picked]))
            else:
                rem_b.append(br)

        rem_a = [ar for ai, ar in enumerate(al) if ai not in used_a]

        # Phase 2: pair remaining unmatched records in the same group (e.g. single function whose signature changed).
        for i in range(max(len(rem_b), len(rem_a))):
            br = rem_b[i] if i < len(rem_b) else None
            ar = rem_a[i] if i < len(rem_a) else None
            matched_pairs.append((br, ar))

        in_group_multi = len(matched_pairs) > 1
        for br, ar in matched_pairs:
            raw_pairs.append((gk, in_group_multi, br, ar))

    # Disambiguate labels across the ENTIRE result list (both same-group overloads and cross-source duplicates).
    name_sources: Dict[str, set] = {}
    name_total: Dict[str, int] = {}
    for gk, _multi, br, ar in raw_pairs:
        rep = ar or br
        assert rep is not None
        name_sources.setdefault(rep.display_name, set()).add(gk[2])
        name_total[rep.display_name] = name_total.get(rep.display_name, 0) + 1

    global_label_counts: Dict[str, int] = {}
    pairs: List[Tuple[str, Optional[az.FunctionRecord], Optional[az.FunctionRecord]]] = []
    for gk, in_group_multi, br, ar in raw_pairs:
        rep = ar or br
        assert rep is not None
        lbl = rep.display_name
        if in_group_multi:
            sig = _diff_sig_key(rep)
            if sig:
                lbl = f"{lbl}{sig}"
        if len(name_sources.get(rep.display_name, set())) > 1:
            lbl = f"{lbl} [{group_source_label.get(gk, gk[2])}]"
        elif name_total.get(rep.display_name, 0) > 1 and not in_group_multi:
            sig = _diff_sig_key(rep)
            if sig:
                lbl = f"{lbl}{sig}"
        occ = global_label_counts.get(lbl, 0)
        global_label_counts[lbl] = occ + 1
        if occ > 0:
            lbl = f"{lbl} #{occ + 1}"
        pairs.append((lbl, br, ar))
    return pairs


def _unified_diff_lines(before_lines: Sequence[str], after_lines: Sequence[str], a_lbl: str, b_lbl: str) -> List[str]:
    if list(before_lines) == list(after_lines):
        return []
    return list(
        difflib.unified_diff(
            list(before_lines),
            list(after_lines),
            fromfile=a_lbl,
            tofile=b_lbl,
            lineterm="",
        )
    )


def _fmt_delta(delta: int) -> str:
    if delta == 0:
        return "0"
    return f"{delta:+,d}"


def _run_diff(args: argparse.Namespace) -> int:
    default_mode = not (args.ir or args.wasm or args.asm)
    want_ir = args.ir
    want_wasm = args.wasm or default_mode
    want_asm = args.asm or default_mode

    if args.diff_opt:
        before_entry, before_opt = args.entry, "-O0"
        after_entry, after_opt = args.entry, "-O2"
        before_lbl = f"{args.entry} (-O0)"
        after_lbl = f"{args.entry} (-O2)"
    else:
        before_entry, before_opt = args.entry, args.opt
        after_entry, after_opt = args.diff, args.opt
        before_lbl = f"{args.entry} ({args.opt})"
        after_lbl = f"{args.diff} ({args.opt})"

    before = az.compile_and_analyze(
        before_entry,
        opt=before_opt,
        goosew_flags=args.goosew_flag,
        need_ir=True,
        need_aot=True,
        need_wasm_disasm=want_wasm,
        need_x64_disasm=want_asm,
        fn_filters=args.fn,
    )
    after = az.compile_and_analyze(
        after_entry,
        opt=after_opt,
        goosew_flags=args.goosew_flag,
        need_ir=True,
        need_aot=True,
        need_wasm_disasm=want_wasm,
        need_x64_disasm=want_asm,
        fn_filters=args.fn,
    )

    pairs = _pair_functions(before, after, args.fn)
    diff_rows: List[Dict[str, Any]] = []
    for label, br, ar in pairs:
        bw = br.wasm_bytes if br else 0
        aw = ar.wasm_bytes if ar else 0
        bx = br.x64_bytes if br else 0
        ax = ar.x64_bytes if ar else 0
        b_ir_norm = az.normalize_ir_for_diff(br.ir_text) if br and br.ir_text else []
        a_ir_norm = az.normalize_ir_for_diff(ar.ir_text) if ar and ar.ir_text else []
        status = "unchanged"
        if br is None:
            status = "added"
        elif ar is None:
            status = "removed"
        elif (
            bw != aw
            or bx != ax
            or (want_wasm and br.wasm_disasm != ar.wasm_disasm)
            or (want_asm and br.x64_disasm != ar.x64_disasm)
            or (want_ir and b_ir_norm != a_ir_norm)
        ):
            status = "changed"

        ir_diff = (
            _unified_diff_lines(
                b_ir_norm,
                a_ir_norm,
                f"before/{label}.ir",
                f"after/{label}.ir",
            )
            if want_ir
            else []
        )
        wasm_diff = (
            _unified_diff_lines(
                br.wasm_disasm.splitlines() if br and br.wasm_disasm else [],
                ar.wasm_disasm.splitlines() if ar and ar.wasm_disasm else [],
                f"before/{label}.wat",
                f"after/{label}.wat",
            )
            if want_wasm
            else []
        )
        asm_diff = (
            _unified_diff_lines(
                list(br.x64_disasm) if br else [],
                list(ar.x64_disasm) if ar else [],
                f"before/{label}.s",
                f"after/{label}.s",
            )
            if want_asm
            else []
        )
        if status == "unchanged" and (ir_diff or wasm_diff or asm_diff):
            status = "changed"
        diff_rows.append(
            {
                "name": label,
                "status": status,
                "wasm_before": bw,
                "wasm_after": aw,
                "wasm_delta": aw - bw,
                "x64_before": bx,
                "x64_after": ax,
                "x64_delta": ax - bx,
                "ir_diff": ir_diff,
                "wasm_diff": wasm_diff,
                "asm_diff": asm_diff,
            }
        )

    diff_rows.sort(
        key=lambda r: (
            r["status"] == "unchanged",
            -(abs(r["x64_delta"]) + abs(r["wasm_delta"])),
            r["name"],
        )
    )

    summary_delta = {
        "wasm_bytes_delta": after.total_wasm_bytes - before.total_wasm_bytes,
        "wasm_code_bytes_delta": after.total_wasm_code_bytes - before.total_wasm_code_bytes,
        "wasm_data_bytes_delta": after.total_wasm_data_bytes - before.total_wasm_data_bytes,
        "x64_bytes_delta": after.total_x64_bytes - before.total_x64_bytes,
        "elf_bytes_delta": after.total_elf_bytes - before.total_elf_bytes,
        "defined_func_delta": len(after.functions) - len(before.functions),
    }

    if args.json:
        payload = {
            "mode": "diff-opt" if args.diff_opt else "diff",
            "before": _analysis_summary_dict(before),
            "after": _analysis_summary_dict(after),
            "delta": summary_delta,
            "functions": diff_rows,
        }
        print(json.dumps(payload, indent=2))
        return 0

    lines: List[str] = [
        f"Diff: {before_lbl} -> {after_lbl}",
        f"  Wasm: {before.total_wasm_bytes:,} B -> {after.total_wasm_bytes:,} B ({_fmt_delta(summary_delta['wasm_bytes_delta'])} B)  |  "
        f"x64 code: {before.total_x64_bytes:,} B -> {after.total_x64_bytes:,} B ({_fmt_delta(summary_delta['x64_bytes_delta'])} B)  |  "
        f"ELF: {before.total_elf_bytes:,} B -> {after.total_elf_bytes:,} B ({_fmt_delta(summary_delta['elf_bytes_delta'])} B)",
        "",
        f"{'Function':<34s}  {'Status':<9s}  {'Wasm B':>18s}  {'dWasm':>8s}  {'x64 B':>18s}  {'dx64':>8s}",
        "-" * 105,
    ]
    for r in diff_rows:
        w_pair = f"{r['wasm_before']:,} -> {r['wasm_after']:,}"
        x_pair = f"{r['x64_before']:,} -> {r['x64_after']:,}"
        lines.append(
            f"{r['name']:<34s}  {r['status']:<9s}  {w_pair:>18s}  {_fmt_delta(r['wasm_delta']):>8s}  "
            f"{x_pair:>18s}  {_fmt_delta(r['x64_delta']):>8s}"
        )

    # Emit unified diffs for changed/added/removed functions (or all matched when --fn is set)
    for r in diff_rows:
        if r["status"] == "unchanged":
            continue
        if not (r["ir_diff"] or r["wasm_diff"] or r["asm_diff"]):
            continue
        lines.append("")
        lines.append(
            f"=== {r['name']} ({r['status']}: wasm {_fmt_delta(r['wasm_delta'])} B, x64 {_fmt_delta(r['x64_delta'])} B) ==="
        )
        if r["ir_diff"]:
            lines.append("--- IR diff ---")
            lines.extend(r["ir_diff"])
        if r["wasm_diff"]:
            lines.append("--- Wasm diff ---")
            lines.extend(r["wasm_diff"])
        if r["asm_diff"]:
            lines.append("--- x64 diff ---")
            lines.extend(r["asm_diff"])

    print("\n".join(lines))
    return 0


def main(argv: Optional[Sequence[str]] = None) -> int:
    try:
        args = _parse_args(sys.argv[1:] if argv is None else argv)
    except SystemExit as exc:
        return int(exc.code) if isinstance(exc.code, int) else 2

    try:
        if args.diff_opt or args.diff is not None:
            return _run_diff(args)

        default_mode = not (args.ir or args.wasm or args.asm)
        need_wasm_disasm = args.wasm or (default_mode and bool(args.fn))
        need_x64_disasm = args.asm or (default_mode and bool(args.fn))

        analysis = az.compile_and_analyze(
            args.entry,
            opt=args.opt,
            goosew_flags=args.goosew_flag,
            need_ir=True,
            need_aot=True,
            need_wasm_disasm=need_wasm_disasm,
            need_x64_disasm=need_x64_disasm,
            fn_filters=args.fn,
        )

        if args.json:
            emitted, inlined = _select_functions(analysis, args.fn)
            include_ir = args.ir or default_mode
            include_wasm = args.wasm or default_mode
            include_asm = args.asm or default_mode
            payload = {
                "summary": _analysis_summary_dict(analysis),
                "functions": [
                    _record_to_json(
                        r,
                        include_ir=include_ir,
                        include_wasm=include_wasm,
                        include_asm=include_asm,
                    )
                    for r in emitted + inlined
                ],
                "sections": [
                    {
                        "id": s.id,
                        "name": s.display_name,
                        "payload_bytes": s.payload_size,
                        "total_bytes": s.total_size,
                    }
                    for s in analysis.wasm_module.sections
                ],
            }
            print(json.dumps(payload, indent=2))
            return 0

        print(
            _render_single_text(
                analysis,
                show_ir=args.ir,
                show_wasm=args.wasm,
                show_asm=args.asm,
                default_mode=default_mode,
                fn_filters=args.fn,
            ),
            end="",
        )
        return 0
    except (FileNotFoundError, az.CompileError, wd.WasmDecodeError, RuntimeError) as exc:
        print(f"goose-tools inspect: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
