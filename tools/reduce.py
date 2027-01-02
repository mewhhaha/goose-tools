#!/usr/bin/env python3
"""Syntax-aware delta debugger / test-case reducer for Goose programs.

Combines the real Goose lexer/parser (`goose-tools syntax-spans`) with a
multi-pass hierarchical ddmin reduction driver and candidate hash memoization.

WARNING: `--cmd`, `--diff-opt`, and `--diff-compiler --run` execute the
oracle command and/or compiled candidate program. Run those modes only on
trusted code.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
from dataclasses import dataclass, field
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
DEFAULT_TOOL = ROOT / "bin/goose-tools"
SAFE_FILENAME_RE = re.compile(r"^[A-Za-z0-9._-]+\.goose$")
IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_:]*(?:<.*>)?$")
SIMPLE_BIND_IDENT_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)?$")
EMBED_CALL_LIT_RE = re.compile(rb'\bembed_(?:file|shader)\s*\(\s*"([^"\\\r\n]+)"\s*\)')
CONST_BIND_RE = re.compile(
    r"^\s*(?:const|let)\s+([A-Za-z_][A-Za-z0-9_]*(?:::[A-Za-z_][A-Za-z0-9_]*)?)"
    r"(?:\s*:\s*[^=]+?)?\s*=\s*(.+?)\s*;?\s*$",
    re.DOTALL,
)
REL_IMPORT_RE = re.compile(rb"^import\s*\.")
SINGLE_VALUE_OPTS = frozenset({
    "--cmd", "--match", "--stdlib", "--timeout", "--max-steps", "--output",
})
INT_PRIMS = frozenset({
    "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "varint",
})
FLOAT_PRIMS = frozenset({"f32", "f64"})


class _StopReduction(Exception):
    """Raised internally when --max-steps budget is exhausted."""


def run_proc(
    cmd: list[str] | str,
    *,
    shell: bool = False,
    executable: str | None = None,
    cwd: Path | str | None = None,
    env: dict[str, str] | None = None,
    timeout: float = 10.0,
    stdin_bytes: bytes = b"",
) -> tuple[int | None, bytes, bytes, bool]:
    """Run a subprocess in its own process group with a clean timeout kill."""
    proc = subprocess.Popen(
        cmd,
        shell=shell,
        executable=executable,
        cwd=cwd,
        env=env,
        stdin=subprocess.PIPE if stdin_bytes else subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(
            input=stdin_bytes if stdin_bytes else None,
            timeout=timeout,
        )
        return proc.returncode, out, err, False
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            out, err = proc.communicate(timeout=2.0)
        except subprocess.TimeoutExpired:
            out, err = b"", b""
        return None, out, err, True


def resolve_executable(name: str, caller_cwd: Path) -> str:
    """Resolve an executable path relative to caller_cwd or PATH."""
    p = Path(name)
    if p.is_absolute():
        if p.is_file() and os.access(p, os.X_OK):
            return str(p)
        raise ValueError(f"executable not found or not executable: {name}")
    if "/" in name:
        cand = (caller_cwd / p).resolve()
        if cand.is_file() and os.access(cand, os.X_OK):
            return str(cand)
        raise ValueError(f"executable not found or not executable: {name}")
    found = shutil.which(name)
    if found:
        return str(Path(found).resolve())
    raise ValueError(f"executable not found in PATH: {name}")


class Oracle:
    name: str = "oracle"

    def __init__(self) -> None:
        self.last_reason: str = ""

    def check(self, candidate: Path) -> bool:
        raise NotImplementedError


def _parse_heredoc_op(shell_cmd: str, i: int) -> tuple[str, bool, bool, int] | None:
    """Parse `<<[-]?word` starting at `i` (at `<<`). Returns (delim, strip_tabs, is_quoted, end)."""
    n = len(shell_cmd)
    if not shell_cmd.startswith("<<", i) or shell_cmd.startswith("<<<", i):
        return None
    j = i + 2
    strip_tabs = False
    if j < n and shell_cmd[j] == "-":
        strip_tabs = True
        j += 1
    while j < n and shell_cmd[j] in (" ", "\t"):
        j += 1
    if j >= n:
        return None
    delim_chars: list[str] = []
    is_quoted = False
    stop_chars = set(" \t\r\n;|&()<>")
    while j < n and shell_cmd[j] not in stop_chars:
        ch = shell_cmd[j]
        if ch == "\\":
            is_quoted = True
            if j + 1 < n and shell_cmd[j + 1] != "\n":
                delim_chars.append(shell_cmd[j + 1])
                j += 2
            else:
                j += 1
        elif ch == "'":
            is_quoted = True
            j += 1
            while j < n and shell_cmd[j] != "'":
                delim_chars.append(shell_cmd[j])
                j += 1
            if j < n:
                j += 1
        elif ch == '"':
            is_quoted = True
            j += 1
            while j < n and shell_cmd[j] != '"':
                if shell_cmd[j] == "\\" and j + 1 < n and shell_cmd[j + 1] in ('"', "\\", "$", "`"):
                    delim_chars.append(shell_cmd[j + 1])
                    j += 2
                else:
                    delim_chars.append(shell_cmd[j])
                    j += 1
            if j < n:
                j += 1
        else:
            delim_chars.append(ch)
            j += 1
    delim = "".join(delim_chars)
    if not delim:
        return None
    return delim, strip_tabs, is_quoted, j


def expand_file_placeholder(shell_cmd: str, candidate: Path) -> str:
    """Replace `{file}` using `$GOOSE_REDUCE_FILE` (or literal path in quoted heredocs)."""
    path_str = str(candidate)
    out: list[str] = []
    stack: list[str] = ["normal"]
    pending_heredocs: list[tuple[str, bool, bool]] = []
    i = 0
    n = len(shell_cmd)
    while i < n:
        top = stack[-1]
        if shell_cmd.startswith("{file}", i):
            if top in ("dquote", "bquote_dquote"):
                out.append("${GOOSE_REDUCE_FILE}")
            elif top == "squote":
                if "bquote" in stack and "dquote" in stack:
                    out.append('\'\\"${GOOSE_REDUCE_FILE}\\"\'')
                else:
                    out.append('\'"${GOOSE_REDUCE_FILE}"\'')
            elif top == "bquote" and "dquote" in stack:
                out.append('\\"${GOOSE_REDUCE_FILE}\\"')
            else:
                out.append('"${GOOSE_REDUCE_FILE}"')
            i += 6
            continue
        ch = shell_cmd[i]
        if top == "squote":
            if ch == "'":
                stack.pop()
            out.append(ch)
            i += 1
        elif top == "bquote_dquote":
            if ch == "\\" and i + 1 < n:
                nxt = shell_cmd[i + 1]
                out.append(shell_cmd[i:i + 2])
                i += 2
                if nxt == '"':
                    stack.pop()
                continue
            if ch == "`":
                # Unclosed inner escaped quote before closing backtick.
                stack.pop()
                if stack and stack[-1] == "bquote":
                    stack.pop()
                out.append(ch)
                i += 1
                continue
            out.append(ch)
            i += 1
        elif top == "dquote":
            if ch == "\\" and i + 1 < n and shell_cmd[i + 1] in ('"', "\\", "$", "`", "\n"):
                out.append(shell_cmd[i:i + 2])
                i += 2
                continue
            if ch == '"':
                stack.pop()
                out.append(ch)
                i += 1
            elif shell_cmd.startswith("$(", i):
                stack.append("cmdsub")
                out.append("$(")
                i += 2
            elif ch == "`":
                stack.append("bquote")
                out.append(ch)
                i += 1
            else:
                out.append(ch)
                i += 1
        else:  # normal, cmdsub, paren, bquote
            if top == "bquote" and "dquote" in stack and ch == "\\" and i + 1 < n:
                nxt = shell_cmd[i + 1]
                out.append(shell_cmd[i:i + 2])
                i += 2
                if nxt == '"':
                    stack.append("bquote_dquote")
                continue
            if ch == "\\" and i + 1 < n:
                out.append(shell_cmd[i:i + 2])
                i += 2
                continue
            if ch == "\n" and pending_heredocs:
                out.append(ch)
                i += 1
                for delim, strip_tabs, is_quoted in pending_heredocs:
                    while i < n:
                        nl = shell_cmd.find("\n", i)
                        if nl < 0:
                            line = shell_cmd[i:]
                            i = n
                        else:
                            line = shell_cmd[i:nl + 1]
                            i = nl + 1
                        body_check = line.rstrip("\r\n")
                        if strip_tabs:
                            body_check = body_check.lstrip("\t")
                        if body_check == delim:
                            out.append(line)
                            break
                        if is_quoted:
                            out.append(line.replace("{file}", path_str))
                        else:
                            out.append(line.replace("{file}", "${GOOSE_REDUCE_FILE}"))
                pending_heredocs.clear()
                continue
            if top != "bquote" and shell_cmd.startswith("<<", i):
                parsed_hd = _parse_heredoc_op(shell_cmd, i)
                if parsed_hd is not None:
                    delim, strip_tabs, is_quoted, end_idx = parsed_hd
                    pending_heredocs.append((delim, strip_tabs, is_quoted))
                    out.append(shell_cmd[i:end_idx])
                    i = end_idx
                    continue
            if ch == "'":
                stack.append("squote")
                out.append(ch)
                i += 1
            elif ch == '"':
                stack.append("dquote")
                out.append(ch)
                i += 1
            elif shell_cmd.startswith("$(", i):
                stack.append("cmdsub")
                out.append("$(")
                i += 2
            elif ch == "(" and top in ("cmdsub", "paren"):
                stack.append("paren")
                out.append(ch)
                i += 1
            elif ch == ")" and top in ("cmdsub", "paren"):
                stack.pop()
                out.append(ch)
                i += 1
            elif ch == "`":
                if top == "bquote":
                    stack.pop()
                else:
                    stack.append("bquote")
                out.append(ch)
                i += 1
            else:
                out.append(ch)
                i += 1
    return "".join(out)


def write_candidate_safe(candidate_path: Path, data: bytes) -> None:
    """Atomically write candidate bytes without ever following a symlink."""
    parent = candidate_path.parent
    fd, tmp_name = tempfile.mkstemp(prefix=".cand-", dir=parent)
    try:
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(data)
        except BaseException:
            try:
                os.close(fd)
            except OSError:
                pass
            raise
        os.replace(tmp_name, candidate_path)
    except BaseException:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def paths_alias(entry: Path, output: Path) -> bool:
    """Return True if `output` resolves to the same file as `entry`."""
    entry_real = os.path.realpath(entry)
    output_real = os.path.realpath(output)
    if entry_real == output_real:
        return True
    try:
        if output.exists() and os.path.samefile(entry, output):
            return True
    except OSError:
        pass
    return False


def normalize_argv(argv: list[str]) -> list[str]:
    """Normalize `--opt -O0|-O1|-O2` to `--opt=-O0|-O1|-O2` before argparse."""
    out: list[str] = []
    i = 0
    n = len(argv)
    while i < n:
        arg = argv[i]
        if arg == "--":
            out.extend(argv[i:])
            break
        if arg in SINGLE_VALUE_OPTS:
            out.append(arg)
            if i + 1 < n:
                out.append(argv[i + 1])
            i += 2
            continue
        if arg == "--diff-compiler":
            out.append(arg)
            for k in (1, 2):
                if i + k < n:
                    out.append(argv[i + k])
            i += 3
            continue
        if arg == "--opt" and i + 1 < n and argv[i + 1] in ("-O0", "-O1", "-O2"):
            out.append(f"--opt={argv[i + 1]}")
            i += 2
            continue
        out.append(arg)
        i += 1
    return out


class CmdOracle(Oracle):
    name = "cmd"

    def __init__(self, shell_cmd: str, timeout: float, caller_cwd: Path) -> None:
        super().__init__()
        self.shell_cmd = shell_cmd
        self.timeout = timeout
        self.caller_cwd = caller_cwd
        self.base_env = dict(os.environ, GOOSEW_DAEMON="0")

    def check(self, candidate: Path) -> bool:
        env = dict(self.base_env, GOOSE_REDUCE_FILE=str(candidate))
        if "{file}" in self.shell_cmd:
            cmd = expand_file_placeholder(self.shell_cmd, candidate)
        elif "GOOSE_REDUCE_FILE" in self.shell_cmd:
            cmd = self.shell_cmd
        else:
            cmd = f"{self.shell_cmd} {shlex.quote(str(candidate))}"
        rc, out, err, timed_out = run_proc(
            cmd,
            shell=True,
            cwd=self.caller_cwd,
            env=env,
            timeout=self.timeout,
        )
        if timed_out:
            self.last_reason = f"command timed out after {self.timeout}s"
            return False
        if rc != 0:
            snippet = (err or out).decode("utf-8", "replace").strip().splitlines()
            tail = f": {snippet[0]}" if snippet else ""
            self.last_reason = f"command exited with status {rc}{tail}"
            return False
        self.last_reason = ""
        return True


def _compile_goose(
    goosew: str,
    candidate: Path,
    wasm_out: Path | None,
    *,
    check_only: bool,
    opt: str | None,
    stdlib: str | None,
    timeout: float,
    env: dict[str, str],
) -> tuple[int | None, bytes, bytes, bool]:
    if wasm_out is not None and wasm_out.exists():
        wasm_out.unlink()
    cmd = [goosew]
    if check_only:
        cmd.append("--check")
        if stdlib:
            cmd.extend(["--stdlib", stdlib])
        cmd.append(str(candidate))
    else:
        assert wasm_out is not None
        cmd.extend([
            str(candidate),
            "--target",
            "wasm-direct",
            "--wasm-bundled-host",
        ])
        if opt:
            cmd.append(opt)
        if stdlib:
            cmd.extend(["--stdlib", stdlib])
        cmd.extend(["-o", str(wasm_out)])
    return run_proc(cmd, cwd=candidate.parent, env=env, timeout=timeout)


def _aot_and_run(
    wtime: str,
    wasm: Path,
    elf: Path,
    timeout: float,
    env: dict[str, str],
) -> tuple[bool, int | None, bytes, bytes, bool, str]:
    """AOT compile wasm with wtime-aot and execute elf.

    Returns (aot_ok, run_rc, run_out, run_err, timed_out, reason).
    """
    if elf.exists():
        elf.unlink()
    arc, aout, aerr, ato = run_proc(
        [wtime, str(wasm), "--backend", "x64", "-o", str(elf)],
        cwd=wasm.parent,
        env=env,
        timeout=timeout,
    )
    if ato:
        return False, None, b"", b"", True, f"wtime-aot timed out after {timeout}s"
    if arc != 0:
        msg = (aerr or aout).decode("utf-8", "replace").strip()
        return False, None, b"", b"", False, f"wtime-aot exited {arc}: {msg[:200]}"
    rrc, rout, rerr, rto = run_proc(
        ["candidate"],
        executable=str(elf),
        cwd=wasm.parent,
        env=env,
        timeout=timeout,
    )
    if rto:
        return True, None, b"", b"", True, f"program execution timed out after {timeout}s"
    return True, rrc, rout, rerr, False, ""


class CrashOracle(Oracle):
    name = "crash"

    def __init__(
        self,
        goosew: str,
        match_pattern: str | None,
        check_only: bool,
        opt: str | None,
        stdlib: str | None,
        timeout: float,
        work_dir: Path,
    ) -> None:
        super().__init__()
        self.goosew = goosew
        self.match_re = re.compile(match_pattern) if match_pattern is not None else None
        self.match_pattern = match_pattern
        self.check_only = check_only
        self.opt = opt
        self.stdlib = stdlib
        self.timeout = timeout
        self.wasm_out = work_dir / "crash_out.wasm"
        self.env = dict(os.environ, GOOSEW_DAEMON="0")

    def check(self, candidate: Path) -> bool:
        rc, out, err, timed_out = _compile_goose(
            self.goosew,
            candidate,
            None if self.check_only else self.wasm_out,
            check_only=self.check_only,
            opt=self.opt,
            stdlib=self.stdlib,
            timeout=self.timeout,
            env=self.env,
        )
        if timed_out:
            self.last_reason = f"goosew timed out after {self.timeout}s"
            return False
        if rc == 0:
            self.last_reason = "goosew exited 0 (no crash or error)"
            return False
        if self.match_re is not None:
            combined = (out + err).decode("utf-8", "replace")
            if self.match_re.search(combined) is None:
                self.last_reason = (
                    f"goosew exited {rc}, but output did not match /{self.match_pattern}/"
                )
                return False
        self.last_reason = ""
        return True


class DiffOptOracle(Oracle):
    name = "diff-opt"

    def __init__(
        self,
        goosew: str,
        wtime: str,
        include_compile_diff: bool,
        stdlib: str | None,
        timeout: float,
        work_dir: Path,
    ) -> None:
        super().__init__()
        self.goosew = goosew
        self.wtime = wtime
        self.include_compile_diff = include_compile_diff
        self.stdlib = stdlib
        self.timeout = timeout
        self.wasm_o0 = work_dir / "opt_o0.wasm"
        self.wasm_o2 = work_dir / "opt_o2.wasm"
        self.run_elf = work_dir / "run.elf"
        self.env = dict(os.environ, GOOSEW_DAEMON="0")

    def check(self, candidate: Path) -> bool:
        rc0, _, _, to0 = _compile_goose(
            self.goosew,
            candidate,
            self.wasm_o0,
            check_only=False,
            opt="-O0",
            stdlib=self.stdlib,
            timeout=self.timeout,
            env=self.env,
        )
        rc2, _, _, to2 = _compile_goose(
            self.goosew,
            candidate,
            self.wasm_o2,
            check_only=False,
            opt="-O2",
            stdlib=self.stdlib,
            timeout=self.timeout,
            env=self.env,
        )
        if to0 or to2:
            self.last_reason = f"compilation timed out after {self.timeout}s"
            return False
        if (rc0 == 0) != (rc2 == 0):
            if self.include_compile_diff:
                self.last_reason = ""
                return True
            self.last_reason = (
                f"compile status differed (-O0 exited {rc0}, -O2 exited {rc2}); "
                "pass --include-compile-diff to treat compile diffs as interesting"
            )
            return False
        if rc0 != 0:
            self.last_reason = f"both -O0 and -O2 failed to compile (exit {rc0}, {rc2})"
            return False

        aok0, rrc0, rout0, rerr0, rto0, msg0 = _aot_and_run(
            self.wtime, self.wasm_o0, self.run_elf, self.timeout, self.env
        )
        aok2, rrc2, rout2, rerr2, rto2, msg2 = _aot_and_run(
            self.wtime, self.wasm_o2, self.run_elf, self.timeout, self.env
        )
        if rto0 or rto2:
            self.last_reason = msg0 if rto0 else msg2
            return False
        if aok0 != aok2:
            if self.include_compile_diff:
                self.last_reason = ""
                return True
            self.last_reason = f"wtime-aot differed ({msg0 or 'ok'} vs {msg2 or 'ok'})"
            return False
        if not aok0:
            self.last_reason = f"both -O0 and -O2 failed wtime-aot ({msg0})"
            return False
        if (rrc0, rout0, rerr0) != (rrc2, rout2, rerr2):
            self.last_reason = ""
            return True
        self.last_reason = f"-O0 and -O2 produced identical output (exit {rrc0})"
        return False


class DiffCompilerOracle(Oracle):
    name = "diff-compiler"

    def __init__(
        self,
        goosew_a: str,
        goosew_b: str,
        run_bins: bool,
        wtime: str | None,
        opt: str | None,
        check_only: bool,
        include_compile_diff: bool,
        stdlib: str | None,
        timeout: float,
        work_dir: Path,
    ) -> None:
        super().__init__()
        self.goosew_a = goosew_a
        self.goosew_b = goosew_b
        self.run_bins = run_bins
        self.wtime = wtime
        self.opt = opt
        self.check_only = check_only
        self.include_compile_diff = include_compile_diff
        self.stdlib = stdlib
        self.timeout = timeout
        self.wasm_a = work_dir / "comp_a.wasm"
        self.wasm_b = work_dir / "comp_b.wasm"
        self.run_elf = work_dir / "run.elf"
        self.env = dict(os.environ, GOOSEW_DAEMON="0")

    def check(self, candidate: Path) -> bool:
        rc_a, out_a, err_a, to_a = _compile_goose(
            self.goosew_a,
            candidate,
            None if self.check_only else self.wasm_a,
            check_only=self.check_only,
            opt=self.opt,
            stdlib=self.stdlib,
            timeout=self.timeout,
            env=self.env,
        )
        rc_b, out_b, err_b, to_b = _compile_goose(
            self.goosew_b,
            candidate,
            None if self.check_only else self.wasm_b,
            check_only=self.check_only,
            opt=self.opt,
            stdlib=self.stdlib,
            timeout=self.timeout,
            env=self.env,
        )
        if to_a or to_b:
            self.last_reason = f"compiler timed out after {self.timeout}s"
            return False
        if not self.run_bins:
            if (rc_a, out_a, err_a) != (rc_b, out_b, err_b):
                self.last_reason = ""
                return True
            self.last_reason = f"both compilers produced identical results (exit {rc_a})"
            return False

        if (rc_a == 0) != (rc_b == 0):
            if self.include_compile_diff:
                self.last_reason = ""
                return True
            self.last_reason = (
                f"compile status differed (A exited {rc_a}, B exited {rc_b}); "
                "pass --include-compile-diff to treat compile diffs as interesting"
            )
            return False
        if rc_a != 0:
            self.last_reason = f"both compilers failed to compile (exit {rc_a}, {rc_b})"
            return False

        assert self.wtime is not None
        aok_a, rrc_a, rout_a, rerr_a, rto_a, msg_a = _aot_and_run(
            self.wtime, self.wasm_a, self.run_elf, self.timeout, self.env
        )
        aok_b, rrc_b, rout_b, rerr_b, rto_b, msg_b = _aot_and_run(
            self.wtime, self.wasm_b, self.run_elf, self.timeout, self.env
        )
        if rto_a or rto_b:
            self.last_reason = msg_a if rto_a else msg_b
            return False
        if aok_a != aok_b:
            if self.include_compile_diff:
                self.last_reason = ""
                return True
            self.last_reason = f"wtime-aot differed ({msg_a or 'ok'} vs {msg_b or 'ok'})"
            return False
        if not aok_a:
            self.last_reason = f"both compilers failed wtime-aot ({msg_a})"
            return False
        if (rrc_a, rout_a, rerr_a) != (rrc_b, rout_b, rerr_b):
            self.last_reason = ""
            return True
        self.last_reason = f"both compiled programs produced identical output (exit {rrc_a})"
        return False


@dataclass
class PassStats:
    name: str
    runs: int = 0
    bytes_removed: int = 0
    oracle_calls: int = 0
    cache_hits: int = 0
    accepted: int = 0

    def to_dict(self) -> dict:
        return {
            "name": self.name,
            "runs": self.runs,
            "bytes_removed": self.bytes_removed,
            "oracle_calls": self.oracle_calls,
            "cache_hits": self.cache_hits,
            "accepted": self.accepted,
        }


def remove_spans(src: bytes, spans: list[tuple[int, int]]) -> bytes:
    """Remove disjoint byte spans cleanly, absorbing blank whole lines when safe."""
    if not spans:
        return src
    ordered = sorted(spans)
    merged: list[list[int]] = []
    for s, e in ordered:
        if s >= e:
            continue
        if merged and s <= merged[-1][1]:
            if e > merged[-1][1]:
                merged[-1][1] = e
        else:
            merged.append([s, e])
    if not merged:
        return src

    n = len(src)
    expanded: list[tuple[int, int]] = []
    for idx, (s, e) in enumerate(merged):
        prev_end = expanded[-1][1] if expanded else 0
        next_start = merged[idx + 1][0] if idx + 1 < len(merged) else n
        line_start = src.rfind(b"\n", 0, s) + 1
        nl = src.find(b"\n", e)
        line_end = n if nl < 0 else nl
        line_after = n if nl < 0 else nl + 1
        if (
            line_start >= prev_end
            and line_after <= next_start
            and all(c in (32, 9) for c in src[line_start:s])
            and all(c in (32, 9, 13) for c in src[e:line_end])
        ):
            s = line_start
            e = line_after
        expanded.append((s, e))

    out = bytearray()
    pos = 0
    for s, e in expanded:
        if s > pos:
            out.extend(src[pos:s])
        pos = max(pos, e)
    if pos < n:
        out.extend(src[pos:])
    return bytes(out)


def apply_replacements(src: bytes, edits: list[tuple[int, int, bytes]]) -> bytes:
    """Apply non-overlapping (start, end, replacement) edits."""
    ordered = sorted(edits, key=lambda x: x[0])
    out = bytearray()
    pos = 0
    for s, e, rep in ordered:
        if s < pos:
            raise ValueError("overlapping edits")
        out.extend(src[pos:s])
        out.extend(rep)
        pos = e
    out.extend(src[pos:])
    return bytes(out)


def join_list_items(src: bytes, kept_spans: list[tuple[int, int]]) -> bytes:
    if not kept_spans:
        return b""
    parts = [src[s:e] for s, e in kept_spans]
    sep = b",\n" if any(b"\n" in p or b"//" in p for p in parts) else b", "
    return sep.join(parts)


def split_top_level_commas(text: str) -> list[str]:
    """Split a return type string on commas outside (), [], <>."""
    parts: list[str] = []
    depth = 0
    start = 0
    for i, ch in enumerate(text):
        if ch in "([<":
            depth += 1
        elif ch in ")]>":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            parts.append(text[start:i].strip())
            start = i + 1
    parts.append(text[start:].strip())
    return [p for p in parts if p]


def stub_value_for_type(type_text: str) -> bytes | None:
    """Return a minimal Goose literal expression for a return type, or None."""
    t = type_text.strip()
    if t.startswith("linear "):
        t = t[7:].strip()
    if t.startswith("const "):
        t = t[6:].strip()
    if not t:
        return None
    if t.endswith("?"):
        return b"null"
    if t.endswith("&"):
        return None
    if t == "bool":
        return b"false"
    if t in INT_PRIMS:
        return b"0"
    first_word = t.split()[0]
    if first_word in INT_PRIMS:
        return b"0"
    if t in FLOAT_PRIMS:
        return b"0.0"
    if t in ("u8[:]", "const u8[:]"):
        return b'""'
    if t.endswith("]"):
        return b"[]"
    if IDENT_RE.match(t):
        return (t + " {}").encode("utf-8")
    return None


def body_stubs(return_type_bytes: bytes | None) -> list[bytes]:
    """Return candidate replacement function bodies in shortest-first order."""
    stubs: list[bytes] = [b"{}"]
    if return_type_bytes:
        rt = return_type_bytes.decode("utf-8", "replace").strip()
        comps = split_top_level_commas(rt)
        vals = [stub_value_for_type(c) for c in comps]
        if comps and all(v is not None for v in vals):
            joined = b", ".join(v for v in vals if v is not None)
            stubs.append(b"{ return " + joined + b"; }")
        if len(comps) == 1:
            for extra in (b"{ return 0; }", b"{ return false; }", b'{ return ""; }'):
                if extra not in stubs:
                    stubs.append(extra)
    # Deduplicate preserving shortest-first order.
    seen: set[bytes] = set()
    ordered: list[bytes] = []
    for st in sorted(stubs, key=len):
        if st not in seen:
            seen.add(st)
            ordered.append(st)
    return ordered


class Reducer:
    def __init__(
        self,
        initial: bytes,
        oracle: Oracle,
        candidate_path: Path,
        tool_bin: str,
        *,
        max_steps: int = 0,
        no_format: bool = False,
        allow_invalid_syntax: bool = False,
    ) -> None:
        self.initial = initial
        self.best = initial
        self.oracle = oracle
        self.candidate_path = candidate_path
        self.tool_bin = tool_bin
        self.max_steps = max_steps
        self.no_format = no_format
        self.allow_invalid_syntax = allow_invalid_syntax
        self.require_valid_syntax = False

        self.cache: dict[bytes, bool] = {}
        self._syntax_ok_cache: dict[bytes, bool] = {}
        self.oracle_calls = 0
        self.cache_hits = 0
        self.syntax_rejected = 0
        self.accepted = 0
        self.stopped_early = False
        self.formatted = False
        self.iterations = 0
        self.pass_stats: dict[str, PassStats] = {}
        self._pass_order: list[str] = []
        self._current_pass: PassStats | None = None
        self._pass_start_bytes: int = 0
        self._span_cache_digest: bytes | None = None
        self._span_cache_data: dict | None = None

    def _begin_pass(self, name: str) -> PassStats:
        if name not in self.pass_stats:
            self.pass_stats[name] = PassStats(name=name)
            self._pass_order.append(name)
        st = self.pass_stats[name]
        st.runs += 1
        self._pass_start_bytes = len(self.best)
        self._current_pass = st
        return st

    def _end_pass(self) -> None:
        if self._current_pass is not None:
            self._current_pass.bytes_removed += self._pass_start_bytes - len(self.best)
            self._current_pass = None

    def query_spans(self, src: bytes | None = None) -> dict:
        data = self.best if src is None else src
        digest = hashlib.sha256(data).digest()
        if self._span_cache_digest == digest and self._span_cache_data is not None:
            return self._span_cache_data
        rc, out, err, timed_out = run_proc(
            [self.tool_bin, "syntax-spans", "-"],
            stdin_bytes=data,
            timeout=30.0,
        )
        if timed_out or rc != 0:
            raise RuntimeError(
                f"syntax-spans failed (rc={rc}): {err.decode('utf-8', 'replace')}"
            )
        parsed = json.loads(out)
        self._span_cache_digest = digest
        self._span_cache_data = parsed
        self._syntax_ok_cache[digest] = bool(parsed.get("ok", False))
        return parsed

    def is_valid_syntax(self, candidate: bytes) -> bool:
        digest = hashlib.sha256(candidate).digest()
        cached = self._syntax_ok_cache.get(digest)
        if cached is not None:
            return cached
        spans = self.query_spans(candidate)
        ok = bool(spans.get("ok", False))
        self._syntax_ok_cache[digest] = ok
        return ok

    def test(self, candidate: bytes) -> bool:
        key = hashlib.sha256(candidate).digest()
        cached = self.cache.get(key)
        if cached is not None:
            self.cache_hits += 1
            if self._current_pass is not None:
                self._current_pass.cache_hits += 1
            return cached
        if self.max_steps > 0 and self.oracle_calls >= self.max_steps:
            self.stopped_early = True
            raise _StopReduction()
        write_candidate_safe(self.candidate_path, candidate)
        self.oracle_calls += 1
        if self._current_pass is not None:
            self._current_pass.oracle_calls += 1
        ok = self.oracle.check(self.candidate_path)
        self.cache[key] = ok
        return ok

    def try_accept(self, candidate: bytes, *, allow_same_or_larger: bool = False) -> bool:
        if candidate == self.best:
            return False
        if not allow_same_or_larger and len(candidate) >= len(self.best):
            return False
        if self.require_valid_syntax and not self.is_valid_syntax(candidate):
            self.syntax_rejected += 1
            return False
        if self.test(candidate):
            self.best = candidate
            self.accepted += 1
            if self._current_pass is not None:
                self._current_pass.accepted += 1
            return True
        return False

    def ddmin(self, count: int, build) -> tuple[list[int], bool]:
        """Delta-minimize indices [0..count-1]. Returns (kept_indices, changed)."""
        if count <= 0:
            return [], False
        kept = list(range(count))
        changed = False

        # Fast-path: try removing all units at once.
        empty_cand = build([])
        if self.try_accept(empty_cand):
            return [], True

        if count == 1:
            return kept, False

        granularity = 2
        while len(kept) >= 2:
            n = len(kept)
            granularity = min(granularity, n)
            chunks: list[list[int]] = []
            for i in range(granularity):
                lo = (i * n) // granularity
                hi = ((i + 1) * n) // granularity
                if lo < hi:
                    chunks.append(kept[lo:hi])

            reduced = False
            # Try individual subsets when granularity > 2 (for granularity == 2,
            # subsets are identical to complements of the other half).
            if len(chunks) > 2:
                for chunk in chunks:
                    if self.try_accept(build(chunk)):
                        kept = chunk
                        granularity = 2
                        changed = True
                        reduced = True
                        break
                if reduced:
                    continue

            # Try complements (removing one chunk at a time).
            for chunk in chunks:
                drop = set(chunk)
                comp = [x for x in kept if x not in drop]
                if not comp:
                    continue
                if self.try_accept(build(comp)):
                    kept = comp
                    granularity = max(granularity - 1, 2)
                    changed = True
                    reduced = True
                    break

            if not reduced:
                if granularity >= len(kept):
                    break
                granularity = min(len(kept), granularity * 2)

        if len(kept) == 1:
            if self.try_accept(build([])):
                return [], True
        return kept, changed

    # ---- Pass 1: top-level declarations ----
    def pass_decls(self) -> bool:
        self._begin_pass("decls")
        changed = False
        try:
            spans = self.query_spans()
            decls = spans.get("decls", [])
            if decls:
                entry_idx = [
                    i for i, d in enumerate(decls)
                    if d.get("kind") == "fn" and d.get("name") == "main"
                ]
                other_idx = [i for i in range(len(decls)) if i not in entry_idx]

                # First minimize non-entry declarations while keeping main intact.
                if entry_idx and other_idx:
                    base = self.best
                    other_spans = [(decls[i]["start"], decls[i]["end"]) for i in other_idx]

                    def build_other(kept: list[int]) -> bytes:
                        keep_set = set(kept)
                        drop = [other_spans[i] for i in range(len(other_spans)) if i not in keep_set]
                        return remove_spans(base, drop)

                    _, ch = self.ddmin(len(other_spans), build_other)
                    changed = changed or ch

                # Now minimize all remaining declarations (keeping entry last in order).
                spans = self.query_spans()
                decls = spans.get("decls", [])
                if decls:
                    non_main = [
                        d for d in decls
                        if not (d.get("kind") == "fn" and d.get("name") == "main")
                    ]
                    mains = [
                        d for d in decls
                        if d.get("kind") == "fn" and d.get("name") == "main"
                    ]
                    ordered = non_main + mains
                    base = self.best
                    decl_spans = [(d["start"], d["end"]) for d in ordered]

                    def build_all(kept: list[int]) -> bytes:
                        keep_set = set(kept)
                        drop = [decl_spans[i] for i in range(len(decl_spans)) if i not in keep_set]
                        return remove_spans(base, drop)

                    _, ch = self.ddmin(len(decl_spans), build_all)
                    changed = changed or ch

            # Also prune individual members inside any surviving `extern { ... }` blocks.
            tried_extern: set[tuple[int, int, bytes]] = set()
            while True:
                spans = self.query_spans()
                progressed = False
                for d in spans.get("decls", []):
                    members = d.get("members")
                    if not members:
                        continue
                    key = (d["start"], d["end"], self.best[d["start"]:d["end"]])
                    if key in tried_extern:
                        continue
                    base = self.best
                    m_spans = [(m["start"], m["end"]) for m in members]

                    def build_members(kept: list[int], _base=base, _m=m_spans) -> bytes:
                        keep_set = set(kept)
                        drop = [_m[i] for i in range(len(_m)) if i not in keep_set]
                        return remove_spans(_base, drop)

                    _, ch = self.ddmin(len(m_spans), build_members)
                    if ch:
                        changed = True
                        progressed = True
                        break
                    tried_extern.add(key)
                if not progressed:
                    break
            return changed
        finally:
            self._end_pass()

    # ---- Pass 2: function bodies ----
    def pass_bodies(self) -> bool:
        self._begin_pass("bodies")
        changed = False
        tried: set[tuple[int, int, bytes]] = set()
        try:
            while True:
                spans = self.query_spans()
                fn_blocks = [b for b in spans.get("blocks", []) if b.get("kind") == "fn"]
                # Process non-main functions first, largest bodies first.
                fn_blocks.sort(
                    key=lambda b: (1 if b.get("name") == "main" else 0, -(b["end"] - b["start"]))
                )
                progressed = False
                for blk in fn_blocks:
                    s, e = blk["start"], blk["end"]
                    body_bytes = self.best[s:e]
                    key = (s, e, body_bytes)
                    if key in tried or len(body_bytes) <= 2:
                        continue
                    rt_span = blk.get("return_type")
                    rt_bytes = (
                        self.best[rt_span[0]:rt_span[1]] if rt_span is not None else None
                    )
                    accepted_here = False
                    for stub in body_stubs(rt_bytes):
                        if len(stub) >= e - s:
                            continue
                        cand = self.best[:s] + stub + self.best[e:]
                        if self.try_accept(cand):
                            changed = True
                            progressed = True
                            accepted_here = True
                            break
                    if accepted_here:
                        break
                    tried.add(key)
                if not progressed:
                    break
            return changed
        finally:
            self._end_pass()

    # ---- Pass 3: statements inside blocks + control-flow unwrapping ----
    def pass_stmts(self) -> bool:
        self._begin_pass("stmts")
        changed = False
        tried_blocks: set[tuple[int, int, bytes]] = set()
        tried_cf: set[tuple[str, int, int, bytes]] = set()
        try:
            while True:
                round_progress = False

                # 3A. Statement ddmin inside blocks (outermost-first).
                while True:
                    spans = self.query_spans()
                    blocks = [b for b in spans.get("blocks", []) if b.get("stmts")]
                    blocks.sort(key=lambda b: (b["start"], -(b["end"] - b["start"])))
                    blk_progress = False
                    for blk in blocks:
                        key = (blk["start"], blk["end"], self.best[blk["start"]:blk["end"]])
                        if key in tried_blocks:
                            continue
                        stmts = blk["stmts"]
                        base = self.best
                        st_spans = [(st["start"], st["end"]) for st in stmts]

                        def build_stmts(kept: list[int], _base=base, _st=st_spans) -> bytes:
                            keep_set = set(kept)
                            drop = [_st[i] for i in range(len(_st)) if i not in keep_set]
                            return remove_spans(_base, drop)

                        _, ch = self.ddmin(len(st_spans), build_stmts)
                        if ch:
                            changed = True
                            round_progress = True
                            blk_progress = True
                            break
                        tried_blocks.add(key)
                    if not blk_progress:
                        break

                # 3B. Control-flow unwrapping, branch/condition simplification & match arm pruning.
                while True:
                    spans = self.query_spans()
                    cf_items = list(spans.get("control_flow", []))
                    for blk in spans.get("blocks", []):
                        if blk.get("kind") == "block":
                            cf_items.append({
                                "kind": "standalone_block",
                                "start": blk["start"],
                                "end": blk["end"],
                                "inner": blk["inner"],
                            })
                    cf_items.sort(key=lambda c: (c["start"], -(c["end"] - c["start"])))
                    cf_progress = False
                    for cf in cf_items:
                        s, e = cf["start"], cf["end"]
                        kind = cf["kind"]
                        key = (kind, s, e, self.best[s:e])
                        if key in tried_cf:
                            continue
                        replacements: list[bytes] = []

                        if kind in ("if", "const_if"):
                            branches = cf.get("branches", [])
                            for br in branches:
                                ins, ine = br["inner"]
                                replacements.append(self.best[ins:ine].strip())
                            for br in branches:
                                bs, be = br["body"]
                                replacements.append(self.best[bs:be])
                            if len(branches) > 1:
                                for br_idx in (1, len(branches) - 1):
                                    es = branches[br_idx].get("else_start")
                                    if es is not None and es > s:
                                        replacements.append(self.best[s:es].rstrip())
                            cond = cf.get("cond")
                            if cond is not None:
                                cs, ce = cond
                                cond_txt = self.best[cs:ce].strip()
                                if cond_txt not in (b"true", b"false"):
                                    for lit in (b"true", b"false"):
                                        if len(lit) < ce - cs:
                                            replacements.append(
                                                self.best[s:cs] + lit + self.best[ce:e]
                                            )
                        elif kind in ("while", "for", "loop", "const_for", "block", "standalone_block"):
                            ins, ine = cf["inner"]
                            replacements.append(self.best[ins:ine].strip())
                            if kind == "while" and "cond" in cf:
                                cs, ce = cf["cond"]
                                cond_txt = self.best[cs:ce].strip()
                                if cond_txt not in (b"true", b"false"):
                                    for lit in (b"true", b"false"):
                                        if len(lit) < ce - cs:
                                            replacements.append(
                                                self.best[s:cs] + lit + self.best[ce:e]
                                            )
                        elif kind == "match":
                            arms = cf.get("arms", [])
                            for arm in arms:
                                expr = arm.get("expr")
                                if expr is not None:
                                    ex = self.best[expr[0]:expr[1]].strip()
                                    replacements.append(ex)
                                    if ex.startswith(b"{") and ex.endswith(b"}"):
                                        replacements.append(ex[1:-1].strip())

                        # Try direct replacements (deduplicated, shortest first).
                        seen_rep: set[bytes] = set()
                        accepted_here = False
                        for rep in sorted(replacements, key=len):
                            if rep in seen_rep or len(rep) >= e - s:
                                continue
                            seen_rep.add(rep)
                            cand = self.best[:s] + rep + self.best[e:]
                            if self.try_accept(cand):
                                changed = True
                                round_progress = True
                                cf_progress = True
                                accepted_here = True
                                break
                        if accepted_here:
                            break

                        # Prune match arms via ddmin if match wasn't unwrapped.
                        if kind == "match":
                            arms = cf.get("arms", [])
                            if len(arms) > 1 and "arms_inner" in cf:
                                ains, aine = cf["arms_inner"]
                                base = self.best
                                arm_spans = [(a["start"], a["end"]) for a in arms]

                                def build_arms(
                                    kept: list[int],
                                    _base=base,
                                    _ains=ains,
                                    _aine=aine,
                                    _arms=arm_spans,
                                ) -> bytes:
                                    body = join_list_items(_base, [_arms[i] for i in kept])
                                    return _base[:_ains] + body + _base[_aine:]

                                _, ch = self.ddmin(len(arm_spans), build_arms)
                                if ch:
                                    changed = True
                                    round_progress = True
                                    cf_progress = True
                                    break

                        tried_cf.add(key)
                    if not cf_progress:
                        break

                if not round_progress:
                    break
            return changed
        finally:
            self._end_pass()

    # ---- Pass 4: struct fields, enum variants, params, call args, arrays, init lists ----
    def pass_items(self) -> bool:
        self._begin_pass("items")
        changed = False
        tried_lists: set[tuple[str, int, int, bytes]] = set()
        try:
            # 4A. Coordinated dead parameter + call argument removal.
            tried_param_keys: set[tuple[str, int, int]] = set()
            while True:
                spans = self.query_spans()
                decls = spans.get("decls", [])
                lists = spans.get("lists", [])
                fn_counts: dict[str, int] = {}
                for d in decls:
                    if d.get("kind") == "fn" and d.get("name"):
                        fn_counts[d["name"]] = fn_counts.get(d["name"], 0) + 1
                progressed = False
                for d in decls:
                    if d.get("kind") != "fn":
                        continue
                    fname = d.get("name", "")
                    if not fname or fname == "main" or fn_counts.get(fname, 0) != 1:
                        continue
                    params = d.get("params", [])
                    pinner = d.get("params_inner")
                    if not params or not pinner:
                        continue
                    calls = [
                        lst for lst in lists
                        if lst.get("kind") == "call_args" and lst.get("callee") == fname
                    ]
                    if not calls or any(len(c.get("items", [])) != len(params) for c in calls):
                        continue
                    for idx in range(len(params) - 1, -1, -1):
                        key = (fname, len(params), idx)
                        if key in tried_param_keys:
                            continue
                        edits: list[tuple[int, int, bytes]] = []
                        kept_p = [
                            (p["start"], p["end"]) for i, p in enumerate(params) if i != idx
                        ]
                        edits.append((pinner[0], pinner[1], join_list_items(self.best, kept_p)))
                        overlap = False
                        for c in calls:
                            cinner = c["inner"]
                            citems = c["items"]
                            # Skip if nested call overlaps another edit range.
                            if any(
                                not (cinner[1] <= es or cinner[0] >= ee)
                                for es, ee, _ in edits
                            ):
                                overlap = True
                                break
                            kept_a = [
                                (a[0], a[1]) for i, a in enumerate(citems) if i != idx
                            ]
                            edits.append((cinner[0], cinner[1], join_list_items(self.best, kept_a)))
                        if overlap:
                            tried_param_keys.add(key)
                            continue
                        cand = apply_replacements(self.best, edits)
                        if self.try_accept(cand):
                            changed = True
                            progressed = True
                            break
                        tried_param_keys.add(key)
                    if progressed:
                        break
                if not progressed:
                    break

            # 4B. Coordinated struct field + named initializer removal.
            tried_field_keys: set[tuple[int, str, str, int]] = set()
            while True:
                spans = self.query_spans()
                decls = spans.get("decls", [])
                init_lists = [
                    lst for lst in spans.get("lists", []) if lst.get("kind") == "init_list"
                ]
                progressed = False
                for d in decls:
                    if d.get("kind") != "struct":
                        continue
                    fields = d.get("fields", [])
                    finner = d.get("fields_inner")
                    if not fields or not finner:
                        continue
                    sname = d.get("name", "")
                    for idx, fld in enumerate(fields):
                        fname = fld.get("name", "")
                        if not fname:
                            continue
                        key = (d["start"], sname, fname, len(fields))
                        if key in tried_field_keys:
                            continue
                        pat = re.compile(rb"^\s*" + re.escape(fname.encode("utf-8")) + rb"\s*:")
                        short_sname = sname.split("::")[-1]
                        matching_inits = []
                        for lst in init_lists:
                            tname = lst.get("type_name")
                            if tname and short_sname and tname != short_sname:
                                continue
                            items = lst.get("items", [])
                            if any(pat.match(self.best[a:b]) for a, b in items):
                                matching_inits.append(lst)
                        if not matching_inits:
                            continue
                        edits = [(
                            finner[0],
                            finner[1],
                            join_list_items(
                                self.best,
                                [(f["start"], f["end"]) for i, f in enumerate(fields) if i != idx],
                            ),
                        )]
                        overlap = False
                        for lst in matching_inits:
                            linner = lst["inner"]
                            if any(
                                not (linner[1] <= es or linner[0] >= ee)
                                for es, ee, _ in edits
                            ):
                                overlap = True
                                break
                            kept_i = [
                                (a, b) for a, b in lst["items"]
                                if not pat.match(self.best[a:b])
                            ]
                            edits.append((linner[0], linner[1], join_list_items(self.best, kept_i)))
                        if overlap:
                            tried_field_keys.add(key)
                            continue
                        cand = apply_replacements(self.best, edits)
                        if self.try_accept(cand):
                            changed = True
                            progressed = True
                            break
                        tried_field_keys.add(key)
                    if progressed:
                        break
                if not progressed:
                    break

            # 4C. Individual comma-separated list ddmin.
            prune_kinds = frozenset({
                "fields",
                "variants",
                "variant_fields",
                "params",
                "call_args",
                "array",
                "init_list",
            })
            while True:
                spans = self.query_spans()
                seen_inners: set[tuple[int, int]] = set()
                lists = []
                for lst in spans.get("lists", []):
                    if lst.get("kind") not in prune_kinds:
                        continue
                    if not lst.get("items"):
                        continue
                    inner_key = (lst["inner"][0], lst["inner"][1])
                    if inner_key in seen_inners:
                        continue
                    seen_inners.add(inner_key)
                    lists.append(lst)
                lists.sort(key=lambda l: (l["start"], -(l["end"] - l["start"])))
                progressed = False
                for lst in lists:
                    key = (lst["kind"], lst["start"], lst["end"], self.best[lst["start"]:lst["end"]])
                    if key in tried_lists:
                        continue
                    ins, ine = lst["inner"]
                    base = self.best
                    item_spans = [(a, b) for a, b in lst["items"]]

                    def build_list(
                        kept: list[int],
                        _base=base,
                        _ins=ins,
                        _ine=ine,
                        _items=item_spans,
                    ) -> bytes:
                        body = join_list_items(_base, [_items[i] for i in kept])
                        return _base[:_ins] + body + _base[_ine:]

                    _, ch = self.ddmin(len(item_spans), build_list)
                    if ch:
                        changed = True
                        progressed = True
                        break
                    tried_lists.add(key)
                if not progressed:
                    break
            return changed
        finally:
            self._end_pass()

    # ---- Pass 5: fallback line-level ddmin ----
    def pass_lines(self) -> bool:
        self._begin_pass("lines")
        changed = False
        try:
            # Quick strip of blank and comment-only lines when no raw multiline string exists.
            if b'"""' not in self.best:
                lines = self.best.splitlines(keepends=True)
                stripped = b"".join(
                    ln for ln in lines
                    if ln.strip() and not ln.lstrip().startswith(b"//")
                )
                if stripped and self.try_accept(stripped):
                    changed = True

            lines = self.best.splitlines(keepends=True)
            if len(lines) >= 1:
                def build_lines(kept: list[int], _lines=lines) -> bytes:
                    return b"".join(_lines[i] for i in kept)

                _, ch = self.ddmin(len(lines), build_lines)
                changed = changed or ch
            return changed
        finally:
            self._end_pass()

    # ---- Final pass: fmt ----
    def pass_format(self) -> None:
        if self.no_format or self.stopped_early:
            return
        self._begin_pass("format")
        try:
            rc, out, _, timed_out = run_proc(
                [self.tool_bin, "fmt", "-"],
                stdin_bytes=self.best,
                timeout=30.0,
            )
            if timed_out or rc != 0:
                self.formatted = False
                return
            if out == self.best:
                self.formatted = True
                return
            if self.try_accept(out, allow_same_or_larger=True):
                self.formatted = True
        finally:
            self._end_pass()

    def run(self) -> bool:
        """Validate initial input, then run multi-pass fixpoint reduction.

        Returns False if the initial input does not satisfy the oracle.
        """
        if not self.test(self.initial):
            return False
        initial_spans = self.query_spans(self.initial)
        self.require_valid_syntax = (
            (not self.allow_invalid_syntax) and bool(initial_spans.get("ok", False))
        )
        try:
            while True:
                self.iterations += 1
                before = len(self.best)
                self.pass_decls()
                self.pass_bodies()
                self.pass_stmts()
                self.pass_items()
                self.pass_lines()
                if len(self.best) >= before:
                    break
            self.pass_format()
        except _StopReduction:
            pass
        return True

    def report(self, input_path: Path, output_path: Path | None) -> dict:
        init_bytes = len(self.initial)
        final_bytes = len(self.best)
        init_lines = len(self.initial.splitlines())
        final_lines = len(self.best.splitlines())
        pct = (
            round(100.0 * (init_bytes - final_bytes) / init_bytes, 2)
            if init_bytes > 0
            else 0.0
        )
        return {
            "input": str(input_path),
            "output": str(output_path) if output_path is not None else None,
            "oracle": self.oracle.name,
            "initial_bytes": init_bytes,
            "final_bytes": final_bytes,
            "bytes_removed": init_bytes - final_bytes,
            "reduction_percent": pct,
            "initial_lines": init_lines,
            "final_lines": final_lines,
            "oracle_calls": self.oracle_calls,
            "cache_hits": self.cache_hits,
            "syntax_rejected": self.syntax_rejected,
            "require_valid_syntax": self.require_valid_syntax,
            "candidates_tested": self.oracle_calls + self.cache_hits,
            "accepted_reductions": self.accepted,
            "formatted": self.formatted,
            "stopped_early": self.stopped_early,
            "iterations": self.iterations,
            "passes": [self.pass_stats[name].to_dict() for name in self._pass_order],
            "reduced_source": self.best.decode("utf-8", "replace"),
        }


def choose_candidate_name(entry: Path) -> str:
    """Choose a safe, collision-free candidate filename (both .goose and .build)."""
    try:
        existing = {p.name for p in entry.parent.iterdir()}
    except OSError:
        existing = {entry.name}
    if SAFE_FILENAME_RE.match(entry.name):
        return entry.name
    stems = ("candidate", *(f"__goose_reduce_candidate_{i}" for i in range(10000)))
    for stem in stems:
        goose_name = f"{stem}.goose"
        build_name = f"{stem}.build"
        if goose_name not in existing and build_name not in existing:
            return goose_name
    raise RuntimeError("could not find collision-free candidate filename")


def _stdlib_roots(goosew: str | None, stdlib: str | None) -> list[Path]:
    """Return logical and resolved stdlib directories to exclude compiler stdlib files."""
    roots: list[Path] = []
    seen: set[Path] = set()

    def add(p: Path | None) -> None:
        if p is None:
            return
        for cand in (Path(os.path.normpath(os.path.abspath(str(p)))),):
            if cand not in seen:
                seen.add(cand)
                roots.append(cand)
        try:
            rp = p.resolve()
        except OSError:
            return
        if rp not in seen:
            seen.add(rp)
            roots.append(rp)

    if stdlib:
        add(Path(stdlib))
    if goosew:
        try:
            gdir = Path(goosew).resolve().parent
            add(gdir / "stdlib")
            add(gdir.parent / "stdlib")
            gdir_log = Path(os.path.normpath(os.path.abspath(goosew))).parent
            add(gdir_log / "stdlib")
            add(gdir_log.parent / "stdlib")
        except OSError:
            pass
    env_stdlib = os.environ.get("GOOSE_TOOLS_STDLIB")
    if env_stdlib:
        add(Path(env_stdlib))
    bundled = ROOT / "build/stdlib"
    if bundled.is_dir():
        add(bundled)
    return roots


def _is_under_any(path: Path, roots: list[Path]) -> bool:
    return any(r == path or r in path.parents for r in roots)


def _is_stdlib_logical_path(logical_path: Path, stdlib_roots: list[Path]) -> bool:
    """Check if `logical_path` lives inside a stdlib directory without dereferencing a file symlink."""
    if _is_under_any(logical_path, stdlib_roots):
        return True
    try:
        parent_real = Path(os.path.realpath(str(logical_path.parent)))
    except OSError:
        return False
    return _is_under_any(parent_real / logical_path.name, stdlib_roots)


def _entry_logical_path(entry: Path) -> Path:
    """Resolve `entry.parent` with real filesystem semantics while keeping `entry.name`."""
    parent_real = Path(os.path.realpath(str(entry.parent)))
    return parent_real / entry.name


def decode_goose_string_literal(raw: str) -> str | None:
    """Decode a Goose string literal (`"..."` or `\"\"\"...\"\"\"`), or return None."""
    s = raw.strip()
    if len(s) >= 6 and s.startswith('"""') and s.endswith('"""'):
        inner = s[3:-3]
        if "\n" not in inner:
            return inner
        nl = inner.find("\n")
        if inner[:nl].strip(" \t\r"):
            return None
        rest = inner[nl + 1:]
        last_nl = rest.rfind("\n")
        if last_nl < 0:
            margin = rest
            body_lines: list[str] = []
        else:
            margin = rest[last_nl + 1:]
            body_lines = rest[:last_nl].split("\n")
        if any(c not in (" ", "\t") for c in margin):
            return None
        out_lines: list[str] = []
        for ln in body_lines:
            if ln.endswith("\r"):
                ln = ln[:-1]
            if ln.startswith(margin):
                out_lines.append(ln[len(margin):])
            else:
                out_lines.append("")
        return "\n".join(out_lines)
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        out_chars: list[str] = []
        i = 1
        end = len(s) - 1
        while i < end:
            ch = s[i]
            if ch != "\\":
                out_chars.append(ch)
                i += 1
                continue
            if i + 1 >= end:
                return None
            esc = s[i + 1]
            if esc == "n":
                out_chars.append("\n")
                i += 2
            elif esc == "t":
                out_chars.append("\t")
                i += 2
            elif esc == "r":
                out_chars.append("\r")
                i += 2
            elif esc == "0":
                out_chars.append("\x00")
                i += 2
            elif esc in ("\\", '"', "'"):
                out_chars.append(esc)
                i += 2
            elif esc == "x" and i + 3 < end:
                try:
                    out_chars.append(chr(int(s[i + 2:i + 4], 16)))
                except ValueError:
                    return None
                i += 4
            else:
                return None
        return "".join(out_chars)
    return None


def _strip_outer_parens(expr: str) -> str:
    s = expr.strip()
    while len(s) >= 2 and s[0] == "(" and s[-1] == ")":
        depth = 0
        matched = True
        in_str: str | None = None
        i = 0
        while i < len(s):
            ch = s[i]
            if in_str is not None:
                if ch == "\\" and in_str == '"':
                    i += 2
                    continue
                if ch == in_str:
                    in_str = None
                i += 1
                continue
            if ch in ('"', "'"):
                in_str = ch
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0 and i < len(s) - 1:
                    matched = False
                    break
            i += 1
        if not matched or depth != 0:
            break
        s = s[1:-1].strip()
    return s


def _collect_string_bindings(src_bytes: bytes, spans: dict) -> tuple[dict[str, str], dict[str, str]]:
    """Extract immutable `const`/`let` bindings from top-level decls and block statements."""
    global_binds: dict[str, str] = {}
    local_binds: dict[str, str] = {}
    for d in spans.get("decls", []):
        if d.get("kind") != "const":
            continue
        snippet = src_bytes[d["start"]:d["end"]].decode("utf-8", "replace")
        m = CONST_BIND_RE.match(snippet)
        if m:
            global_binds[m.group(1)] = m.group(2).strip()
    for blk in spans.get("blocks", []):
        for st in blk.get("stmts", []):
            snippet = src_bytes[st["start"]:st["end"]].decode("utf-8", "replace")
            m = CONST_BIND_RE.match(snippet)
            if m:
                local_binds[m.group(1)] = m.group(2).strip()
    return global_binds, local_binds


def _resolve_const_string_expr(
    expr: str,
    local_binds: dict[str, str],
    global_binds: dict[str, str],
    depth: int = 0,
) -> str | None:
    if depth > 32:
        return None
    s = _strip_outer_parens(expr)
    if not s:
        return None
    lit = decode_goose_string_literal(s)
    if lit is not None:
        return lit
    # Handle casts like `PATH as const u8[:]`
    as_idx = s.rfind(" as ")
    if as_idx > 0:
        cand = _resolve_const_string_expr(s[:as_idx], local_binds, global_binds, depth + 1)
        if cand is not None:
            return cand
    if SIMPLE_BIND_IDENT_RE.match(s):
        rhs = local_binds.get(s)
        if rhs is None:
            rhs = global_binds.get(s)
        if rhs is None and "::" in s:
            short = s.split("::")[-1]
            rhs = local_binds.get(short) or global_binds.get(short)
        if rhs is not None:
            return _resolve_const_string_expr(rhs, local_binds, global_binds, depth + 1)
    return None


def _resolve_dep_file(base_dir: Path, rel: str) -> Path | None:
    """Resolve a dependency path against `base_dir`, keeping logical paths when valid."""
    if not rel or "\x00" in rel:
        return None
    try:
        raw_target = Path(rel) if Path(rel).is_absolute() else (base_dir / rel)
        logical_t = Path(os.path.normpath(str(raw_target)))
        if logical_t.is_file():
            return logical_t
        # Fallback if `..` traversed a symlinked directory segment.
        parent_real = Path(os.path.realpath(str(raw_target.parent)))
        fs_target = parent_real / raw_target.name
        if fs_target.is_file():
            return fs_target
    except (OSError, ValueError):
        return None
    return None


def _discover_wasm_deps(
    entry_logical: Path,
    entry_real: Path,
    goosew: str | None,
    stdlib: str | None,
    stdlib_roots: list[Path],
    work_dir: Path,
) -> list[Path]:
    """Ask `goosew --check --wasm-deps` for transitive imports and embedded files."""
    if not goosew:
        return []
    deps_file = work_dir / ".wasm-deps.json"
    cmd = [goosew, "--check", "--wasm-deps", str(deps_file)]
    if stdlib:
        cmd.extend(["--stdlib", stdlib])
    cmd.append(str(entry_logical))
    env = dict(os.environ, GOOSEW_DAEMON="0")
    try:
        run_proc(cmd, cwd=entry_logical.parent, env=env, timeout=5.0)
        if not deps_file.is_file():
            return []
        rows = json.loads(deps_file.read_text(encoding="utf-8", errors="replace"))
    except (OSError, json.JSONDecodeError, subprocess.SubprocessError):
        return []
    finally:
        try:
            deps_file.unlink(missing_ok=True)
        except OSError:
            pass

    entry_dir = entry_logical.parent
    found: list[Path] = []
    for row in rows if isinstance(rows, list) else []:
        if not isinstance(row, dict):
            continue
        # The entry's companion `.build` row is copied explicitly to the candidate's stem.
        if row.get("kind") == "build":
            continue
        raw_p = row.get("path")
        if not raw_p or not isinstance(raw_p, str) or "\x00" in raw_p:
            continue
        logical_p = _resolve_dep_file(entry_dir, raw_p)
        if logical_p is None:
            continue
        try:
            real_p = Path(os.path.realpath(str(logical_p)))
        except (OSError, ValueError):
            continue
        if real_p == entry_real:
            continue
        if _is_stdlib_logical_path(logical_p, stdlib_roots):
            continue
        found.append(logical_p)
    return found


def _collect_local_deps_bfs(
    entry_logical: Path,
    entry_real: Path,
    tool_bin: str,
    source: bytes,
    stdlib_roots: list[Path],
    extra_goose_files: list[Path] | None = None,
) -> list[Path]:
    """Recursively discover imports (including local `from "..."` packages),
    companion `.build` files, and `embed_file`/`embed_shader` targets."""
    entry_dir = entry_logical.parent
    # Queue items: (logical_path, bytes, package_root, is_root_file)
    visited_goose: set[tuple[Path, Path]] = {(entry_dir, entry_real)}
    queue: list[tuple[Path, bytes, Path, bool]] = [(entry_logical, source, entry_dir, True)]
    packages: dict[str, Path] = {}
    found: list[Path] = []
    found_set: set[Path] = set()
    global_binds: dict[str, str] = {}
    deferred_embeds: list[tuple[Path, str, dict[str, str]]] = []

    def add_dep(logical_p: Path) -> None:
        if logical_p in found_set:
            return
        try:
            real_p = Path(os.path.realpath(str(logical_p)))
        except (OSError, ValueError):
            return
        if real_p == entry_real or _is_stdlib_logical_path(logical_p, stdlib_roots):
            return
        found_set.add(logical_p)
        found.append(logical_p)

    def enqueue_goose(logical_m: Path, pkg_root: Path) -> None:
        try:
            real_m = Path(os.path.realpath(str(logical_m)))
        except (OSError, ValueError):
            return
        if real_m == entry_real or _is_stdlib_logical_path(logical_m, stdlib_roots):
            return
        add_dep(logical_m)
        comp_build = logical_m.with_suffix(".build")
        if comp_build.is_file():
            add_dep(comp_build)
        vkey = (logical_m.parent, real_m)
        if vkey not in visited_goose:
            visited_goose.add(vkey)
            try:
                queue.append((logical_m, logical_m.read_bytes(), pkg_root, False))
            except OSError:
                pass

    seeded_extra = False
    while queue or not seeded_extra:
        if not queue:
            seeded_extra = True
            for extra in extra_goose_files or []:
                if extra.suffix == ".goose" and extra.is_file():
                    enqueue_goose(extra, entry_dir)
            if not queue:
                break
        cur_path, cur_bytes, cur_pkg_root, is_root = queue.pop(0)
        cur_dir = cur_path.parent

        rc, out, _, timed_out = run_proc(
            [tool_bin, "syntax-spans", "-"],
            stdin_bytes=cur_bytes,
            timeout=15.0,
        )
        spans: dict = {}
        if not timed_out and rc == 0:
            try:
                spans = json.loads(out)
            except json.JSONDecodeError:
                spans = {}

        file_globals, file_locals = _collect_string_bindings(cur_bytes, spans)
        for k, v in file_globals.items():
            global_binds.setdefault(k, v)
        merged_local = dict(file_globals)
        merged_local.update(file_locals)

        # 1. Discover `embed_file(expr)` and 1-argument `embed_shader(expr)` via parsed calls.
        for lst in spans.get("lists", []):
            if lst.get("kind") != "call_args":
                continue
            callee = lst.get("callee", "")
            items = lst.get("items", [])
            if callee not in ("embed_file", "embed_shader") or len(items) != 1:
                continue
            arg_s, arg_e = items[0]
            arg_text = cur_bytes[arg_s:arg_e].decode("utf-8", "replace").strip()
            resolved = _resolve_const_string_expr(arg_text, merged_local, global_binds)
            if resolved is not None:
                dep_p = _resolve_dep_file(cur_dir, resolved)
                if dep_p is not None:
                    add_dep(dep_p)
            else:
                # Retry after all imported modules' globals are collected.
                deferred_embeds.append((cur_dir, arg_text, merged_local))

        # Fallback literal scan if the file has syntax errors.
        if not spans.get("ok", False):
            for m in EMBED_CALL_LIT_RE.finditer(cur_bytes):
                raw_rel = m.group(1)
                if b"\x00" in raw_rel:
                    continue
                rel = raw_rel.decode("utf-8", "replace")
                dep_p = _resolve_dep_file(cur_dir, rel)
                if dep_p is not None:
                    add_dep(dep_p)

        # 2. Discover imported modules (including local `import pkg from "./dir";`).
        for d in spans.get("decls", []):
            if d.get("kind") != "import":
                continue
            mod = d.get("name", "")
            if not mod or "\x00" in mod:
                continue
            mod_parts = [p.strip() for p in mod.split(".") if p.strip() and p.strip() not in (".", "..")]
            if not mod_parts:
                continue

            raw_source = d.get("source")
            if raw_source:
                src_val = decode_goose_string_literal(raw_source)
                if src_val and "\x00" not in src_val:
                    try:
                        pkg_raw = Path(src_val) if Path(src_val).is_absolute() else (cur_dir / src_val)
                        pkg_dir = Path(os.path.normpath(str(pkg_raw)))
                        if not pkg_dir.is_dir():
                            pkg_dir = Path(os.path.realpath(str(pkg_raw)))
                    except (OSError, ValueError):
                        pkg_dir = Path("")
                    if str(pkg_dir) and pkg_dir.is_dir():
                        pkg_name = mod_parts[0]
                        if is_root or pkg_name not in packages:
                            packages[pkg_name] = pkg_dir
                        mod_rel = os.path.join(*mod_parts) + ".goose"
                        logical_m = _resolve_dep_file(pkg_dir, mod_rel)
                        if logical_m is not None:
                            enqueue_goose(logical_m, pkg_dir)
                        pkg_build = _resolve_dep_file(pkg_dir, pkg_name + ".build")
                        if pkg_build is not None:
                            add_dep(pkg_build)
                continue

            decl_slice = cur_bytes[d.get("start", 0):d.get("end", 0)]
            is_rel = bool(d.get("relative")) or bool(REL_IMPORT_RE.match(decl_slice))
            mod_rel = os.path.join(*mod_parts) + ".goose"
            if is_rel:
                logical_m = _resolve_dep_file(cur_dir, mod_rel)
                if logical_m is not None:
                    enqueue_goose(logical_m, cur_pkg_root)
                continue

            # Plain import: first check current package/program root.
            logical_m = _resolve_dep_file(cur_pkg_root, mod_rel)
            if logical_m is not None:
                enqueue_goose(logical_m, cur_pkg_root)
                continue

            # Next check declared local packages (`import pkg;` or `import pkg.sub;`).
            pkg_dir = packages.get(mod_parts[0])
            if pkg_dir is not None and pkg_dir != cur_pkg_root:
                sub_parts = mod_parts[1:] if len(mod_parts) > 1 else mod_parts
                sub_rel = os.path.join(*sub_parts) + ".goose"
                logical_pm = _resolve_dep_file(pkg_dir, sub_rel)
                if logical_pm is not None:
                    enqueue_goose(logical_pm, pkg_dir)
                    pkg_build = _resolve_dep_file(pkg_dir, mod_parts[0] + ".build")
                    if pkg_build is not None:
                        add_dep(pkg_build)
                    continue

            # Fallback to importing file's directory if different from package root.
            if cur_dir != cur_pkg_root:
                logical_m = _resolve_dep_file(cur_dir, mod_rel)
                if logical_m is not None:
                    enqueue_goose(logical_m, cur_pkg_root)

    # Resolve any deferred cross-module constant embed expressions now that all globals are loaded.
    for cur_dir, arg_text, merged_local in deferred_embeds:
        resolved = _resolve_const_string_expr(arg_text, merged_local, global_binds)
        if resolved is not None:
            dep_p = _resolve_dep_file(cur_dir, resolved)
            if dep_p is not None:
                add_dep(dep_p)

    return found


def _safe_copy(src: Path, dst: Path, reserved: set[Path]) -> None:
    """Copy `src` into isolated `dst` as a regular file without symlinks or clobbering `reserved`."""
    if dst in reserved:
        return
    if dst.exists() or dst.is_symlink():
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    try:
        shutil.copy2(src, dst, follow_symlinks=True)
    except OSError:
        pass


def stage_workspace_dependencies(
    entry: Path,
    work_dir: Path,
    cand_name: str,
    tool_bin: str,
    source: bytes,
    *,
    goosew: str | None = None,
    stdlib: str | None = None,
    artifacts_dir: Path | None = None,
) -> Path:
    """Copy required transitive imports, packages, shaders, and embedded files into `work_dir`.

    Never symlinks back to the user's source directory so oracle writes beside
    `{file}` can never mutate original project files.
    """
    entry_logical = _entry_logical_path(entry)
    entry_real = Path(os.path.realpath(str(entry_logical)))
    entry_parent = entry_logical.parent
    entry_build = entry_logical.with_suffix(".build")
    stdlib_roots = _stdlib_roots(goosew, stdlib)

    wasm_deps = _discover_wasm_deps(
        entry_logical, entry_real, goosew, stdlib, stdlib_roots, artifacts_dir or work_dir
    )
    bfs_deps = _collect_local_deps_bfs(
        entry_logical,
        entry_real,
        tool_bin,
        source,
        stdlib_roots,
        extra_goose_files=wasm_deps,
    )

    deps: list[Path] = []
    deps_set: set[Path] = set()
    for p in (*wasm_deps, *bfs_deps):
        if p not in deps_set:
            deps.append(p)
            deps_set.add(p)

    # Check whether any discovered project dependency sits outside `entry_parent`.
    external_deps = [
        p for p in deps if entry_parent != p.parent and entry_parent not in p.parents
    ]
    stage_root = entry_parent
    if external_deps:
        try:
            common = Path(
                os.path.commonpath([str(entry_parent), *(str(p.parent) for p in external_deps)])
            )
            rel_entry = entry_parent.relative_to(common)
            if common != Path("/") and len(rel_entry.parts) <= 6:
                stage_root = common
        except ValueError:
            stage_root = entry_parent

    if stage_root == entry_parent:
        stage_dir = work_dir
    else:
        stage_dir = work_dir / entry_parent.relative_to(stage_root)
        stage_dir.mkdir(parents=True, exist_ok=True)

    candidate_path = stage_dir / cand_name
    cand_build_path = candidate_path.with_suffix(".build")
    reserved = {candidate_path, cand_build_path}

    # Copy each explicitly discovered dependency at its logical relative path.
    for dep in deps:
        try:
            rel = dep.relative_to(stage_root)
        except ValueError:
            continue
        _safe_copy(dep, work_dir / rel, reserved)

    # Copy entry's own companion `.build` file (if any) beside the candidate.
    if entry_build.is_file():
        _safe_copy(entry_build, cand_build_path, {candidate_path})

    return candidate_path


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="goose-tools reduce",
        description=(
            "Syntax-aware delta debugger / test-case reducer for Goose programs.\n\n"
            "WARNING: --cmd, --diff-opt, and --diff-compiler --run execute the\n"
            "oracle command and/or compiled candidate program. Run those modes only\n"
            "on trusted local code."
        ),
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog=(
            "Exit status: 0 on reduction (original untouched unless --in-place),\n"
            "2 on usage error, missing compiler, or non-interesting initial file."
        ),
    )
    oracle_group = parser.add_mutually_exclusive_group(required=True)
    oracle_group.add_argument(
        "--cmd",
        metavar="SHELL",
        help=(
            "Shell command oracle (EXECUTES SHELL). Substitutes {file} with the "
            "candidate path, or passes it as $GOOSE_REDUCE_FILE (and last arg if "
            "neither {file} nor GOOSE_REDUCE_FILE appears). Exit 0 = interesting."
        ),
    )
    oracle_group.add_argument(
        "--crash",
        action="store_true",
        help="Oracle: interesting when goosew exits non-zero (or crashes/signals).",
    )
    oracle_group.add_argument(
        "--diff-opt",
        action="store_true",
        help=(
            "Oracle (COMPILES AND EXECUTES program): compile at -O0 and -O2 with "
            "goosew + wtime-aot; interesting when both compile cleanly and their "
            "(returncode, stdout, stderr) differ."
        ),
    )
    oracle_group.add_argument(
        "--diff-compiler",
        nargs=2,
        metavar=("GOOSEW_A", "GOOSEW_B"),
        help=(
            "Oracle: compare two goosew binaries (compile/check, or add --run "
            "to also AOT-compile and execute both with wtime-aot)."
        ),
    )

    parser.add_argument(
        "--match",
        metavar="REGEX",
        help="With --crash: require stdout+stderr to match REGEX.",
    )
    parser.add_argument(
        "--check-only",
        action="store_true",
        help="With --crash or --diff-compiler: run `goosew --check` instead of compiling.",
    )
    parser.add_argument(
        "--opt",
        choices=["-O0", "-O1", "-O2"],
        help="With --crash or --diff-compiler: optimization flag passed to goosew.",
    )
    parser.add_argument(
        "--include-compile-diff",
        action="store_true",
        help=(
            "With --diff-opt or --diff-compiler --run: also treat one side compiling "
            "cleanly while the other fails as interesting."
        ),
    )
    parser.add_argument(
        "--run",
        action="store_true",
        help="With --diff-compiler: AOT-compile and EXECUTE both outputs with wtime-aot.",
    )
    parser.add_argument(
        "--stdlib",
        metavar="DIR",
        help="Override standard library directory passed to goosew.",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=10.0,
        metavar="SEC",
        help="Timeout in seconds per oracle command / compile / run (default: 10).",
    )
    parser.add_argument(
        "--max-steps",
        type=int,
        default=0,
        metavar="N",
        help="Maximum number of oracle invocations (0 = unlimited).",
    )
    out_group = parser.add_mutually_exclusive_group()
    out_group.add_argument(
        "--output",
        type=Path,
        metavar="FILE",
        help="Write reduced source to FILE (default: stdout).",
    )
    out_group.add_argument(
        "--in-place",
        action="store_true",
        help="Overwrite ENTRY.goose in place with the reduced source.",
    )
    parser.add_argument(
        "--no-format",
        action="store_true",
        help="Skip final `goose-tools fmt` pass.",
    )
    parser.add_argument(
        "--allow-invalid-syntax",
        action="store_true",
        help=(
            "Allow reduced candidates with Goose syntax errors even when the "
            "initial file parses cleanly."
        ),
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Print a JSON summary (bytes, lines, oracle calls, cache hits, per-pass stats).",
    )
    parser.add_argument(
        "entry",
        type=Path,
        metavar="ENTRY.goose",
        help="Input Goose source file to reduce.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    raw_argv = sys.argv[1:] if argv is None else list(argv)
    args = parser.parse_args(normalize_argv(raw_argv))
    caller_cwd = Path.cwd()

    # Validate option combinations.
    if args.match is not None and not args.crash:
        parser.error("--match is only valid with --crash")
    if args.check_only and not (args.crash or args.diff_compiler):
        parser.error("--check-only is only valid with --crash or --diff-compiler")
    if args.run and not args.diff_compiler:
        parser.error("--run is only valid with --diff-compiler")
    if args.run and args.check_only:
        parser.error("--run and --check-only cannot be combined")
    if args.include_compile_diff and not (args.diff_opt or (args.diff_compiler and args.run)):
        parser.error("--include-compile-diff requires --diff-opt or --diff-compiler --run")
    if args.opt is not None and not (args.crash or args.diff_compiler):
        parser.error("--opt is only valid with --crash or --diff-compiler")
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    if args.max_steps < 0:
        parser.error("--max-steps must be non-negative")
    if args.match is not None:
        try:
            re.compile(args.match)
        except re.error as err:
            parser.error(f"invalid --match regex: {err}")

    entry = args.entry
    if not entry.is_file():
        print(f"goose-tools reduce: cannot read input file: {entry}", file=sys.stderr)
        return 2
    if args.output is not None and paths_alias(entry, args.output):
        print(
            "goose-tools reduce: --output resolves to the same file as the input; "
            "pass --in-place to overwrite it",
            file=sys.stderr,
        )
        return 2
    try:
        initial_bytes = entry.read_bytes()
    except OSError as err:
        print(f"goose-tools reduce: cannot read {entry}: {err}", file=sys.stderr)
        return 2

    tool_bin = os.environ.get("GOOSE_TOOLS_BIN", str(DEFAULT_TOOL))
    stdlib = str((caller_cwd / args.stdlib).resolve()) if args.stdlib else None

    work_dir = Path(tempfile.mkdtemp(prefix="goose-reduce-"))
    stage_base = work_dir / "stage"
    artifacts_dir = work_dir / "artifacts"
    stage_base.mkdir()
    artifacts_dir.mkdir()
    try:
        # Resolve oracle executables first so staging can query `goosew --wasm-deps` when available.
        deps_goosew: str | None = None
        try:
            oracle: Oracle
            if args.cmd is not None:
                oracle = CmdOracle(args.cmd, args.timeout, caller_cwd)
                goosew_env = os.environ.get("GOOSEW", "")
                if goosew_env:
                    try:
                        deps_goosew = resolve_executable(goosew_env, caller_cwd)
                    except ValueError:
                        deps_goosew = None
            elif args.crash:
                goosew_env = os.environ.get("GOOSEW", "")
                if not goosew_env:
                    raise ValueError("GOOSEW not set; run ./build.sh or set GOOSEW")
                goosew = resolve_executable(goosew_env, caller_cwd)
                deps_goosew = goosew
                oracle = CrashOracle(
                    goosew,
                    args.match,
                    args.check_only,
                    args.opt,
                    stdlib,
                    args.timeout,
                    artifacts_dir,
                )
            elif args.diff_opt:
                goosew_env = os.environ.get("GOOSEW", "")
                wtime_env = os.environ.get("WTIME_AOT", "")
                if not goosew_env or not wtime_env:
                    raise ValueError(
                        "GOOSEW and WTIME_AOT must be available; run ./build.sh or set them"
                    )
                goosew = resolve_executable(goosew_env, caller_cwd)
                wtime = resolve_executable(wtime_env, caller_cwd)
                deps_goosew = goosew
                oracle = DiffOptOracle(
                    goosew,
                    wtime,
                    args.include_compile_diff,
                    stdlib,
                    args.timeout,
                    artifacts_dir,
                )
            else:
                assert args.diff_compiler is not None
                goosew_a = resolve_executable(args.diff_compiler[0], caller_cwd)
                goosew_b = resolve_executable(args.diff_compiler[1], caller_cwd)
                deps_goosew = goosew_a
                wtime = None
                if args.run:
                    wtime_env = os.environ.get("WTIME_AOT", "")
                    if not wtime_env:
                        raise ValueError("WTIME_AOT must be available for --diff-compiler --run")
                    wtime = resolve_executable(wtime_env, caller_cwd)
                oracle = DiffCompilerOracle(
                    goosew_a,
                    goosew_b,
                    args.run,
                    wtime,
                    args.opt,
                    args.check_only,
                    args.include_compile_diff,
                    stdlib,
                    args.timeout,
                    artifacts_dir,
                )
        except ValueError as err:
            print(f"goose-tools reduce: {err}", file=sys.stderr)
            return 2

        cand_name = choose_candidate_name(_entry_logical_path(entry))
        candidate_path = stage_workspace_dependencies(
            entry,
            stage_base,
            cand_name,
            tool_bin,
            initial_bytes,
            goosew=deps_goosew,
            stdlib=stdlib,
            artifacts_dir=artifacts_dir,
        )

        reducer = Reducer(
            initial_bytes,
            oracle,
            candidate_path,
            tool_bin,
            max_steps=args.max_steps,
            no_format=args.no_format,
            allow_invalid_syntax=args.allow_invalid_syntax,
        )
        if not reducer.run():
            reason = oracle.last_reason or "oracle returned not interesting"
            print(
                f"goose-tools reduce: initial file does not satisfy oracle ({reason})",
                file=sys.stderr,
            )
            return 2

        output_path: Path | None = None
        if args.in_place:
            output_path = entry
            entry.write_bytes(reducer.best)
        elif args.output is not None:
            output_path = args.output
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_bytes(reducer.best)

        if args.json:
            print(json.dumps(reducer.report(entry, output_path), indent=2))
        elif output_path is None:
            sys.stdout.buffer.write(reducer.best)
            sys.stdout.buffer.flush()
        return 0
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
