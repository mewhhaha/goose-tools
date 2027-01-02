"""Verify performance gains on trusted Goose benchmarks with strict A/B gating.

This command compiles and EXECUTES your benchmark. Run only on trusted local
code with deterministic inputs and a printed checksum. Ordinary lint never
executes code.

Modes:
  Default (lint edits) : verify CLI performance edits on one standalone file.
  --compare-file A B   : compare two .goose source files directly.
  --patch FILE         : apply a unified diff in an isolated scratch copy.
  --compare-git REF    : compare git REF against working tree (or --head-ref).
  --compare-flags A B  : compare two goosew codegen flag strings on one target.
  --compare-goosew A B : compare two goosew compiler binaries on one target.
"""
import argparse
import hashlib
import io
from itertools import combinations
import json
import math
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tarfile
import tempfile
from typing import NamedTuple

if __package__:
    from . import samples as measure
else:
    import samples as measure


VALID_PROFILES = ("-O0", "-O1", "-O2")
DEFAULT_PROFILES = ("-O0", "-O2")

DISALLOWED_GOOSEW_FLAGS = frozenset({
    "-o", "--output",
    "--target",
    "-O0", "-O1", "-O2", "-O3", "-Os", "-Oz",
    "--run", "--runner",
    "--watch",
    "--check", "--parse", "--tokens", "--dump",
    "--version", "-h", "--help",
    "--daemon", "--no-daemon", "--daemon-status", "--daemon-stop",
    "--cache-dir",
    "--wasm-stats", "--wasm-deps",
    "--emit-runtime", "--c-split-dir", "--c-units",
    "--header", "--shared", "--standalone",
    "--error-format", "--color",
    "--stdlib",
})

BOOLEAN_GOOSEW_FLAGS = frozenset({
    "--wasm-memory64",
    "--portable", "--wasm-portable", "--wasm-multi-memory",
    "--wasm-custom-page-sizes",
    "--wasm-sparse-stacks",
    "--wasm-fixed-regions",
    "--wasm-outline",
    "--wasm-bundled-host",
    "--wasm-word-views",
    "--wasm-debug-map",
    "--wasm-names",
    "--unsafe-no-index-checks",
    "--reachable-program",
    "--debug",
})

SKIP_SCAN_DIRS = frozenset({".git", ".hg", ".svn", "__pycache__", "node_modules"})


def digest(data):
    return hashlib.sha256(data).hexdigest()


def tree_digest(root):
    """Canonical SHA-256 over all regular files and symlinks in a staged source tree."""
    h = hashlib.sha256()
    root = Path(root).resolve()
    entries = sorted(
        (p.relative_to(root).as_posix(), p)
        for p in root.rglob("*")
        if p.is_symlink() or p.is_file()
    )
    for rel, path in entries:
        h.update(rel.encode("utf-8"))
        h.update(b"\0")
        if path.is_symlink():
            h.update(b"symlink:")
            h.update(os.readlink(path).encode("utf-8", errors="surrogateescape"))
        else:
            h.update(b"file:")
            h.update(digest(path.read_bytes()).encode("ascii"))
        h.update(b"\n")
    return h.hexdigest()


def parse_profiles(raw):
    parts = [p.strip() for p in raw.split(",")]
    if not raw.strip() or any(not p for p in parts):
        raise ValueError("--profiles must be a comma-separated list of -O0, -O1, -O2")
    seen = []
    for p in parts:
        if p not in VALID_PROFILES:
            raise ValueError(f"unsupported profile {p!r}; expected one of {', '.join(VALID_PROFILES)}")
        if p in seen:
            raise ValueError(f"duplicate profile {p!r} in --profiles")
        seen.append(p)
    return tuple(seen)


def parse_goosew_flags(raw):
    """Parse and validate a goosew flag string without output/control redirects."""
    if not raw or not raw.strip():
        return ()
    try:
        tokens = shlex.split(raw)
    except ValueError as err:
        raise ValueError(f"invalid flag syntax: {err}") from err
    expects_value = False
    for tok in tokens:
        if tok in ("-", "--"):
            raise ValueError(f"disallowed goosew flag token {tok!r}")
        if tok.startswith("-"):
            name = tok.split("=", 1)[0]
            if (name in DISALLOWED_GOOSEW_FLAGS or
                    name.startswith("-o") or
                    name.startswith("-O")):
                raise ValueError(f"disallowed goosew flag {name!r}")
            expects_value = ("=" not in tok) and (name not in BOOLEAN_GOOSEW_FLAGS)
        else:
            if not expects_value:
                raise ValueError(f"unexpected positional argument {tok!r} in goosew flags")
            expects_value = False
    return tuple(tokens)


def parse_run_args(raw):
    if not raw:
        return ()
    try:
        return tuple(shlex.split(raw))
    except ValueError as err:
        raise ValueError(f"invalid --args syntax: {err}") from err


def resolve_compiler(spec):
    if not spec or not spec.strip():
        raise ValueError("compiler binary path must be nonempty")
    candidate = Path(spec)
    if "/" not in spec and not candidate.exists():
        found = shutil.which(spec)
        if not found:
            raise ValueError(f"compiler binary not found: {spec}")
        candidate = Path(found)
    try:
        resolved = candidate.resolve(strict=True)
    except OSError as err:
        raise ValueError(f"compiler binary not found: {spec}") from err
    if not resolved.is_file() or not os.access(resolved, os.X_OK):
        raise ValueError(f"compiler binary is not executable: {spec}")
    return resolved


def compiler_metadata(compiler_path):
    version = None
    try:
        proc = subprocess.run(
            [str(compiler_path), "--version"],
            capture_output=True, timeout=10, env=measure.ENV,
        )
        if proc.returncode == 0:
            text = (proc.stdout or proc.stderr).decode("utf-8", errors="replace").strip()
            if text:
                version = text.splitlines()[0].strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return dict(path=str(compiler_path), sha256=digest(compiler_path.read_bytes()), version=version)


def gain_summary(pairs, *, whole):
    wins = sum(100 * b <= 98 * a for a, b in pairs)
    before, after = map(math.fsum, zip(*pairs))
    enough = 4 * wins >= 3 * len(pairs) if whole else 2 * wins >= len(pairs)
    return dict(wins=wins, pairs=len(pairs), total_percent=round(100 * (after / before - 1), 3),
                passed=enough and 100 * after <= 98 * before)


def consistent_gain(stats):
    """Check both orders and metrics for a sustained gain without a p90 loss."""
    groups = []
    n = stats["rounds"]
    if n < 32 or n % 2:
        raise ValueError("need an even number of at least 32 pairs")
    for metric, series in (("elapsed", stats), ("cpu", stats["cpu"])):
        rows = series["samples_ms"]
        if len(rows) != n or any(len(row) != 2 for row in rows) or any(
                t <= 0 or not math.isfinite(t) for row in rows for t in row):
            raise ValueError("incomplete or unresolved timing sample")
        for offset, order in enumerate(("original-first", "edited-first")):
            pairs = rows[offset::2]
            group = gain_summary(pairs, whole=True)
            # A large early gain can hide a later slowdown. Split *within*
            # each order, preserving time order and every sample. When
            # odd, the later half gets the extra pair.
            mid = len(pairs) // 2
            halves = [gain_summary(batch, whole=False)
                      for batch in (pairs[:mid], pairs[mid:])]
            # Losing pairs must not consume the saving or make the slow
            # end of either distribution worse. Nearest-rank p90 on each
            # side, computed from the same raw samples we publish.
            rank = (9 * len(pairs) - 1) // 10
            tail = [sorted(times)[rank] for times in zip(*pairs)]
            medians = [round(statistics.median(times), 3) for times in zip(*pairs)]
            median_pct = round(statistics.median((b / a - 1) * 100 for a, b in pairs), 3)
            group["passed"] = (group["passed"] and tail[1] <= tail[0] and
                               all(half["passed"] for half in halves))
            groups.append(dict(metric=metric, order=order, median_ms=medians,
                               median_percent=median_pct, p90_ms=tail, halves=halves, **group))
    return groups


def _run_cmd(args, directory, codes=(0,), *, data=None, env=None, executable=None):
    run_env = dict(measure.ENV if env is None else env, PWD=str(directory))
    proc = subprocess.run(
        args, cwd=directory, env=run_env, executable=executable,
        capture_output=True, input=data if data is not None else b"", timeout=180,
    )
    if proc.returncode not in codes:
        name = Path(executable if executable is not None else args[0]).name
        detail = (proc.stderr or proc.stdout).decode("utf-8", errors="replace").strip()
        if detail:
            first = " | ".join(line.strip() for line in detail.splitlines()[:3] if line.strip())
            raise ValueError(f"{name} exited {proc.returncode}, expected {codes}: {first[:240]}")
        raise ValueError(f"{name} exited {proc.returncode}, expected {codes}")
    return proc.stdout, proc.stderr


def command(args, directory, codes=(0,), *, data=None):
    return _run_cmd(args, directory, codes, data=data)


def run_benchmark(exe, run_dir, *, data=b"", run_args=()):
    """Execute a compiled benchmark with constant argv[0] and isolated cwd."""
    if isinstance(exe, (Path, str)):
        argv = ["benchmark", "--", *run_args] if run_args else ["benchmark"]
        return _run_cmd(argv, run_dir, data=data, executable=str(exe))
    argv = [exe, "--", *run_args] if run_args else [exe]
    return command(argv, run_dir, data=data)


def read_edits(src):
    raw, errors = command([measure.TOOL, "lint", "--json", "--performance-only", src],
                          src.parent, (0, 1))
    rows = json.loads(raw)
    if errors or not rows:
        raise ValueError("need at least one performance edit from the CLI")
    for row in rows:
        if (row["severity"] != "warning" or not row.get("fix") or
                row["range"] != row["fix"]["range"] or Path(row["path"]) != src):
            raise ValueError("need a valid single file with a checked edit for every warning")
    return rows


# Testing every way to add one edit takes n * 2**(n-1) comparisons.
# Bound that cost at 32, plus the full patch. For larger sets, keep
# testing both extremes of each interaction with linear space and time
# in the number of comparisons.
ALL_CONTEXTS = 4


def comparisons(source, rows):
    """Build both sides at the original offsets, even for subsets."""
    changes = [r["fix"] for r in rows]
    together = measure.apply_edits(source, changes)
    for i, change in enumerate(changes):
        yield [], source, [i], measure.apply_edits(source, [change])
    if len(changes) == 1:
        return
    all_edits = list(range(len(changes)))
    yield [], source, all_edits, together
    if len(changes) <= ALL_CONTEXTS:
        # A pair may interfere even if both edits help alone and added
        # last. Visit each intermediate edge once in stable source order.
        for count in range(1, len(changes) - 1):
            for subset in combinations(all_edits, count):
                base = list(subset)
                before = measure.apply_edits(source, [changes[j] for j in base])
                for i in all_edits:
                    if i not in base:
                        added = sorted([*base, i])
                        after = measure.apply_edits(source, [changes[j] for j in added])
                        yield base, before, added, after
    # Compare against every one-edit deletion of the patch. A win over the
    # original can still be a loss relative to keeping the other edits.
    for i in all_edits:
        base = all_edits[:i] + all_edits[i+1:]
        without = measure.apply_edits(source, [changes[j] for j in base])
        yield base, without, all_edits, together


def _resolve_default_goosew():
    return Path(shutil.which(measure.GOOSEW) or measure.GOOSEW).resolve()


def _resolve_default_wtime():
    return Path(shutil.which(measure.WTIME) or measure.WTIME).resolve()


def compile_wasm(src, profile, wasm, *, flags=(), goosew=None, cwd=None):
    compiler = Path(goosew).resolve() if goosew is not None else _resolve_default_goosew()
    extra = [f for f in flags if f != "--wasm-bundled-host"]
    work_dir = src.parent if cwd is None else cwd
    command([str(compiler), src, "--target", "wasm-direct", "--wasm-bundled-host",
             *extra, profile, "-o", wasm], work_dir)


def executable(src, data, profile, name, reference=None):
    # Compile every variant at one path. Also compile the untouched
    # benchmark in its real directory. Fail closed if moving the file
    # into scratch changed any lowering or resolved a different import.
    src.write_bytes(data)
    wasm = src.parent / (name + ".wasm")
    elf = src.parent / (name + ".elf")
    compile_wasm(src, profile, wasm)
    if reference is not None:
        check = src.parent / "reference.wasm"
        compile_wasm(reference, profile, check)
        if wasm.read_bytes() != check.read_bytes():
            raise ValueError(f"{profile} Wasm differs in scratch. Use a standalone benchmark.")
    command([str(_resolve_default_wtime()), wasm, "--backend", "x64", "-o", elf], src.parent)
    return elf


class Build(NamedTuple):
    path: Path
    wasm: str
    elf: str


def prepare(src, data, profile, name, reference=None):
    """Fingerprint each output before the next build can reuse a scratch path."""
    path = executable(src, data, profile, name, reference)
    return Build(path, digest(path.with_suffix(".wasm").read_bytes()), digest(path.read_bytes()))


def build_entry(work_root, rel_entry, profile, out_dir, name, *,
                flags=(), goosew=None, reference=None):
    """Compile a staged entry inside work_root and return its fingerprinted Build."""
    wasm = out_dir / f"{name}.wasm"
    elf = out_dir / f"{name}.elf"
    compile_wasm(rel_entry, profile, wasm, flags=flags, goosew=goosew, cwd=work_root)
    if reference is not None:
        ref_root, ref_rel = reference
        check_wasm = out_dir / "reference.wasm"
        compile_wasm(ref_rel, profile, check_wasm, flags=flags, goosew=goosew, cwd=ref_root)
        if wasm.read_bytes() != check_wasm.read_bytes():
            raise ValueError(
                f"{profile} Wasm differs in scratch; pass --project-dir if files outside the staged root are required."
            )
    command([str(_resolve_default_wtime()), wasm, "--backend", "x64", "-o", elf], out_dir)
    return Build(elf, digest(wasm.read_bytes()), digest(elf.read_bytes()))


def checked_patch(src, original, changed):
    """Only apply to scratch. Require the exact bytes that passed the gate."""
    src.write_bytes(original)
    patch, _ = command([measure.TOOL, "lint", "--performance-only", "--diff", src],
                       src.parent, (1,))
    env = dict(measure.ENV, GIT_CEILING_DIRECTORIES=str(src.parent.parent))
    _run_cmd(["git", "apply", "--no-index", "--whitespace=nowarn", "-"], src.parent, data=patch, env=env)
    if src.read_bytes() != changed:
        raise ValueError("patch differs from measured edit set")
    return patch


def _freeze_inputs(inputs):
    if any(not p.is_file() for p in inputs):
        raise ValueError("each --input must be a regular file")
    return [p.read_bytes() for p in inputs] or [b""]


def _verify_inputs_unchanged(inputs, cases):
    if any(p.read_bytes() != data for p, data in zip(inputs, cases)):
        raise ValueError("benchmark input changed during measurement")


def _require_goose_file(path, label="benchmark"):
    if path.is_symlink():
        raise ValueError(f"use the {label} file directly, without a symlink")
    if path.suffix != ".goose" or not path.is_file():
        raise ValueError(f"expected a trusted .goose {label} file: {path}")
    return path.resolve(strict=True)


def _git_root(directory):
    try:
        out, _ = _run_cmd(["git", "rev-parse", "--show-toplevel"], directory)
    except (OSError, ValueError):
        return None
    text = out.decode("utf-8", errors="replace").strip()
    return Path(text).resolve() if text else None


def _is_shared_temp_dir(path):
    resolved = path.resolve()
    shared = {Path("/"), Path("/tmp").resolve(), Path("/var/tmp").resolve()}
    try:
        shared.add(Path.home().resolve())
    except RuntimeError:
        pass
    tmp_env = os.environ.get("TMPDIR")
    if tmp_env:
        try:
            shared.add(Path(tmp_env).resolve())
        except OSError:
            pass
    return resolved in shared


def _is_within(child, parent):
    try:
        child.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


def _is_within_lexical(path, parent):
    try:
        Path(os.path.normpath(str(path))).relative_to(Path(os.path.normpath(str(parent))))
        return True
    except ValueError:
        return False


def _has_symlink_ancestor(root, target):
    cur = target.parent
    root_norm = Path(os.path.normpath(str(root)))
    while True:
        cur_norm = Path(os.path.normpath(str(cur)))
        if cur_norm == root_norm:
            return False
        if cur.is_symlink():
            return True
        if cur.parent == cur:
            return True
        cur = cur.parent


def _verify_tree_symlinks(root):
    """Ensure every symlink in root is relative and resolves strictly inside root."""
    root_resolved = Path(root).resolve()
    for dirpath, dirnames, filenames in os.walk(root_resolved, followlinks=False):
        base = Path(dirpath)
        for name in list(dirnames) + list(filenames):
            p = base / name
            if not p.is_symlink():
                continue
            link_target = os.readlink(p)
            rel = p.relative_to(root_resolved).as_posix()
            if os.path.isabs(link_target):
                raise ValueError(f"unsafe absolute symlink {rel!r} -> {link_target!r}")
            lex_target = Path(os.path.normpath(str(p.parent / link_target)))
            if not _is_within_lexical(lex_target, root_resolved):
                raise ValueError(f"unsafe symlink escapes root: {rel!r} -> {link_target!r}")
            resolved_target = p.resolve(strict=False)
            if not _is_within_lexical(resolved_target, root_resolved):
                raise ValueError(f"unsafe symlink escapes root: {rel!r} -> {link_target!r}")


def _is_compiler_stdlib(path, stdlib_dirs):
    resolved = path.resolve()
    if any(d.is_dir() and _is_within(resolved, d) for d in stdlib_dirs):
        return True
    for parent in resolved.parents:
        if parent.name == "stdlib":
            sibling = parent.parent / "goosew"
            if sibling.is_file() and os.access(sibling, os.X_OK):
                return True
    return False


def _parse_wasm_deps_file(deps_file, entry_parent, stdlib_dirs, *, include_sources=True):
    if not deps_file.is_file():
        return []
    rows = json.loads(deps_file.read_text("utf-8"))
    paths = []
    for item in rows:
        if not isinstance(item, dict):
            continue
        raw_path = item.get("path")
        if not raw_path:
            continue
        is_build = item.get("kind") == "build"
        if is_build and not item.get("exists"):
            continue
        p = Path(raw_path)
        if not p.is_absolute():
            p = entry_parent / p
        p_norm = Path(os.path.normpath(str(p)))
        is_source = is_build or p_norm.suffix in (".goose", ".build")
        if not include_sources and is_source:
            continue
        try:
            resolved = p.resolve(strict=True)
        except OSError:
            continue
        if _is_compiler_stdlib(resolved, stdlib_dirs):
            continue
        if resolved.is_file():
            if not include_sources:
                # Preserve the referenced asset path (not a pre-resolved target of a source import);
                # _ensure_asset_and_symlink_targets validates every symlink hop against allow_source.
                paths.append(p_norm)
            else:
                if p_norm.is_symlink():
                    paths.append(p_norm)
                paths.append(resolved)
    return list(dict.fromkeys(paths))


def _probe_check_deps(entry, tmp_dir, *, goosew=None, include_sources=True):
    """Best-effort dependency discovery via `goosew --check --wasm-deps`."""
    try:
        compiler = Path(goosew).resolve() if goosew is not None else _resolve_default_goosew()
    except OSError:
        return [], None
    stdlib_dir = compiler.parent / "stdlib"
    stdlib_dirs = [stdlib_dir]
    try:
        default_std = _resolve_default_goosew().parent / "stdlib"
        if default_std not in stdlib_dirs:
            stdlib_dirs.append(default_std)
    except OSError:
        pass
    deps_file = tmp_dir / "probe-check-deps.json"
    try:
        _run_cmd([str(compiler), entry, "--check", "--wasm-deps", deps_file], entry.parent)
        return _parse_wasm_deps_file(
            deps_file, entry.parent, stdlib_dirs, include_sources=include_sources,
        ), stdlib_dir
    except (OSError, ValueError, json.JSONDecodeError):
        return [], stdlib_dir
    finally:
        try:
            deps_file.unlink()
        except OSError:
            pass


def _probe_wasm_deps(entry, profile, flags, goosew, tmp_dir):
    """Best-effort discovery of local source and embedded dependencies via goosew --wasm-deps."""
    paths, stdlib_dir = _probe_check_deps(entry, tmp_dir, goosew=goosew)
    if paths:
        return paths, stdlib_dir
    try:
        compiler = Path(goosew).resolve() if goosew is not None else _resolve_default_goosew()
    except OSError:
        return [], None
    stdlib_dir = compiler.parent / "stdlib"
    stdlib_dirs = [stdlib_dir]
    try:
        default_std = _resolve_default_goosew().parent / "stdlib"
        if default_std not in stdlib_dirs:
            stdlib_dirs.append(default_std)
    except OSError:
        pass
    deps_file = tmp_dir / "probe-deps.json"
    probe_wasm = tmp_dir / "probe-deps.wasm"
    extra = [f for f in flags if f != "--wasm-bundled-host"]
    try:
        _run_cmd(
            [str(compiler), entry, "--target", "wasm-direct", "--wasm-bundled-host",
             *extra, profile, "--wasm-deps", deps_file, "-o", probe_wasm],
            entry.parent,
        )
        return _parse_wasm_deps_file(deps_file, entry.parent, stdlib_dirs), stdlib_dir
    except (OSError, ValueError, json.JSONDecodeError):
        return [], stdlib_dir
    finally:
        for artifact in (deps_file, probe_wasm):
            try:
                artifact.unlink()
            except OSError:
                pass


def _copy_relative_entry(src_root, rel_path, dest_root, *, follow_into_root=True):
    if rel_path.is_absolute() or ".." in rel_path.parts:
        raise ValueError(f"unsafe relative path: {rel_path}")
    src_root_resolved = Path(src_root).resolve()
    dest_resolved = Path(dest_root).resolve()
    src = src_root_resolved / rel_path
    dst = dest_resolved / rel_path
    if src.is_symlink():
        link_target = os.readlink(src)
        rel_str = rel_path.as_posix()
        if os.path.isabs(link_target):
            raise ValueError(f"unsafe absolute symlink {rel_str!r} -> {link_target!r}")
        lex_target = Path(os.path.normpath(str(src.parent / link_target)))
        if not _is_within_lexical(lex_target, src_root_resolved):
            raise ValueError(f"unsafe symlink escapes root: {rel_str!r} -> {link_target!r}")
        resolved_target = src.resolve(strict=False)
        if not _is_within_lexical(resolved_target, src_root_resolved):
            raise ValueError(f"unsafe symlink escapes root: {rel_str!r} -> {link_target!r}")
        dst.parent.mkdir(parents=True, exist_ok=True)
        if _has_symlink_ancestor(dest_resolved, dst):
            raise ValueError(f"unsafe symlink ancestor for {rel_str!r}")
        if dst.is_symlink() or dst.exists():
            dst.unlink()
        os.symlink(link_target, dst)
        if follow_into_root and resolved_target.is_file():
            target_rel = resolved_target.relative_to(src_root_resolved)
            target_dst = dest_resolved / target_rel
            if not target_dst.exists() and not target_dst.is_symlink():
                _copy_relative_entry(src_root_resolved, target_rel, dest_resolved, follow_into_root=False)
        return True
    if not src.is_file():
        return False
    dst.parent.mkdir(parents=True, exist_ok=True)
    if _has_symlink_ancestor(dest_resolved, dst):
        raise ValueError(f"unsafe symlink ancestor for {rel_path.as_posix()!r}")
    dst.write_bytes(src.read_bytes())
    return True


def _stage_project_files(project_root, dest_root, *, entry, deps=(), extra_relpaths=(),
                         scan_local=True, require_deps_inside=False):
    """Copy a minimal, self-contained local project tree into dest_root."""
    dest_root.mkdir(parents=True, exist_ok=True)
    project_root = project_root.resolve()
    copied = set()

    def copy_rel(rel):
        key = rel.as_posix()
        if key in copied:
            return
        if _copy_relative_entry(project_root, rel, dest_root):
            copied.add(key)

    if entry is not None and _is_within(entry, project_root):
        copy_rel(entry.resolve().relative_to(project_root))

    for dep in deps:
        if dep.is_symlink() and _is_within_lexical(dep, project_root):
            copy_rel(Path(os.path.normpath(str(dep))).relative_to(project_root))
        elif _is_within(dep, project_root):
            copy_rel(dep.resolve().relative_to(project_root))
        elif require_deps_inside:
            raise ValueError(
                f"dependency {dep} is outside project root {project_root}; pass --project-dir"
            )

    for rel in extra_relpaths:
        copy_rel(rel)

    if not scan_local:
        _verify_tree_symlinks(dest_root)
        return

    git_root = _git_root(project_root)
    if git_root is not None and git_root == project_root:
        try:
            out, _ = _run_cmd(
                ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                project_root,
            )
            for raw in out.split(b"\0"):
                if not raw:
                    continue
                rel = Path(raw.decode("utf-8", errors="surrogateescape"))
                if rel.suffix in (".goose", ".build"):
                    copy_rel(rel)
            _verify_tree_symlinks(dest_root)
            return
        except (OSError, ValueError) as err:
            if "unsafe" in str(err):
                raise

    if _is_shared_temp_dir(project_root):
        _verify_tree_symlinks(dest_root)
        return

    for dirpath, dirnames, filenames in os.walk(project_root, followlinks=False):
        dirnames[:] = [
            d for d in dirnames
            if d not in SKIP_SCAN_DIRS and not d.startswith(".")
            and not (Path(dirpath) / d).is_symlink()
        ]
        for fname in filenames:
            if not (fname.endswith(".goose") or fname.endswith(".build")):
                continue
            full = Path(dirpath) / fname
            copy_rel(full.relative_to(project_root))
    _verify_tree_symlinks(dest_root)


def _resolve_project_root(entry, project_dir, deps, *, explicit_root=None):
    if project_dir is not None:
        root = project_dir.resolve(strict=True)
        if not root.is_dir():
            raise ValueError(f"--project-dir is not a directory: {project_dir}")
        if not _is_within(entry, root):
            raise ValueError(f"benchmark {entry} must reside inside --project-dir {root}")
        for dep in deps:
            if not _is_within(dep, root):
                raise ValueError(
                    f"dependency {dep} is outside --project-dir {root}"
                )
        return root
    root = explicit_root if explicit_root is not None else entry.parent
    outside = [d for d in deps if not _is_within(d, root)]
    if outside:
        git_root = _git_root(entry.parent)
        if git_root is not None and _is_within(entry, git_root) and all(_is_within(d, git_root) for d in deps):
            return git_root
        raise ValueError(
            f"dependency {outside[0]} is outside {root}; pass --project-dir"
        )
    return root


_HUNK_HEADER = re.compile(r"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@")

_GOOSE_TOKEN = re.compile(
    r'"""(?:\\.|[^\\])*?"""'
    r'|"(?:\\.|[^"\\])*"'
    r"|'(?:\\.|[^'\\])*'"
    r"|//[^\n]*"
    r"|/\*[\s\S]*?\*/"
    r"|[A-Za-z_][A-Za-z0-9_]*"
    r"|[(){}\[\]=:,;.]"
)


def _unquote_goose_string(lit):
    if lit.startswith('"""') and lit.endswith('"""'):
        return lit[3:-3]
    inner = lit[1:-1]
    out = []
    i = 0
    while i < len(inner):
        ch = inner[i]
        if ch == "\\" and i + 1 < len(inner):
            nxt = inner[i + 1]
            escapes = {"\\": "\\", '"': '"', "n": "\n", "r": "\r", "t": "\t", "/": "/"}
            out.append(escapes.get(nxt, nxt))
            i += 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def _tokenize_goose(text):
    tokens = []
    for m in _GOOSE_TOKEN.finditer(text):
        tok = m.group(0)
        if tok.startswith(("//", "/*")):
            continue
        tokens.append(tok)
    return tokens


def _unwrap_goose_expr_tokens(expr_tokens):
    """Strip optional trailing comma and balanced outer parentheses."""
    toks = list(expr_tokens)
    while toks and toks[-1] == ",":
        toks.pop()
    while len(toks) >= 2 and toks[0] == "(" and toks[-1] == ")":
        depth = 0
        wraps_whole = True
        for idx, tok in enumerate(toks):
            if tok == "(":
                depth += 1
            elif tok == ")":
                depth -= 1
                if depth == 0 and idx != len(toks) - 1:
                    wraps_whole = False
                    break
        if wraps_whole and depth == 0:
            toks = toks[1:-1]
            while toks and toks[-1] == ",":
                toks.pop()
        else:
            break
    return toks


def _reachable_goose_files(tree_root, rel_entry):
    """Return rel_entry and all transitively imported local .goose files inside tree_root."""
    root = Path(tree_root).resolve()
    entry_rel = Path(rel_entry)
    entry_path = root / entry_rel
    if not entry_path.is_file():
        return []
    visited = []
    seen = set()
    # Each queue item tracks (file_rel, package_root_rel).
    queue = [(entry_rel, entry_rel.parent)]
    while queue:
        cur, pkg_root = queue.pop(0)
        key = cur.as_posix()
        if key in seen:
            continue
        cur_path = root / cur
        if not cur_path.is_file():
            continue
        seen.add(key)
        visited.append(cur)
        try:
            tokens = _tokenize_goose(cur_path.read_text("utf-8", errors="replace"))
        except OSError:
            continue
        i = 0
        n = len(tokens)
        while i < n:
            if tokens[i] == "import" and i + 1 < n:
                j = i + 1
                dots = 0
                while j < n and tokens[j] == ".":
                    dots += 1
                    j += 1
                if j >= n or not re.match(r"^[A-Za-z_]", tokens[j]):
                    i += 1
                    continue
                parts = [tokens[j]]
                j += 1
                while j + 1 < n and tokens[j] == "." and re.match(r"^[A-Za-z_]", tokens[j + 1]):
                    parts.append(tokens[j + 1])
                    j += 2
                # Scan until `;` for an optional `from "<source>"` clause.
                k = j
                from_source = None
                while k < n and tokens[k] != ";":
                    if tokens[k] == "from" and k + 1 < n and tokens[k + 1].startswith('"'):
                        from_source = _unquote_goose_string(tokens[k + 1])
                        k += 1
                    k += 1
                mod_rel = Path(*parts).with_suffix(".goose")
                if from_source is not None:
                    # Distinguish local directory packages (`from "./dept"`, `from "../pkg"`)
                    # from remote references (`from "host/repo@ref"`).
                    if "@" not in from_source and "://" not in from_source and not os.path.isabs(from_source):
                        pkg_dir = Path(os.path.normpath(str(root / cur.parent / from_source)))
                        if _is_within_lexical(pkg_dir, root) and pkg_dir.is_dir():
                            cand_norm = Path(os.path.normpath(str(pkg_dir / mod_rel)))
                            if _is_within_lexical(cand_norm, root) and cand_norm.is_file():
                                rel_cand = cand_norm.relative_to(root)
                                if rel_cand.as_posix() not in seen:
                                    queue.append((rel_cand, pkg_dir.relative_to(root)))
                elif dots > 0:
                    # Leading-dot relative import (`import .helper;`, `import ..shared;`) resolves
                    # relative to the importing file's directory (and ancestors for extra dots).
                    base = cur.parent
                    for _ in range(dots - 1):
                        base = base.parent
                    cand_norm = Path(os.path.normpath(str(root / base / mod_rel)))
                    if _is_within_lexical(cand_norm, root) and cand_norm.is_file():
                        rel_cand = cand_norm.relative_to(root)
                        if rel_cand.as_posix() not in seen:
                            queue.append((rel_cand, pkg_root))
                else:
                    # Ordinary module imports resolve against the current package root.
                    cand_norm = Path(os.path.normpath(str(root / pkg_root / mod_rel)))
                    if _is_within_lexical(cand_norm, root) and cand_norm.is_file():
                        rel_cand = cand_norm.relative_to(root)
                        if rel_cand.as_posix() not in seen:
                            queue.append((rel_cand, pkg_root))
                i = k
            i += 1
    return visited


def _resolve_const_string(ident, local_consts, global_consts):
    """Resolve possibly chained const string aliases (const A = "x"; const B = (A);)."""
    cur = ident
    seen = set()
    first_scope = True
    while cur is not None and cur not in seen:
        seen.add(cur)
        val = (local_consts.get(cur) if first_scope else None)
        first_scope = False
        if val is None:
            val = global_consts.get(cur)
        if val is None:
            return None
        kind, payload = val
        if kind == "str":
            return payload
        cur = payload
    return None


def _scan_embedded_assets(tree_root, rel_entry):
    """Find embed_file/embed_shader string paths in rel_entry and its reachable imports."""
    root = Path(tree_root).resolve()
    global_consts = {}
    file_module_consts = {}
    calls = []

    for rel in _reachable_goose_files(root, rel_entry):
        path = root / rel
        try:
            tokens = _tokenize_goose(path.read_text("utf-8", errors="replace"))
        except OSError:
            continue
        scopes = [{}]  # scopes[0] is module-level; inner blocks push/pop lexical scopes.
        file_module_consts[rel] = scopes[0]
        paren_depth = 0
        i = 0
        n = len(tokens)
        while i < n:
            tok = tokens[i]
            if tok == "{":
                scopes.append({})
                i += 1
                continue
            if tok == "}":
                if len(scopes) > 1:
                    scopes.pop()
                i += 1
                continue
            if tok == "(":
                paren_depth += 1
                i += 1
                continue
            if tok == ")":
                paren_depth = max(0, paren_depth - 1)
                i += 1
                continue
            # Match `const NAME ... = <expr>;` only outside parenthesized lists
            # and only when NAME is followed by `:` or `=` (never matching `const u8[:]`).
            if (tok == "const" and paren_depth == 0 and i + 2 < n
                    and re.match(r"^[A-Za-z_]", tokens[i + 1])
                    and tokens[i + 2] in (":", "=")):
                name = tokens[i + 1]
                j = i + 2
                while j < n and tokens[j] not in ("=", ";", "{", "}", ")"):
                    j += 1
                if j + 1 < n and tokens[j] == "=":
                    k = j + 1
                    while k < n and tokens[k] not in (";", "{", "}"):
                        k += 1
                    if k < n and tokens[k] == ";":
                        inner = _unwrap_goose_expr_tokens(tokens[j + 1:k])
                        if len(inner) == 1:
                            binding = None
                            if inner[0].startswith('"'):
                                binding = ("str", _unquote_goose_string(inner[0]))
                            elif re.match(r"^[A-Za-z_]", inner[0]):
                                binding = ("ref", inner[0])
                            if binding is not None:
                                scopes[-1][name] = binding
                                if len(scopes) == 1:
                                    global_consts.setdefault(name, binding)
                # Never skip past `=` or `{`; continue scanning so RHS embed_file(...) is visited.
                i += 1
                continue
            if tok in ("embed_file", "embed_shader") and i + 2 < n and tokens[i + 1] == "(":
                depth = 1
                k = i + 2
                while k < n and depth > 0:
                    if tokens[k] == "(":
                        depth += 1
                    elif tokens[k] == ")":
                        depth -= 1
                        if depth == 0:
                            break
                    elif tokens[k] in (";", "{", "}") and depth > 0:
                        break
                    k += 1
                if depth == 0:
                    inner = _unwrap_goose_expr_tokens(tokens[i + 2:k])
                    if len(inner) == 1:
                        inner_locals = {}
                        for scope in scopes[1:]:
                            inner_locals.update(scope)
                        if inner[0].startswith('"'):
                            calls.append((rel, "str", _unquote_goose_string(inner[0]), inner_locals))
                        elif re.match(r"^[A-Za-z_]", inner[0]):
                            calls.append((rel, "ref", inner[0], inner_locals))
                    i = k + 1
                    continue
            i += 1

    results = []
    for rel, kind, payload, inner_locals in calls:
        if kind == "str":
            resolved_lit = payload
        else:
            visible = {**file_module_consts.get(rel, {}), **inner_locals}
            resolved_lit = _resolve_const_string(payload, visible, global_consts)
        if resolved_lit:
            results.append((rel, resolved_lit))
    return results


def _ensure_asset_and_symlink_targets(
    project_root, tree_root, rel_asset, *, allow_source, deleted_paths, staged_sources
):
    """Stage rel_asset and follow any in-tree relative symlink chain to stage missing permitted targets."""
    proj_resolved = Path(project_root).resolve()
    tree_resolved = Path(tree_root).resolve()
    cur_rel = rel_asset
    seen = set()
    while True:
        key = cur_rel.as_posix()
        if key in seen:
            raise ValueError(f"symlink loop for asset {rel_asset.as_posix()!r}")
        seen.add(key)
        if key in deleted_paths:
            return
        if not allow_source and cur_rel.suffix in (".goose", ".build"):
            return
        dst = tree_resolved / cur_rel
        src = proj_resolved / cur_rel
        if dst.is_symlink():
            link_target = os.readlink(dst)
            if os.path.isabs(link_target):
                raise ValueError(f"unsafe absolute symlink {key!r} -> {link_target!r}")
            lex_next = Path(os.path.normpath(str(dst.parent / link_target)))
            if not _is_within_lexical(lex_next, tree_resolved):
                raise ValueError(f"unsafe symlink escapes root: {key!r} -> {link_target!r}")
            cur_rel = lex_next.relative_to(tree_resolved)
            continue
        if dst.exists():
            return
        if src.is_symlink():
            link_target = os.readlink(src)
            if os.path.isabs(link_target):
                raise ValueError(f"unsafe absolute symlink {key!r} -> {link_target!r}")
            lex_next = Path(os.path.normpath(str(src.parent / link_target)))
            if not _is_within_lexical(lex_next, proj_resolved):
                raise ValueError(f"unsafe symlink escapes root: {key!r} -> {link_target!r}")
            next_rel = lex_next.relative_to(proj_resolved)
            if next_rel.as_posix() in deleted_paths:
                return
            if not allow_source and next_rel.suffix in (".goose", ".build"):
                return
            _copy_relative_entry(proj_resolved, cur_rel, tree_resolved, follow_into_root=False)
            cur_rel = next_rel
            continue
        if src.is_file():
            if _copy_relative_entry(proj_resolved, cur_rel, tree_resolved, follow_into_root=False):
                staged_sources[src] = src.read_bytes()
        return


def _stage_referenced_assets(project_root, tree_root, rel_entry, *,
                             allow_source=True, deleted_paths=frozenset(), extra_asset_paths=()):
    """Stage existing project assets referenced by reachable embed_file/embed_shader calls."""
    proj_resolved = Path(project_root).resolve()
    tree_resolved = Path(tree_root).resolve()
    deleted = set(deleted_paths)
    staged_sources = {}

    for goose_rel, raw_literal in _scan_embedded_assets(tree_resolved, rel_entry):
        if os.path.isabs(raw_literal):
            raise ValueError(f"embedded asset path escapes project root: {raw_literal!r}")
        lex_path = Path(os.path.normpath(str(proj_resolved / goose_rel.parent / raw_literal)))
        if not _is_within_lexical(lex_path, proj_resolved):
            raise ValueError(
                f"embedded asset {raw_literal!r} referenced by {goose_rel.as_posix()} "
                f"escapes project root {proj_resolved}"
            )
        rel_asset = lex_path.relative_to(proj_resolved)
        _ensure_asset_and_symlink_targets(
            proj_resolved, tree_resolved, rel_asset,
            allow_source=allow_source, deleted_paths=deleted, staged_sources=staged_sources,
        )

    for raw_dep in extra_asset_paths:
        dep_norm = Path(os.path.normpath(str(raw_dep)))
        if not _is_within_lexical(dep_norm, proj_resolved):
            continue
        rel_asset = dep_norm.relative_to(proj_resolved)
        _ensure_asset_and_symlink_targets(
            proj_resolved, tree_resolved, rel_asset,
            allow_source=allow_source, deleted_paths=deleted, staged_sources=staged_sources,
        )

    _verify_tree_symlinks(tree_resolved)
    return staged_sources


def _unquote_patch_header_path(raw):
    raw = raw.split("\t", 1)[0].strip()
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        return _unquote_goose_string(raw)
    return raw


def _parse_quoted_prefix(s):
    """Parse a leading quoted Git path `"..."` returning (unquoted_value, remaining_str)."""
    assert s.startswith('"')
    i = 1
    n = len(s)
    while i < n:
        if s[i] == "\\" and i + 1 < n:
            i += 2
        elif s[i] == '"':
            return _unquote_goose_string(s[:i + 1]), s[i + 1:]
        else:
            i += 1
    raise ValueError(f"unterminated quoted path in diff header: {s!r}")


def _parse_diff_git_line(line):
    """Parse `diff --git <old> <new>` supporting spaces and Git C-style quoting."""
    rest = line[len("diff --git "):]
    if not rest:
        return None
    if rest.startswith('"'):
        lhs, tail = _parse_quoted_prefix(rest)
        tail = tail.lstrip(" ")
        if not tail:
            return None
        if tail.startswith('"'):
            rhs, _ = _parse_quoted_prefix(tail)
        else:
            rhs = tail
        return lhs, rhs
    if rest.endswith('"'):
        # Unquoted lhs followed by quoted rhs: find opening quote after a space.
        q_idx = rest.find(' "')
        if q_idx > 0:
            lhs = rest[:q_idx]
            rhs, _ = _parse_quoted_prefix(rest[q_idx + 1:])
            return lhs, rhs
    # Unquoted a/<p> b/<p>: exact equal-path split first (handles arbitrary spaces).
    if rest.startswith("a/"):
        if len(rest) % 2 == 1:
            mid = len(rest) // 2
            if rest[mid] == " " and rest[mid + 1:].startswith("b/"):
                lhs, rhs = rest[:mid], rest[mid + 1:]
                if lhs[2:] == rhs[2:]:
                    return lhs, rhs
        # Unique " b/" split (for renames without spaces containing " b/").
        hits = []
        pos = 0
        while True:
            idx = rest.find(" b/", pos)
            if idx < 0:
                break
            hits.append(idx)
            pos = idx + 1
        if len(hits) == 1:
            idx = hits[0]
            return rest[:idx], rest[idx + 1:]
    # Unquoted --no-prefix <p> <p>: exact equal-path midpoint split.
    if len(rest) % 2 == 1:
        mid = len(rest) // 2
        if rest[mid] == " " and rest[:mid] == rest[mid + 1:]:
            return rest[:mid], rest[mid + 1:]
    parts = rest.split(" ")
    if len(parts) == 2:
        return parts[0], parts[1]
    return None


def _classify_patch_pair(old_path, new_path):
    """Return strip level (1 for a/b prefixed, 0 for unprefixed) for one file header pair."""
    if old_path == "/dev/null":
        return 1 if new_path.startswith("b/") else 0
    if new_path == "/dev/null":
        return 1 if old_path.startswith("a/") else 0
    if old_path.startswith("a/") and new_path.startswith("b/"):
        return 1
    return 0


def _parse_patch_paths(patch_bytes):
    """Parse unified/git diff headers outside hunks, returning (paths, strip_level, deleted_paths)."""
    text = patch_bytes.decode("utf-8", errors="replace")
    pairs = []
    deleted_raw = []
    pending_old = None
    section = None  # dict tracking a diff --git block until ---/+++ or next diff --git
    in_hunk = False
    in_binary = False
    old_rem = 0
    new_rem = 0

    def flush_section():
        nonlocal section
        if section is None:
            return
        if not section["saw_text_headers"]:
            rf = section["rename_from"]
            rt = section["rename_to"]
            prefixed = section["git_prefixed"]
            if rf is not None and rt is not None:
                old_p = f"a/{rf}" if prefixed else rf
                new_p = f"b/{rt}" if prefixed else rt
                pairs.append((old_p, new_p))
                if old_p != new_p:
                    deleted_raw.append(old_p)
            elif section["git_pair"] is not None:
                # Preserve the original diff --git pair for strip-level detection
                # (e.g., `diff --git a/seed.bin a/seed.bin` with `--no-prefix` is -p0,
                # whereas replacing one side with /dev/null would misclassify it as -p1).
                old_p, new_p = section["git_pair"]
                pairs.append((old_p, new_p))
                if section["deleted"]:
                    deleted_raw.append(old_p)
        section = None

    for line in text.splitlines():
        if in_binary:
            if line.startswith("diff --git "):
                in_binary = False
            else:
                continue

        if in_hunk:
            if line.startswith("\\"):
                continue
            if line.startswith("-"):
                old_rem -= 1
            elif line.startswith("+"):
                new_rem -= 1
            else:
                old_rem -= 1
                new_rem -= 1
            if old_rem <= 0 and new_rem <= 0:
                in_hunk = False
            continue

        m = _HUNK_HEADER.match(line)
        if m:
            old_rem = int(m.group(2)) if m.group(2) is not None else 1
            new_rem = int(m.group(4)) if m.group(4) is not None else 1
            in_hunk = old_rem > 0 or new_rem > 0
            continue

        if line.startswith("diff --git "):
            flush_section()
            pending_old = None
            parsed = _parse_diff_git_line(line)
            git_prefixed = (
                parsed is not None and parsed[0].startswith("a/") and parsed[1].startswith("b/")
            )
            section = dict(
                git_pair=parsed,
                git_prefixed=git_prefixed,
                rename_from=None,
                rename_to=None,
                deleted=False,
                created=False,
                saw_text_headers=False,
            )
            continue

        if section is not None:
            if line.startswith("deleted file mode "):
                section["deleted"] = True
                continue
            if line.startswith("new file mode "):
                section["created"] = True
                continue
            if line.startswith("rename from "):
                section["rename_from"] = _unquote_patch_header_path(line[len("rename from "):])
                continue
            if line.startswith("rename to "):
                section["rename_to"] = _unquote_patch_header_path(line[len("rename to "):])
                continue
            if line == "GIT binary patch":
                in_binary = True
                continue

        if line.startswith("--- "):
            pending_old = _unquote_patch_header_path(line[4:])
            continue

        if line.startswith("+++ ") and pending_old is not None:
            new_path = _unquote_patch_header_path(line[4:])
            pairs.append((pending_old, new_path))
            if new_path == "/dev/null" and pending_old != "/dev/null":
                deleted_raw.append(pending_old)
            elif section is not None and section["rename_from"] is not None and pending_old != new_path:
                deleted_raw.append(pending_old)
            pending_old = None
            if section is not None:
                section["saw_text_headers"] = True
            continue

    flush_section()

    if not pairs:
        raise ValueError("patch contains no file headers")

    strips = {_classify_patch_pair(old_p, new_p) for old_p, new_p in pairs}
    if len(strips) != 1:
        raise ValueError("patch mixes a/b-prefixed and unprefixed paths")
    strip_level = next(iter(strips))

    def normalize_raw(raw_p):
        stripped = raw_p[2:] if strip_level == 1 else raw_p
        if not stripped:
            raise ValueError(f"unsafe path in patch: {raw_p!r}")
        rel = Path(stripped)
        if rel.is_absolute() or ".." in rel.parts:
            raise ValueError(f"unsafe path in patch: {raw_p!r}")
        return rel

    target_paths = []
    for old_p, new_p in pairs:
        for raw_p in (old_p, new_p):
            if not raw_p or raw_p == "/dev/null":
                continue
            target_paths.append(normalize_raw(raw_p))

    deleted_paths = {normalize_raw(p).as_posix() for p in deleted_raw if p and p != "/dev/null"}

    if not target_paths:
        raise ValueError("patch contains no target paths")
    return list(dict.fromkeys(target_paths)), strip_level, deleted_paths


def _apply_patch_to_tree(tree_dir, patch_bytes, strip_level):
    env = dict(measure.ENV, GIT_CEILING_DIRECTORIES=str(tree_dir.parent))
    strip_arg = f"-p{strip_level}"
    try:
        _run_cmd(["git", "apply", "--no-index", "--check", "--whitespace=nowarn", strip_arg, "-"],
                 tree_dir, data=patch_bytes, env=env)
        _run_cmd(["git", "apply", "--no-index", "--whitespace=nowarn", strip_arg, "-"],
                 tree_dir, data=patch_bytes, env=env)
    except ValueError as err:
        raise ValueError(f"patch failed to apply: {err}") from err
    _verify_tree_symlinks(tree_dir)


def _diff_tree_files(tree_a, tree_b):
    def snapshot(root):
        out = {}
        for p in root.rglob("*"):
            rel = p.relative_to(root).as_posix()
            if p.is_symlink():
                out[rel] = ("symlink", os.readlink(p))
            elif p.is_file():
                out[rel] = ("file", p.read_bytes())
        return out
    snap_a = snapshot(tree_a)
    snap_b = snapshot(tree_b)
    return sorted(k for k in (set(snap_a) | set(snap_b)) if snap_a.get(k) != snap_b.get(k))


def _validate_git_ref(git_root, ref, label):
    if not ref or not ref.strip() or ref.startswith("-"):
        raise ValueError(f"invalid git ref for {label}: {ref!r}")
    out, _ = _run_cmd(["git", "rev-parse", "--verify", "--quiet", f"{ref}^{{commit}}"], git_root)
    commit = out.decode("utf-8", errors="replace").strip()
    if not commit:
        raise ValueError(f"unknown git ref for {label}: {ref!r}")
    return commit


def _match_outer_symlink_to_root(norm_abs, git_resolved):
    """Map norm_abs relative to git_resolved by resolving only outer parent symlinks, never entry itself."""
    if _is_within_lexical(norm_abs, git_resolved):
        return norm_abs.relative_to(git_resolved)
    cur = norm_abs.parent
    suffix = [norm_abs.name]
    while True:
        try:
            if cur.exists() and cur.resolve() == git_resolved:
                rel = Path(*reversed(suffix))
                if ".." in rel.parts or rel.is_absolute():
                    break
                return rel
        except OSError:
            pass
        if cur.parent == cur:
            break
        suffix.append(cur.name)
        cur = cur.parent
    return None


def _lexical_rel_to_git_root(entry, git_root, fallback_base=None):
    """Resolve entry relative to git_root without dereferencing checkout symlinks inside git_root."""
    git_resolved = Path(git_root).resolve()
    candidates = [Path(os.path.abspath(str(entry)))]
    if not entry.is_absolute():
        candidates.append(Path(os.path.normpath(str(Path.cwd().resolve() / entry))))
        if fallback_base is not None:
            candidates.append(Path(os.path.normpath(str(fallback_base / entry))))
    for cand in candidates:
        matched = _match_outer_symlink_to_root(cand, git_resolved)
        if matched is not None:
            return matched
    raise ValueError(f"benchmark {entry} is outside git repository {git_resolved}")


def _resolve_git_entry_path(entry, project_dir):
    """Resolve (git_root, rel_entry) without requiring entry on disk or dereferencing entry symlinks."""
    if entry.suffix != ".goose":
        raise ValueError(f"expected a trusted .goose benchmark path: {entry}")
    if project_dir is not None:
        proj = project_dir.resolve(strict=True)
        if not proj.is_dir():
            raise ValueError(f"--project-dir is not a directory: {project_dir}")
        git_root = _git_root(proj)
        if git_root is None:
            raise ValueError(f"not inside a git repository: {proj}")
        return git_root, _lexical_rel_to_git_root(entry, git_root, fallback_base=proj)

    norm_abs = Path(os.path.abspath(str(entry)))
    # Start strictly from entry's parent directory so a symlink at entry itself
    # cannot hijack repo discovery or redirect the archived path.
    probe_dir = norm_abs.parent
    while not probe_dir.is_dir():
        if probe_dir.parent == probe_dir:
            break
        probe_dir = probe_dir.parent
    git_root = _git_root(probe_dir)
    if git_root is None:
        raise ValueError(f"not inside a git repository: {probe_dir}")
    return git_root, _lexical_rel_to_git_root(entry, git_root)


def _extract_git_archive(git_root, commit, dest_dir):
    dest_dir.mkdir(parents=True, exist_ok=True)
    raw, _ = _run_cmd(["git", "archive", "--format=tar", commit], git_root)
    dest_resolved = dest_dir.resolve()
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as tf:
        for member in tf.getmembers():
            if member.type == tarfile.XGLTYPE or not member.name:
                continue
            rel = Path(member.name)
            if rel.is_absolute() or ".." in rel.parts:
                raise ValueError(f"unsafe path in git archive: {member.name!r}")
            target = dest_resolved / rel
            if _has_symlink_ancestor(dest_resolved, target):
                raise ValueError(f"unsafe symlink ancestor in git archive: {member.name!r}")
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif member.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                extracted = tf.extractfile(member)
                if extracted is not None:
                    target.write_bytes(extracted.read())
            elif member.issym():
                link_target = member.linkname
                if os.path.isabs(link_target):
                    raise ValueError(
                        f"unsafe absolute symlink in git archive: {rel.as_posix()!r} -> {link_target!r}"
                    )
                lex_target = Path(os.path.normpath(str(target.parent / link_target)))
                if not _is_within_lexical(lex_target, dest_resolved):
                    raise ValueError(
                        f"unsafe symlink in git archive escapes root: {rel.as_posix()!r} -> {link_target!r}"
                    )
                target.parent.mkdir(parents=True, exist_ok=True)
                if target.is_symlink() or target.exists():
                    target.unlink()
                os.symlink(link_target, target)
            else:
                raise ValueError(f"unsupported tar entry in git archive: {member.name!r}")
    _verify_tree_symlinks(dest_resolved)


def _stage_git_working_tree(git_root, dest_dir):
    dest_dir.mkdir(parents=True, exist_ok=True)
    out, _ = _run_cmd(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], git_root)
    for raw in out.split(b"\0"):
        if not raw:
            continue
        rel = Path(raw.decode("utf-8", errors="surrogateescape"))
        _copy_relative_entry(git_root, rel, dest_dir, follow_into_root=False)
    _verify_tree_symlinks(dest_dir)


def _measure_ab(
    *,
    mode,
    file_label,
    label,
    work_root,
    out_dir,
    run_dir,
    rel_entry,
    tree_a,
    tree_b,
    profiles,
    rounds,
    inputs,
    cases,
    run_args,
    before_digest,
    after_digest,
    rel_entry_b=None,
    flags_a=(),
    flags_b=(),
    goosew_a=None,
    goosew_b=None,
    reference_a=None,
    reference_b=None,
    extra_report=None,
    extra_check=None,
):
    out_dir.mkdir(parents=True, exist_ok=True)
    run_dir.mkdir(parents=True, exist_ok=True)
    builds_a = {}
    builds_b = {}
    entry_b = rel_entry if rel_entry_b is None else rel_entry_b

    # Compile both variants from the exact same work_root path so neither
    # side can experience a path-length or path-embedding bias.
    tree_a.rename(work_root)
    try:
        for profile in profiles:
            tag = profile.lstrip("-")
            builds_a[profile] = build_entry(
                work_root, rel_entry, profile, out_dir, f"side-a-{tag}",
                flags=flags_a, goosew=goosew_a, reference=reference_a,
            )
    finally:
        if work_root.exists() and not tree_a.exists():
            work_root.rename(tree_a)

    tree_b.rename(work_root)
    try:
        for profile in profiles:
            tag = profile.lstrip("-")
            builds_b[profile] = build_entry(
                work_root, entry_b, profile, out_dir, f"side-b-{tag}",
                flags=flags_b, goosew=goosew_b, reference=reference_b,
            )
    finally:
        if work_root.exists() and not tree_b.exists():
            work_root.rename(tree_b)

    outputs = [None] * len(cases)
    checks = []
    for profile in profiles:
        before = builds_a[profile]
        after = builds_b[profile]
        identical = [kind for kind in ("wasm", "elf")
                     if getattr(before, kind) == getattr(after, kind)]
        for i, payload in enumerate(cases):
            def run(cmd, data=payload):
                return run_benchmark(cmd[0], run_dir, data=data, run_args=run_args)

            stats, outputs[i] = measure.collect(
                [before.path, after.path], rounds, wanted=outputs[i], program=run,
            )
            groups = consistent_gain(stats)
            result = dict(
                profile=profile,
                label=label,
                before=before_digest,
                after=after_digest,
                before_wasm=before.wasm,
                after_wasm=after.wasm,
                before_elf=before.elf,
                after_elf=after.elf,
                identical=identical,
                stdout_sha256=digest(outputs[i][0]),
                exit_code=0,
                groups=groups,
                passed=not identical and all(g["passed"] for g in groups),
                **(extra_check or {}),
                **stats,
            )
            if inputs:
                result["input"] = i
            checks.append(result)

    passed = all(result["passed"] for result in checks)
    report = dict(
        mode=mode,
        file=file_label,
        profiles=list(profiles),
        args=list(run_args),
        machine=platform.machine(),
        passed=passed,
        checks=checks,
        **(extra_report or {}),
    )
    if inputs:
        report["inputs"] = [
            dict(sha256=digest(data), bytes=len(data), stdout_sha256=digest(output[0]))
            for data, output in zip(cases, outputs)
        ]
    else:
        report["stdout_sha256"] = digest(outputs[0][0])
    return report


def check(path, rounds, diff, inputs=(), *, profiles=DEFAULT_PROFILES, run_args=()):
    if path.is_symlink():
        raise ValueError("use the benchmark file directly, without a symlink")
    path = path.resolve(strict=True)
    original = path.read_bytes()
    cases = _freeze_inputs(inputs)
    outputs = [None] * len(cases)
    checks = []
    rows = read_edits(path)
    together = measure.apply_edits(original, [row["fix"] for row in rows])
    exhaustive = len(rows) <= ALL_CONTEXTS
    with tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp).resolve() / path.name
        src.write_bytes(original)
        if read_edits(src) != [dict(row, path=str(src)) for row in rows]:
            raise ValueError("lint results differ in scratch. Use a standalone benchmark.")
        for profile in profiles:
            compiled = {(): prepare(src, original, profile, "original", reference=path)}

            def variant(indexes, data, side):
                key = tuple(indexes)
                if key in compiled:
                    return compiled[key]
                if exhaustive or len(indexes) == len(rows):
                    name = f"variant-{len(compiled):02d}"
                    compiled[key] = prepare(src, data, profile, name)
                    return compiled[key]
                return prepare(src, data, profile, side)

            for base, left, indexes, changed in comparisons(original, rows):
                before = variant(base, left, "before")
                after = variant(indexes, changed, "after")
                # A source change can disappear during lowering or AOT.
                # Timing noise cannot turn the same program into a gain.
                identical = [kind for kind in ("wasm", "elf")
                             if getattr(before, kind) == getattr(after, kind)]
                for i, payload in enumerate(cases):
                    def run(cmd, data=payload):
                        return run_benchmark(cmd[0], src.parent, data=data, run_args=run_args)

                    stats, outputs[i] = measure.collect(
                        [before.path, after.path], rounds, wanted=outputs[i], program=run)
                    groups = consistent_gain(stats)
                    result = dict(baseline_edits=base, before=digest(left), profile=profile,
                                  edits=indexes, after=digest(changed),
                                  before_wasm=before.wasm, after_wasm=after.wasm,
                                  before_elf=before.elf, after_elf=after.elf, identical=identical,
                                  stdout_sha256=digest(outputs[i][0]), exit_code=0,
                                  groups=groups, passed=not identical and all(g["passed"] for g in groups),
                                  **stats)
                    if inputs:
                        result["input"] = i
                    checks.append(result)
        passed = all(result["passed"] for result in checks)
        patch = checked_patch(src, original, together) if passed and diff else b""
        if path.read_bytes() != original:
            raise ValueError("benchmark changed during measurement")
        _verify_inputs_unchanged(inputs, cases)
        report = dict(mode="lint", file=path.name, profiles=list(profiles), args=list(run_args),
                      machine=platform.machine(), source=digest(original),
                      after=digest(together), passed=passed, checks=checks,
                      contexts="all" if exhaustive else "alone-and-last",
                      edits=[dict(rule=r["rule"], range=r["range"]) for r in rows])
        if inputs:
            report["inputs"] = [dict(sha256=digest(data), bytes=len(data),
                                     stdout_sha256=digest(output[0]))
                                for data, output in zip(cases, outputs)]
        else:
            report["stdout_sha256"] = digest(outputs[0][0])
        return report, patch


def check_compare_file(before_path, after_path, rounds, inputs=(), *,
                       profiles=DEFAULT_PROFILES, run_args=(), project_dir=None, goosew_flags=()):
    before_resolved = _require_goose_file(before_path, "before")
    after_resolved = _require_goose_file(after_path, "after")
    before_bytes = before_resolved.read_bytes()
    after_bytes = after_resolved.read_bytes()
    cases = _freeze_inputs(inputs)
    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp).resolve()
        tree_a = tmp_path / "tree-a"
        tree_b = tmp_path / "tree-b"
        work_root = tmp_path / "work"
        out_dir = tmp_path / "out"
        run_dir = tmp_path / "run"

        deps_a, _ = _probe_wasm_deps(before_resolved, profiles[0], goosew_flags, None, tmp_path)
        deps_b, _ = _probe_wasm_deps(after_resolved, profiles[0], goosew_flags, None, tmp_path)
        watched_deps = {
            p: p.read_bytes()
            for p in (*deps_a, *deps_b)
            if p.is_file() and not p.is_symlink()
        }

        if project_dir is not None:
            proj = project_dir.resolve(strict=True)
            if not proj.is_dir():
                raise ValueError(f"--project-dir is not a directory: {project_dir}")
            before_in_proj = _is_within(before_resolved, proj)
            after_in_proj = _is_within(after_resolved, proj)
            if before_in_proj and after_in_proj:
                rel_entry_a = before_resolved.relative_to(proj)
                rel_entry_b = after_resolved.relative_to(proj)
            elif before_in_proj:
                rel_entry_a = before_resolved.relative_to(proj)
                rel_entry_b = rel_entry_a
            elif after_in_proj:
                rel_entry_b = after_resolved.relative_to(proj)
                rel_entry_a = rel_entry_b
            else:
                rel_entry_a = Path(before_resolved.name)
                rel_entry_b = rel_entry_a
            _stage_project_files(
                proj, tree_a, entry=before_resolved if before_in_proj else None,
                deps=deps_a, scan_local=True, require_deps_inside=before_in_proj,
            )
            _stage_project_files(
                proj, tree_b, entry=after_resolved if after_in_proj else None,
                deps=deps_b, scan_local=True, require_deps_inside=after_in_proj,
            )
            if not before_in_proj:
                (tree_a / rel_entry_a).parent.mkdir(parents=True, exist_ok=True)
                (tree_a / rel_entry_a).write_bytes(before_bytes)
                watched_deps.update(_stage_referenced_assets(proj, tree_a, rel_entry_a, allow_source=True))
            if not after_in_proj:
                (tree_b / rel_entry_b).parent.mkdir(parents=True, exist_ok=True)
                (tree_b / rel_entry_b).write_bytes(after_bytes)
                watched_deps.update(_stage_referenced_assets(proj, tree_b, rel_entry_b, allow_source=True))
            reference_a = (proj, rel_entry_a) if before_in_proj else None
            reference_b = (proj, rel_entry_b) if after_in_proj else None
        else:
            rel_entry_a = Path(before_resolved.name)
            rel_entry_b = Path(after_resolved.name)
            _stage_project_files(
                before_resolved.parent, tree_a, entry=before_resolved,
                deps=deps_a, scan_local=bool(len(deps_a) > 1),
                require_deps_inside=True,
            )
            _stage_project_files(
                after_resolved.parent, tree_b, entry=after_resolved,
                deps=deps_b, scan_local=bool(len(deps_b) > 1),
                require_deps_inside=True,
            )
            (tree_a / rel_entry_a).parent.mkdir(parents=True, exist_ok=True)
            (tree_a / rel_entry_a).write_bytes(before_bytes)
            (tree_b / rel_entry_b).parent.mkdir(parents=True, exist_ok=True)
            (tree_b / rel_entry_b).write_bytes(after_bytes)
            reference_a = (before_resolved.parent, rel_entry_a)
            reference_b = (after_resolved.parent, rel_entry_b)

        report = _measure_ab(
            mode="compare-file",
            file_label=before_resolved.name,
            label=f"{before_resolved.name} -> {after_resolved.name}",
            work_root=work_root,
            out_dir=out_dir,
            run_dir=run_dir,
            rel_entry=rel_entry_a,
            rel_entry_b=rel_entry_b,
            tree_a=tree_a,
            tree_b=tree_b,
            profiles=profiles,
            rounds=rounds,
            inputs=inputs,
            cases=cases,
            run_args=run_args,
            before_digest=digest(before_bytes),
            after_digest=digest(after_bytes),
            flags_a=goosew_flags,
            flags_b=goosew_flags,
            reference_a=reference_a,
            reference_b=reference_b,
            extra_report=dict(
                before_file=str(before_resolved),
                after_file=str(after_resolved),
                before_sha256=digest(before_bytes),
                after_sha256=digest(after_bytes),
                **({"project_dir": str(project_dir.resolve())} if project_dir is not None else {}),
                **({"goosew_flags": list(goosew_flags)} if goosew_flags else {}),
            ),
        )
        if before_resolved.read_bytes() != before_bytes or after_resolved.read_bytes() != after_bytes:
            raise ValueError("benchmark changed during measurement")
        if any(not p.is_file() or p.read_bytes() != data for p, data in watched_deps.items()):
            raise ValueError("benchmark dependency changed during measurement")
        _verify_inputs_unchanged(inputs, cases)
        return report


def check_patch(entry, patch_path, rounds, inputs=(), *,
                profiles=DEFAULT_PROFILES, run_args=(), project_dir=None, goosew_flags=()):
    entry_resolved = _require_goose_file(entry)
    if not patch_path.is_file():
        raise ValueError(f"--patch must be a regular file: {patch_path}")
    patch_resolved = patch_path.resolve(strict=True)
    patch_bytes = patch_resolved.read_bytes()
    if not patch_bytes.strip():
        raise ValueError("patch file is empty")
    entry_bytes = entry_resolved.read_bytes()
    cases = _freeze_inputs(inputs)
    patch_relpaths, strip_level, deleted_header_paths = _parse_patch_paths(patch_bytes)

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp).resolve()
        deps, _ = _probe_wasm_deps(entry_resolved, profiles[0], goosew_flags, None, tmp_path)

        explicit_root = None
        if project_dir is None:
            # Prefer entry.parent if the patch targets exist there; otherwise
            # check the enclosing git root (standard `git diff` patches).
            git_root = _git_root(entry_resolved.parent)
            if git_root is not None and _is_within(entry_resolved, git_root):
                in_parent = sum((entry_resolved.parent / p).exists() for p in patch_relpaths)
                in_git = sum((git_root / p).exists() for p in patch_relpaths)
                if in_git > in_parent:
                    explicit_root = git_root
                elif in_parent == 0 and in_git == 0:
                    # Patch may only add brand-new files in subdirectories under git root.
                    parent_dirs = sum((entry_resolved.parent / p.parent).is_dir() for p in patch_relpaths)
                    git_dirs = sum((git_root / p.parent).is_dir() for p in patch_relpaths)
                    if git_dirs > parent_dirs:
                        explicit_root = git_root

        project_root = _resolve_project_root(entry_resolved, project_dir, deps, explicit_root=explicit_root)
        rel_entry = entry_resolved.relative_to(project_root)

        tree_a = tmp_path / "tree-a"
        tree_b = tmp_path / "tree-b"
        work_root = tmp_path / "work"
        out_dir = tmp_path / "out"
        run_dir = tmp_path / "run"

        _stage_project_files(
            project_root, tree_a, entry=entry_resolved, deps=deps,
            extra_relpaths=patch_relpaths, scan_local=True, require_deps_inside=True,
        )
        shutil.copytree(tree_a, tree_b, symlinks=True)
        _apply_patch_to_tree(tree_b, patch_bytes, strip_level)
        patched_files = _diff_tree_files(tree_a, tree_b)
        if not patched_files:
            raise ValueError("patch made no changes")
        if not (tree_b / rel_entry).is_file():
            raise ValueError(f"patch removed entry file {rel_entry}")
        deleted_in_tree = {
            p.relative_to(tree_a).as_posix()
            for p in tree_a.rglob("*")
            if (p.is_file() or p.is_symlink())
            and not (tree_b / p.relative_to(tree_a)).exists()
            and not (tree_b / p.relative_to(tree_a)).is_symlink()
        }
        deleted_paths = deleted_header_paths | deleted_in_tree
        # Stage any existing project assets newly referenced by reachable patched code,
        # without resurrecting paths explicitly deleted by the patch.
        staged_assets = _stage_referenced_assets(
            project_root, tree_b, rel_entry, allow_source=True, deleted_paths=deleted_paths,
        )

        report = _measure_ab(
            mode="patch",
            file_label=rel_entry.as_posix(),
            label=f"patch {patch_resolved.name}",
            work_root=work_root,
            out_dir=out_dir,
            run_dir=run_dir,
            rel_entry=rel_entry,
            tree_a=tree_a,
            tree_b=tree_b,
            profiles=profiles,
            rounds=rounds,
            inputs=inputs,
            cases=cases,
            run_args=run_args,
            before_digest=tree_digest(tree_a),
            after_digest=tree_digest(tree_b),
            flags_a=goosew_flags,
            flags_b=goosew_flags,
            reference_a=(project_root, rel_entry),
            extra_report=dict(
                patch_file=str(patch_resolved),
                patch_sha256=digest(patch_bytes),
                patched_files=patched_files,
                project_dir=str(project_root),
                **({"goosew_flags": list(goosew_flags)} if goosew_flags else {}),
            ),
        )
        if entry_resolved.read_bytes() != entry_bytes or patch_resolved.read_bytes() != patch_bytes:
            raise ValueError("benchmark or patch changed during measurement")
        if any(not p.is_file() or p.read_bytes() != data for p, data in staged_assets.items()):
            raise ValueError("benchmark asset changed during measurement")
        _verify_inputs_unchanged(inputs, cases)
        return report


def check_compare_git(entry, base_ref, rounds, inputs=(), *, head_ref=None,
                      profiles=DEFAULT_PROFILES, run_args=(), project_dir=None, goosew_flags=()):
    if not base_ref or not base_ref.strip() or base_ref.startswith("-"):
        raise ValueError(f"invalid git ref for --compare-git: {base_ref!r}")
    if head_ref is not None and (not head_ref.strip() or head_ref.startswith("-")):
        raise ValueError(f"invalid git ref for --head-ref: {head_ref!r}")
    cases = _freeze_inputs(inputs)
    if head_ref is not None:
        git_root, rel_entry = _resolve_git_entry_path(entry, project_dir)
        entry_resolved = None
        entry_bytes = None
    else:
        entry_resolved = _require_goose_file(entry)
        search_dir = project_dir.resolve(strict=True) if project_dir is not None else entry_resolved.parent
        if not search_dir.is_dir():
            raise ValueError(f"--project-dir is not a directory: {project_dir}")
        git_root = _git_root(search_dir)
        if git_root is None:
            raise ValueError(f"not inside a git repository: {search_dir}")
        if not _is_within(entry_resolved, git_root):
            raise ValueError(f"benchmark {entry_resolved} is outside git repository {git_root}")
        rel_entry = entry_resolved.relative_to(git_root)
        entry_bytes = entry_resolved.read_bytes()

    base_commit = _validate_git_ref(git_root, base_ref, "--compare-git")
    head_commit = _validate_git_ref(git_root, head_ref, "--head-ref") if head_ref is not None else None

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp).resolve()
        tree_a = tmp_path / "tree-a"
        tree_b = tmp_path / "tree-b"
        work_root = tmp_path / "work"
        out_dir = tmp_path / "out"
        run_dir = tmp_path / "run"

        # Archived Git revisions stay strictly independent of working-tree ignored files.
        _extract_git_archive(git_root, base_commit, tree_a)
        if not (tree_a / rel_entry).is_file():
            raise ValueError(f"{rel_entry.as_posix()} not found in {base_ref}")

        if head_commit is not None:
            _extract_git_archive(git_root, head_commit, tree_b)
            if not (tree_b / rel_entry).is_file():
                raise ValueError(f"{rel_entry.as_posix()} not found in {head_ref}")
            head_label = head_ref
        else:
            _stage_git_working_tree(git_root, tree_b)
            if not (tree_b / rel_entry).exists() and not (tree_b / rel_entry).is_symlink():
                _copy_relative_entry(git_root, rel_entry, tree_b)
            # Supplement only non-source embedded assets referenced by the working tree
            # (combining reachable static scan + compiler --check --wasm-deps with sources excluded),
            # never .goose/.build sources or resolved targets of .goose imports.
            wt_assets, _ = _probe_check_deps(entry_resolved, tmp_path, include_sources=False)
            _stage_referenced_assets(
                git_root, tree_b, rel_entry, allow_source=False, extra_asset_paths=wt_assets,
            )
            head_label = "working-tree"

        report = _measure_ab(
            mode="compare-git",
            file_label=rel_entry.as_posix(),
            label=f"{base_ref} -> {head_label}",
            work_root=work_root,
            out_dir=out_dir,
            run_dir=run_dir,
            rel_entry=rel_entry,
            tree_a=tree_a,
            tree_b=tree_b,
            profiles=profiles,
            rounds=rounds,
            inputs=inputs,
            cases=cases,
            run_args=run_args,
            before_digest=tree_digest(tree_a),
            after_digest=tree_digest(tree_b),
            flags_a=goosew_flags,
            flags_b=goosew_flags,
            reference_a=None,
            extra_report=dict(
                base_ref=base_ref,
                base_commit=base_commit,
                head_ref=head_label,
                head_commit=head_commit,
                project_dir=str(git_root),
                **({"goosew_flags": list(goosew_flags)} if goosew_flags else {}),
            ),
        )
        if entry_bytes is not None and entry_resolved.read_bytes() != entry_bytes:
            raise ValueError("benchmark changed during measurement")
        _verify_inputs_unchanged(inputs, cases)
        return report


def check_compare_flags(entry, flags_a_raw, flags_b_raw, rounds, inputs=(), *,
                        profiles=DEFAULT_PROFILES, run_args=(), project_dir=None):
    entry_resolved = _require_goose_file(entry)
    flags_a = parse_goosew_flags(flags_a_raw)
    flags_b = parse_goosew_flags(flags_b_raw)
    if flags_a == flags_b:
        raise ValueError("--compare-flags requires two distinct flag sets")
    entry_bytes = entry_resolved.read_bytes()
    cases = _freeze_inputs(inputs)

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp).resolve()
        deps, _ = _probe_wasm_deps(entry_resolved, profiles[0], flags_a, None, tmp_path)
        if not deps:
            deps, _ = _probe_wasm_deps(entry_resolved, profiles[0], flags_b, None, tmp_path)
        project_root = _resolve_project_root(entry_resolved, project_dir, deps)
        rel_entry = entry_resolved.relative_to(project_root)

        tree = tmp_path / "tree"
        work_root = tmp_path / "work"
        out_dir = tmp_path / "out"
        run_dir = tmp_path / "run"

        _stage_project_files(
            project_root, tree, entry=entry_resolved, deps=deps,
            scan_local=bool(project_dir is not None or len(deps) > 1),
            require_deps_inside=True,
        )
        source_hash = tree_digest(tree)
        left_label = " ".join(flags_a) if flags_a else "(default)"
        right_label = " ".join(flags_b) if flags_b else "(default)"

        report = _measure_ab(
            mode="compare-flags",
            file_label=rel_entry.as_posix(),
            label=f"flags {left_label} -> {right_label}",
            work_root=work_root,
            out_dir=out_dir,
            run_dir=run_dir,
            rel_entry=rel_entry,
            tree_a=tree,
            tree_b=tree,
            profiles=profiles,
            rounds=rounds,
            inputs=inputs,
            cases=cases,
            run_args=run_args,
            before_digest=digest(json.dumps(list(flags_a)).encode()),
            after_digest=digest(json.dumps(list(flags_b)).encode()),
            flags_a=flags_a,
            flags_b=flags_b,
            reference_a=(project_root, rel_entry),
            extra_report=dict(
                source=source_hash,
                flags_before=list(flags_a),
                flags_after=list(flags_b),
                project_dir=str(project_root),
            ),
            extra_check=dict(
                flags_before=list(flags_a),
                flags_after=list(flags_b),
            ),
        )
        if entry_resolved.read_bytes() != entry_bytes:
            raise ValueError("benchmark changed during measurement")
        _verify_inputs_unchanged(inputs, cases)
        return report


def check_compare_goosew(entry, goosew_a_spec, goosew_b_spec, rounds, inputs=(), *,
                         profiles=DEFAULT_PROFILES, run_args=(), project_dir=None, goosew_flags=()):
    entry_resolved = _require_goose_file(entry)
    goosew_a = resolve_compiler(goosew_a_spec)
    goosew_b = resolve_compiler(goosew_b_spec)
    meta_a = compiler_metadata(goosew_a)
    meta_b = compiler_metadata(goosew_b)
    entry_bytes = entry_resolved.read_bytes()
    cases = _freeze_inputs(inputs)

    with tempfile.TemporaryDirectory() as tmp:
        tmp_path = Path(tmp).resolve()
        deps, _ = _probe_wasm_deps(entry_resolved, profiles[0], goosew_flags, goosew_a, tmp_path)
        if not deps:
            deps, _ = _probe_wasm_deps(entry_resolved, profiles[0], goosew_flags, goosew_b, tmp_path)
        project_root = _resolve_project_root(entry_resolved, project_dir, deps)
        rel_entry = entry_resolved.relative_to(project_root)

        tree = tmp_path / "tree"
        work_root = tmp_path / "work"
        out_dir = tmp_path / "out"
        run_dir = tmp_path / "run"

        _stage_project_files(
            project_root, tree, entry=entry_resolved, deps=deps,
            scan_local=bool(project_dir is not None or len(deps) > 1),
            require_deps_inside=True,
        )
        source_hash = tree_digest(tree)
        label_a = meta_a["version"] or goosew_a.name
        label_b = meta_b["version"] or goosew_b.name
        if label_a == label_b:
            label_a = str(goosew_a)
            label_b = str(goosew_b)

        report = _measure_ab(
            mode="compare-goosew",
            file_label=rel_entry.as_posix(),
            label=f"goosew {label_a} -> {label_b}",
            work_root=work_root,
            out_dir=out_dir,
            run_dir=run_dir,
            rel_entry=rel_entry,
            tree_a=tree,
            tree_b=tree,
            profiles=profiles,
            rounds=rounds,
            inputs=inputs,
            cases=cases,
            run_args=run_args,
            before_digest=meta_a["sha256"],
            after_digest=meta_b["sha256"],
            flags_a=goosew_flags,
            flags_b=goosew_flags,
            goosew_a=goosew_a,
            goosew_b=goosew_b,
            reference_a=(project_root, rel_entry),
            extra_report=dict(
                source=source_hash,
                goosew_before=meta_a,
                goosew_after=meta_b,
                project_dir=str(project_root),
                **({"goosew_flags": list(goosew_flags)} if goosew_flags else {}),
            ),
        )
        if entry_resolved.read_bytes() != entry_bytes:
            raise ValueError("benchmark changed during measurement")
        _verify_inputs_unchanged(inputs, cases)
        return report


def normalize_argv(argv):
    """Rewrite flag-like string option values so argparse does not treat them as options."""
    out = []
    compare_flags_pairs = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--":
            out.extend(argv[i:])
            break
        if arg in ("--profiles", "--args", "--goosew-flags") and i + 1 < len(argv):
            out.append(f"{arg}={argv[i + 1]}")
            i += 2
            continue
        if arg == "--compare-flags" and i + 2 < len(argv):
            compare_flags_pairs.append([argv[i + 1], argv[i + 2]])
            out.extend(["--compare-flags", "A", "B"])
            i += 3
            continue
        out.append(arg)
        i += 1
    return out, compare_flags_pairs


def _format_text_report(report, stream):
    mode = report.get("mode", "lint")
    if mode == "lint":
        if report.get("profiles") and report["profiles"] != list(DEFAULT_PROFILES):
            print("profiles:", ", ".join(report["profiles"]), file=stream)
        if report["contexts"] != "all":
            print("Testing each edit alone and added last, plus the full patch. "
                  "Use up to four edits for every subset.", file=stream)
        for result in report["checks"]:
            base = result["baseline_edits"]
            names = ", ".join(f"{i+1} {report['edits'][i]['rule']}"
                              for i in result["edits"] if i not in base)
            if base:
                names += " added to " + ", ".join(str(i+1) for i in base)
            if "input" in result:
                names = f"input {result['input'] + 1} · " + names
            print(result["profile"], names, "elapsed %", result["paired_percent"][1],
                  "CPU %", result["cpu"]["paired_percent"][1],
                  "passed" if result["passed"] else "gain unconfirmed", file=stream)
            if result["identical"]:
                print("  identical compiled output", ", ".join(result["identical"]), file=stream)
            for g in result["groups"]:
                if not g["passed"]:
                    print(" ", g["metric"], g["order"], g["wins"], "of", g["pairs"],
                          "pairs gained at least 2%, total %", g["total_percent"],
                          "p90 ms", *g["p90_ms"], file=stream)
                    for phase, part in zip(("first", "second"), g["halves"]):
                        if not part["passed"]:
                            print("   ", phase, "half", part["wins"], "of", part["pairs"],
                                  "pairs gained at least 2%, total %", part["total_percent"], file=stream)
        return

    print(f"mode: {mode} · profiles: {', '.join(report['profiles'])}", file=stream)
    if report.get("args"):
        print("args:", " ".join(report["args"]), file=stream)
    if "inputs" in report:
        digests = ", ".join(
            f"input {i + 1}={item['stdout_sha256'][:12]}"
            for i, item in enumerate(report["inputs"])
        )
        print(f"output verified (exit 0): {digests}", file=stream)
    else:
        print(f"output verified (exit 0): stdout sha256={report['stdout_sha256'][:12]}", file=stream)
    for result in report["checks"]:
        name = result["label"]
        if "input" in result:
            name = f"input {result['input'] + 1} · " + name
        print(
            result["profile"], name,
            "elapsed %", result["paired_percent"][1],
            "CPU %", result["cpu"]["paired_percent"][1],
            "passed" if result["passed"] else "gain unconfirmed",
            file=stream,
        )
        if result["identical"]:
            print("  identical compiled output:", ", ".join(result["identical"]), file=stream)
        for g in result["groups"]:
            halves_text = ", ".join(
                f"{phase}={'pass' if part['passed'] else 'fail'}({part['wins']}/{part['pairs']} {part['total_percent']}%)"
                for phase, part in zip(("h1", "h2"), g["halves"])
            )
            status = "PASS" if g["passed"] else "FAIL"
            print(
                f"  {g['metric']} {g['order']}: median {g['median_ms'][0]}->{g['median_ms'][1]} ms "
                f"({g['median_percent']}%), total {g['total_percent']}%, "
                f"wins {g['wins']}/{g['pairs']}, p90 {g['p90_ms'][0]}->{g['p90_ms'][1]} ms, "
                f"halves [{halves_text}] {status}",
                file=stream,
            )


def build_parser():
    parser = argparse.ArgumentParser(
        prog="goose-tools verify-gain",
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Exits 0 on a measured gain (or with --allow-regression-report when runs succeed), "
            "1 if unconfirmed or 2 on error/output mismatch. "
            "Only a passing --diff writes a patch. Never changes source files."
        ),
    )
    parser.add_argument(
        "benchmark", nargs="?", type=Path,
        help="Trusted .goose entry file. Compiled and executed (omit with --compare-file).",
    )
    compare = parser.add_mutually_exclusive_group()
    compare.add_argument(
        "--compare-file", nargs=2, type=Path, metavar=("BEFORE.goose", "AFTER.goose"),
        help="Compare two .goose source files directly.",
    )
    compare.add_argument(
        "--patch", type=Path, metavar="FILE",
        help="Apply a unified diff patch in an isolated scratch copy of the project.",
    )
    compare.add_argument(
        "--compare-git", metavar="BASE_REF",
        help="Export BASE_REF via git archive and compare against working tree (or --head-ref).",
    )
    compare.add_argument(
        "--compare-flags", nargs=2, metavar=("FLAGS_A", "FLAGS_B"),
        help="Compare two goosew codegen flag strings on the same benchmark.",
    )
    compare.add_argument(
        "--compare-goosew", nargs=2, metavar=("GOOSEW_A", "GOOSEW_B"),
        help="Compare two goosew compiler binaries on the same benchmark.",
    )
    parser.add_argument(
        "--head-ref", metavar="HEAD_REF",
        help="Second git ref for --compare-git (default: current working tree).",
    )
    parser.add_argument(
        "--project-dir", type=Path, metavar="DIR",
        help="Project root for multi-file staging (default: entry directory, or git root for --compare-git).",
    )
    parser.add_argument(
        "--profiles", default="-O0,-O2", metavar="LIST",
        help="Comma-separated optimization profiles from -O0,-O1,-O2 (default: -O0,-O2).",
    )
    parser.add_argument(
        "--args", default="", metavar="STR",
        help="Extra runtime argv string passed to the compiled benchmark after --.",
    )
    parser.add_argument(
        "--goosew-flags", default="", metavar="FLAGS",
        help="Common extra goosew codegen flags for both variants (disallowed with --compare-flags/--diff).",
    )
    parser.add_argument(
        "--rounds", type=int, default=32,
        help="Even number of pairs, at least 32.",
    )
    parser.add_argument(
        "--input", type=Path, action="append", default=[], metavar="FILE",
        help="Feed this file to stdin. Repeat for independent required cases. Default: empty stdin.",
    )
    parser.add_argument(
        "--allow-regression-report", action="store_true",
        help="Exit 0 after a clean measurement even when gain is unconfirmed; output mismatch still exits 2.",
    )
    out_mode = parser.add_mutually_exclusive_group()
    out_mode.add_argument("--json", action="store_true", help="Include all samples and SHA-256 digests.")
    out_mode.add_argument(
        "--diff", action="store_true",
        help="Print the CLI patch relative to the file's directory only if all checks pass (lint mode only).",
    )
    return parser


def main(argv=None):
    parser = build_parser()
    raw_argv = sys.argv[1:] if argv is None else list(argv)
    norm_argv, compare_flags_pairs = normalize_argv(raw_argv)
    args = parser.parse_args(norm_argv)

    if len(compare_flags_pairs) > 1:
        parser.error("--compare-flags may only be specified once")
    if args.compare_flags is not None and compare_flags_pairs:
        args.compare_flags = compare_flags_pairs[0]

    if args.rounds < 32 or args.rounds % 2:
        parser.error("--rounds must be even and at least 32")

    try:
        profiles = parse_profiles(args.profiles)
        run_args = parse_run_args(args.args)
        goosew_flags = parse_goosew_flags(args.goosew_flags)
    except ValueError as err:
        parser.error(str(err))

    general_mode = any((
        args.compare_file is not None,
        args.patch is not None,
        args.compare_git is not None,
        args.compare_flags is not None,
        args.compare_goosew is not None,
    ))

    if args.head_ref is not None and args.compare_git is None:
        parser.error("--head-ref requires --compare-git")
    if args.diff and general_mode:
        parser.error("--diff is only supported in default lint-edit mode")
    if args.diff and args.allow_regression_report:
        parser.error("--allow-regression-report cannot be combined with --diff")
    if args.diff and goosew_flags:
        parser.error("--goosew-flags cannot be combined with --diff")
    if args.compare_flags is not None and goosew_flags:
        parser.error("--goosew-flags cannot be combined with --compare-flags")
    if not general_mode and args.project_dir is not None:
        parser.error("--project-dir is only supported with comparison modes")
    if not general_mode and goosew_flags:
        parser.error("--goosew-flags is only supported with comparison modes")

    if args.compare_file is not None:
        if args.benchmark is not None:
            parser.error("do not pass a positional benchmark with --compare-file")
    elif args.compare_git is not None and args.head_ref is not None:
        if args.benchmark is None or args.benchmark.suffix != ".goose":
            parser.error("expected a trusted .goose benchmark path")
    else:
        if args.benchmark is None or args.benchmark.suffix != ".goose" or not args.benchmark.is_file():
            parser.error("expected a trusted .goose benchmark file")

    patch = b""
    try:
        if args.compare_file is not None:
            report = check_compare_file(
                args.compare_file[0], args.compare_file[1], args.rounds, args.input,
                profiles=profiles, run_args=run_args,
                project_dir=args.project_dir, goosew_flags=goosew_flags,
            )
        elif args.patch is not None:
            report = check_patch(
                args.benchmark, args.patch, args.rounds, args.input,
                profiles=profiles, run_args=run_args,
                project_dir=args.project_dir, goosew_flags=goosew_flags,
            )
        elif args.compare_git is not None:
            report = check_compare_git(
                args.benchmark, args.compare_git, args.rounds, args.input,
                head_ref=args.head_ref, profiles=profiles, run_args=run_args,
                project_dir=args.project_dir, goosew_flags=goosew_flags,
            )
        elif args.compare_flags is not None:
            report = check_compare_flags(
                args.benchmark, args.compare_flags[0], args.compare_flags[1], args.rounds, args.input,
                profiles=profiles, run_args=run_args, project_dir=args.project_dir,
            )
        elif args.compare_goosew is not None:
            report = check_compare_goosew(
                args.benchmark, args.compare_goosew[0], args.compare_goosew[1], args.rounds, args.input,
                profiles=profiles, run_args=run_args,
                project_dir=args.project_dir, goosew_flags=goosew_flags,
            )
        else:
            report, patch = check(
                args.benchmark, args.rounds, args.diff, args.input,
                profiles=profiles, run_args=run_args,
            )
    except (AssertionError, KeyError, OSError, subprocess.SubprocessError, ValueError) as err:
        parser.error(str(err) or "failed to verify the benchmark or edit set")

    if args.json:
        print(json.dumps(report))
    else:
        stream = sys.stderr if args.diff else sys.stdout
        _format_text_report(report, stream)

    if not report["passed"]:
        return 0 if args.allow_regression_report else 1
    if args.diff:
        sys.stdout.buffer.write(patch)
    return 0


if __name__ == "__main__":
    sys.exit(main())
