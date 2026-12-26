"""Run after ./build.sh --debug, through the public launcher."""
import hashlib
import os
import pty
import re
import select
import signal
import subprocess
import tempfile
import termios
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "bin/goose-tools"
BUILD = ROOT / "build"
WORKER = BUILD / "worker.wasm"
PLAIN = BUILD / "plain.wasm"
SOURCE = "tests/debug/worker.goose"


def debug(*commands, path=WORKER, value=7):
    return subprocess.run(
        [TOOL, "debug", path, "--input", str(value), *commands],
        text=True, capture_output=True, timeout=15,
    )


class PromptHarness:
    def open_session(self, path=WORKER, *, trace=False, extra=()):
        inputs = ["--open", path] if trace else [path, "--input", "7"]
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        try:
            settings = termios.tcgetattr(slave)
            settings[3] &= ~termios.ECHO
            termios.tcsetattr(slave, termios.TCSANOW, settings)
            process = subprocess.Popen(
                [TOOL, "debug", *inputs, *extra],
                stdin=slave, stdout=slave, stderr=slave, start_new_session=True,
            )
        finally:
            os.close(slave)

        def stop():
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()

        self.addCleanup(stop)

        def prompt(command=None):
            if command is not None:
                os.write(master, (command + "\n").encode())
            reply = bytearray()
            until = time.monotonic() + 5
            while not reply.endswith(b"(goose) "):
                ready, _, _ = select.select([master], [], [], max(0, until - time.monotonic()))
                self.assertTrue(ready, f"no prompt after {command!r}: {reply!r}")
                reply.extend(os.read(master, 4096))
            return reply.decode().replace("\r", "").removesuffix("(goose) ")

        def quit_session():
            # The terminal is still open. Neither EOF nor another keystroke
            # should be necessary to shut down the process and its relay.
            os.write(master, b"quit\n")
            self.assertEqual(process.wait(timeout=5), 0)

        self.banner = prompt()
        self.assertRegex(self.banner, r"#\d+ ")
        return prompt, quit_session


class PromptTest(PromptHarness, unittest.TestCase):
    def test_find_and_correct_wrong_dispatch(self):
        prompt, quit_session = self.open_session()
        self.assertIn("breakpoint set", prompt("break 14"))
        self.assertIn(":14", prompt("continue"))
        decision = prompt("locals")
        self.assertIn("chosen=0", decision)
        self.assertIn(":13", prompt("back"))
        cause = prompt("locals")
        self.assertNotIn("chosen=", cause)
        queues = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", cause)}
        self.assertGreater(queues["east"], queues["west"])
        self.assertIn(":14", prompt("step"))
        self.assertEqual(prompt("locals"), decision)
        self.assertIn("replay matched worker=0", prompt("continue"))
        quit_session()

        # Flip only the comparison. With input 7, even the smallest east
        # queue is longer than the largest west queue for all clock/random bits.
        prompt, quit_session = self.open_session(ROOT / "build/fixed.wasm")
        prompt("break 14")
        prompt("continue")
        self.assertIn("chosen=1", prompt("locals"))
        self.assertIn("replay matched worker=1", prompt("replay"))
        quit_session()

    def test_breakpoints_and_recovery(self):
        prompt, quit_session = self.open_session()
        self.assertIn("first stop", prompt("back"))
        self.assertIn("no mapped locals", prompt("locals"))
        self.assertIn("no matching", prompt("break 99"))
        self.assertIn("unknown command", prompt("nonsense"))
        self.assertIn("exceeds", prompt("x" * 1025))
        self.assertIn("breakpoints", prompt("help"))
        self.assertIn(SOURCE, prompt("list"))
        prompt(f"break {SOURCE}:13")
        prompt("break 14")
        self.assertEqual(prompt("breakpoints").count(SOURCE), 2)
        self.assertIn(":13", prompt("continue"))
        self.assertIn(":14", prompt("continue"))
        prompt("restart")
        prompt("clear 13")
        self.assertIn(":14", prompt("continue"))
        prompt("clear")
        self.assertIn("no breakpoints", prompt("breakpoints"))
        self.assertIn("matched", prompt("continue"))
        self.assertIn("at end", prompt("locals"))
        self.assertIn(":14", prompt("back"))
        quit_session()

    def test_reverse_watch_finds_double_charge(self):
        prompt, quit_session = self.open_session(BUILD / "queue.wasm")
        self.assertIn("visits=1", prompt("break 16"))
        self.assertIn("return total", prompt("continue"))
        self.assertIn("total=32", prompt("locals"))
        self.assertIn("23 -> 32", prompt("rwatch total"))
        self.assertIn("7 -> 23", prompt("rwatch total"))
        state = prompt("locals")
        self.assertIn("total=7 i=1 candidate=8 charge=16", state)
        self.assertIn("frame 1 main", prompt("bt"))
        self.assertIn("queue.goose:24", prompt("up"))
        self.assertIn("queued=7", prompt("locals"))
        self.assertIn("queue.goose:13", prompt("down"))
        self.assertIn("> 13 |", prompt("source"))
        self.assertIn("queue.goose:12", prompt("rwatch charge"))
        self.assertNotIn("charge=", prompt("locals"))
        self.assertIn("total += charge", prompt("step"))
        self.assertEqual(prompt("locals"), state)
        self.assertIn("7 -> 23", prompt("watch total"))
        self.assertIn("total=23", prompt("locals"))
        self.assertIn("worker=1", prompt("replay"))
        quit_session()

    def test_conditional_and_reverse_breakpoints(self):
        prompt, quit_session = self.open_session(BUILD / "queue.wasm")
        self.assertIn("expected", prompt("break 13 if i = 1"))
        self.assertIn("no matching", prompt("break 13 if missing == 1"))
        self.assertIn("visits=1", prompt("break 13 if charge > candidate"))
        self.assertIn("queue.goose:13", prompt("continue"))
        self.assertIn("i=1", prompt("locals"))
        self.assertIn("charge (i64) = 16", prompt("print charge"))
        self.assertIn("worker=1", prompt("continue"))
        self.assertIn("queue.goose:13", prompt("rc"))
        self.assertIn("no earlier", prompt("rc"))
        self.assertIn("cleared", prompt("clear 13"))
        self.assertIn("visits=3", prompt("break 13 if urgent == true"))
        self.assertIn("queue.goose:13", prompt("reverse-continue"))
        self.assertIn("i=0", prompt("locals"))
        self.assertIn("queue.goose:25", prompt("finish"))
        self.assertIn("load=32", prompt("locals"))
        self.assertIn("queue.goose:24", prompt("rnext"))
        self.assertIn("queue.goose:25", prompt("next"))
        self.assertIn("queue.goose:16", prompt("back"))
        self.assertIn("queue.goose:24", prompt("rfinish"))
        self.assertIn("no mapped caller", prompt("reverse-finish"))
        self.assertIn("queue.goose:23", prompt("reverse-next"))
        self.assertIn("queue.goose:24", prompt("step"))
        self.assertIn("invalid", prompt("goto -1"))
        self.assertIn("invalid", prompt("goto 22"))
        self.assertIn("invalid", prompt("goto 9999999999999999999999999"))
        quit_session()

    def test_recursive_and_sibling_invocations(self):
        prompt, quit_session = self.open_session(BUILD / "frames.wasm")
        prompt("goto 10")
        self.assertEqual(prompt("bt").count(" cost at "), 4)
        self.assertIn("n=0", prompt("locals"))
        self.assertIn("frames.goose:6", prompt("frame 3"))
        self.assertIn("n=3", prompt("locals"))
        self.assertIn("frames.goose:13", prompt("up"))
        self.assertIn("no such frame", prompt("up"))
        self.assertIn("no such frame", prompt("frame x"))
        prompt("frame 0")
        self.assertIn("frames.goose:7", prompt("finish"))
        self.assertIn("n=1", prompt("locals"))
        # The second call is at the same stack depth and call site.
        prompt("goto 18")
        self.assertIn("frames.goose:14", prompt("next"))
        prompt("goto 19")
        self.assertIn("n=2", prompt("locals"))
        self.assertIn("no observed change", prompt("rwatch n"))
        self.assertIn("worker=9", prompt("replay"))
        quit_session()

    def test_types_and_shadowing(self):
        prompt, quit_session = self.open_session(BUILD / "scalars.wasm")
        prompt("break 17 if flags == 18446744073709551615")
        self.assertIn("scalars.goose:17", prompt("continue"))
        self.assertIn("total[outer]=7", prompt("locals"))
        for name, tag, value in [
            ("ready", "bool", "true"), ("small", "i8", "-7"), ("change", "i16", "-300"),
            ("offset", "i32", "-400000"), ("total", "i64", "11"), ("byte", "u8", "255"),
            ("mask", "u16", "65535"), ("code", "u32", "4000000000"),
            ("flags", "u64", "18446744073709551615"), ("weight", "f32", "1.5"),
            ("rate", "f64", "2.25"),
        ]:
            self.assertEqual(prompt("print " + name).strip(), f"{name} ({tag}) = {value}")
        self.assertIn("first visible", prompt("rwatch total"))
        self.assertIn("total (i64) = 7", prompt("p total"))
        prompt("step")
        prompt("step")
        self.assertIn("7 -> 8", prompt("watch total"))
        self.assertIn("total=8", prompt("locals"))
        self.assertIn("dispatch=11", prompt("events"))
        self.assertIn("dispatch=8", prompt("events"))
        quit_session()

    def test_long_checkpoint_navigation(self):
        prompt, quit_session = self.open_session(BUILD / "long.wasm")
        self.assertIn("visits=1", prompt("break 13 if i == 2498"))
        self.assertIn("total += charge", prompt("continue"))
        self.assertIn("i=2498", prompt("locals"))
        self.assertIn("checkpoints=39", prompt("stats"))
        self.assertIn("resumed_at=9984", prompt("stats"))
        prompt("goto 15")
        self.assertIn("7 -> 23", prompt("rwatch total"))
        self.assertIn("i=1", prompt("locals"))
        self.assertIn("worker=1", prompt("replay"))
        quit_session()

    def test_reopen_trap_and_compare_live(self):
        with tempfile.TemporaryDirectory() as work:
            trace = Path(work) / "crash.trace"
            prompt, quit_session = self.open_session(BUILD / "trap.wasm", extra=["--save", trace])
            self.assertIn("division by zero", self.banner)
            self.assertIn("load=32", prompt("locals"))
            self.assertIn("trap.goose:16", prompt("back"))
            self.assertIn("total=32", prompt("locals"))
            self.assertIn("trap.goose:25", prompt("step"))
            self.assertIn("matched trap", prompt("replay"))
            quit_session()
            prompt, quit_session = self.open_session(trace, trace=True, extra=["--compare", BUILD / "correct.wasm"])
            self.assertIn("state verified", self.banner)
            self.assertIn("charge 16 -> 8", self.banner)
            self.assertIn("division by zero) -> worker=0", self.banner)
            self.assertIn("charge=16", prompt("locals"))
            self.assertIn("candidate * 2", prompt("back"))
            self.assertIn("First local difference", prompt("diff"))
            self.assertIn("i=1", prompt("locals"))
            quit_session()

    def test_indexed_loop_and_multiple_return_values(self):
        with tempfile.TemporaryDirectory() as work:
            program = Path(work) / "pairs.goose"
            program.write_text("""extern fn send(worker: i64) = "worker_dispatch";
fn both(value: i64) -> i64, bool {
    return value * 2, value > 1;
}
fn main() {
    var score = 0;
    for value, idx in [1, 2, 3] {
        let doubled, large = both(value);
        if large {
            score += doubled;
        } else {
            score += idx;
        }
    }
    send(score);
}
""")
            prompt, quit_session = self.open_session(program)
            self.assertIn("visits=2", prompt("break 9 if large == true"))
            self.assertIn("pairs.goose:9", prompt("continue"))
            self.assertIn("value=2 idx=1 doubled=4 large=true", prompt("locals"))
            self.assertIn("pairs.goose:8", prompt("rnext"))
            self.assertNotIn("doubled=", prompt("locals"))
            self.assertIn("pairs.goose:3", prompt("step"))
            self.assertIn("value=2", prompt("locals"))
            self.assertIn("pairs.goose:8", prompt("rfinish"))
            self.assertIn("worker=10", prompt("replay"))
            self.assertIn("pairs.goose:15", prompt("rnext"))
            self.assertNotIn("idx=", prompt("locals"))
            quit_session()

    def test_pipe_eof_and_invalid_module(self):
        r = subprocess.run([TOOL, "debug", WORKER, "--input", "7"],
                           input="step\r\nlocals", text=True, capture_output=True, timeout=5)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("queued=7", r.stdout)
        with subprocess.Popen([TOOL, "debug", PLAIN, "--input", "7"],
                              stdin=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            self.assertEqual(p.wait(timeout=5), 2)
            self.assertIn(b"recompile", p.stderr.read())


class RecordingTest(unittest.TestCase):
    def open(self, path, *commands, expected=0):
        result = subprocess.run(
            [TOOL, "debug", "--open", path, *commands],
            input="", text=True, capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode, expected, result)
        return result

    def test_compare_under_same_input_clock_and_random(self):
        with tempfile.TemporaryDirectory() as work:
            trace = Path(work) / "my worker.trace"
            first = debug("--save", trace, "events", "replay")
            self.assertEqual(first.returncode, 0, first)
            self.assertEqual(trace.stat().st_mode & 0o777, 0o600)
            original = trace.read_bytes()
            self.assertTrue(original.startswith(b"GSRW0001"))
            self.assertEqual(len(original), WORKER.stat().st_size + 80 + 9 * 3)
            match = self.open(trace, "--compare", BUILD / "fixed.wasm", "events", "replay").stdout
            self.assertIn("chosen 0 -> 1", match)
            self.assertIn("dispatch 0 -> 1", match)
            self.assertIn("Both replays verified", match)
            self.assertIn("replay matched worker=0", match)
            events = re.findall(r"^#\d+ .*=\d+$", first.stdout, re.M)
            self.assertEqual(len(events), 4)
            self.assertEqual(events, re.findall(r"^#\d+ .*=\d+$", match, re.M))
            self.assertIn("Mapped stops and local values agree", self.open(trace, "--compare", WORKER, "replay").stdout)
            self.assertIn("already exists", debug("--save", trace, "replay").stderr)
            self.assertEqual(trace.read_bytes(), original)
            # Fewer calls and a different order must fail, including an
            # attempt to read random immediately after the input.
            for patch, reason in [("pure", "unused recorded inputs"), ("state", "input sequence diverged")]:
                r = self.open(trace, "--compare", BUILD / f"{patch}.wasm", "replay", expected=2)
                self.assertIn(reason, r.stderr)
                self.assertNotIn("Both replays verified", r.stdout)

    def test_portable_and_private_source_compilation(self):
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            trace = folder / "test.trace"
            program = folder / "my queue.goose"
            original = (ROOT / "tests/debug/queue.goose").read_text()
            program.write_text(original)
            r = debug("--save", trace, "events", "replay", path=program)
            self.assertEqual(r.returncode, 0, r)
            program.unlink()
            self.assertIn("replay matched worker=1", self.open(trace, "replay").stdout)
            program.write_text(original.replace("if i == 1 { candidate * 2 } else { candidate }", "candidate"))
            r = self.open(trace, "--compare", program, "replay")
            self.assertIn("charge 16 -> 8", r.stdout)
            self.assertIn("worker=1 -> worker=0", r.stdout)
            (folder / "helper.goose").write_text("namespace helper; fn cost() -> i64 { return 7; }")
            program.write_text("import helper; fn main() { let n = helper::cost(); }")
            denied = debug("replay", path=program)
            self.assertNotEqual(denied.returncode, 0)
            self.assertIn("cannot find the module helper", denied.stderr)

    def test_corrupt_or_inconsistent_recording(self):
        def checked(payload):
            return payload + hashlib.sha256(payload).digest()

        with tempfile.TemporaryDirectory() as work:
            trace = Path(work) / "worker.trace"
            self.assertEqual(debug("--save", trace, "replay").returncode, 0)
            data = trace.read_bytes()
            reads = 16 + WORKER.stat().st_size
            payload = data[:-32]
            cases = [
                (data[:12], "format or size"),
                (data[:-1], "checksum"),
                (data + b"x", "checksum"),
                (checked(payload[:8] + bytes(8) + payload[16:]), "lengths"),
                (checked(payload[:reads] + bytes([255]) + payload[reads + 1:]), "invalid recorded input"),
                (checked(payload[:reads + 1] + bytes([255]) * 8 + payload[reads + 9:]), "invalid recorded input"),
                (checked(payload[:-32] + bytes(32)), "state diverged"),
                (checked(payload.replace(b"worker_input", b"socket_fetch")), "unsupported host import"),
            ]
            for bad, reason in cases:
                with self.subTest(reason=reason):
                    trace.write_bytes(bad)
                    r = self.open(trace, "replay", expected=2)
                    self.assertIn(reason, r.stderr)
                    self.assertNotIn("matched", r.stdout)

    def test_export_options_and_symlinks(self):
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            trace = folder / "test.gtrace"
            for flags in [("--bench", "1"), ("--invalid",), ("--normal", "5")]:
                r = debug("--save", trace, *flags)
                self.assertEqual(r.returncode, 2, r)
                self.assertFalse(trace.exists())
            target = folder / "missing"
            trace.symlink_to(target)
            self.assertEqual(debug("--save", trace, "replay").returncode, 2)
            self.assertTrue(trace.is_symlink())
            self.assertFalse(target.exists())

    def test_comparison_detects_added_or_removed_dispatch(self):
        with tempfile.TemporaryDirectory() as work:
            program = Path(work) / "action.goose"
            program.write_text('extern fn send(worker: i64) = "worker_dispatch";\nfn main() { send(4); }')
            r = debug("--compare", program, "replay", path=BUILD / "pure.wasm")
            self.assertEqual(r.returncode, 0, r)
            self.assertIn("added dispatch 4", r.stdout)
            r = debug("--compare", BUILD / "pure.wasm", "replay", path=program)
            self.assertEqual(r.returncode, 0, r)
            self.assertIn("removed dispatch 4", r.stdout)

    def test_bounded_execution_and_no_ambient_io(self):
        self.assertIn("returned", debug("replay", path=BUILD / "pure.wasm").stdout)
        for guest, reason in [("overflow", "stop limit exceeded"), ("output", "unsupported Goose host call")]:
            with tempfile.TemporaryDirectory() as work:
                trace = Path(work) / "bad.trace"
                r = debug("--save", trace, "replay", path=BUILD / f"{guest}.wasm")
                self.assertEqual(r.returncode, 2, r)
                self.assertIn(reason, r.stderr)
                self.assertFalse(trace.exists())
                self.assertEqual(list(Path(work).iterdir()), [])
        with tempfile.TemporaryDirectory() as work:
            program = Path(work) / "over.goose"
            program.write_text('extern fn get() -> i64 = "worker_input";\n'
                               'fn main() { for i in 4097 { let x = get(); } }')
            r = debug("replay", path=program)
            self.assertEqual(r.returncode, 2, r)
            self.assertIn("host event limit exceeded", r.stderr)

    def test_stateful_many_dispatches_across_checkpoints(self):
        with tempfile.TemporaryDirectory() as work:
            trace = Path(work) / "many.trace"
            commands = ["goto=512", "locals", "goto=256", "locals", "goto=3760", "locals", "events", "replay"]
            r = debug("--save", trace, *commands, path=BUILD / "state.wasm")
            self.assertEqual(r.returncode, 0, r)
            self.assertEqual(r.stdout.count("dispatch="), 8)
            self.assertEqual(r.stdout.count("random="), 750)
            self.assertEqual(r.stdout.count("clock_ns="), 750)
            self.assertEqual(self.open(trace, *commands).stdout, r.stdout)


class WorkerTest(unittest.TestCase):
    def test_reverse(self):
        r = debug(f"break={SOURCE}:13", "locals", "step", "locals",
                  "back", "locals", "replay", "back", "locals")
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = r.stdout.splitlines()
        self.assertEqual(lines[0], "recorded stops=7 events=4 worker=0")
        self.assertEqual(lines[1], f"#5 {SOURCE}:13")
        self.assertEqual(lines[3], f"#6 {SOURCE}:14")
        self.assertEqual(lines[1:3], lines[5:7])
        self.assertEqual(lines[3:5], lines[8:10])
        self.assertRegex(lines[7], r"replay matched worker=0 memory_bytes=[1-9]\d*")
        self.assertNotIn("chosen=", lines[2])
        local = {k: int(v) for k, v in re.findall(r"(\w+)=(\d+)", lines[4])}
        self.assertEqual(local["queued"], 7)
        self.assertIn(local["tick"], [0, 1])
        self.assertIn(local["jitter"], [0, 1])
        self.assertEqual(local["east"], 7 + local["tick"])
        self.assertEqual(local["west"], 1 + local["jitter"])
        self.assertGreater(local["east"], local["west"])
        self.assertEqual(local["chosen"], 0)

    def test_other_input(self):
        r = debug("step", "step", "locals", "replay", value=0)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"#1 {SOURCE}:8 queued=0", r.stdout)
        self.assertIn("replay matched worker=1", r.stdout)

    def test_bench(self):
        for module, option in [(PLAIN, "--normal"), (WORKER, "--bench")]:
            r = debug(option, "3", path=module)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertRegex(r.stdout, r"iterations=3 normal_ns=[1-9]\d*")
            if option == "--bench":
                self.assertRegex(r.stdout, r"record_ns=[1-9]\d* replay_ns=[1-9]\d*")

    def test_bad_commands(self):
        for commands in [["step", "back"], ["locals"], ["--bench", "0"],
                         ["break=unknown:7"], ["--allow-files", "/"]]:
            with self.subTest(commands=commands):
                self.assertEqual(debug(*commands).returncode, 2)
        for value in [-1, 1000001, "7x", 1 << 64]:
            r = debug("--compare", BUILD / "fixed.wasm", "step", value=value)
            self.assertEqual(r.returncode, 2)
            self.assertEqual(r.stderr, "goose-tools debug: number out of range\n")
        self.assertIn("recompile", debug("step", path=PLAIN).stderr)

    def reject(self, data, message):
        with tempfile.TemporaryDirectory() as tmp:
            module = Path(tmp) / "bad.wasm"
            module.write_bytes(data)
            r = debug("replay", path=module)
            self.assertEqual(r.returncode, 2, r)
            self.assertIn(message, r.stderr.lower())
            self.assertNotIn("matched", r.stdout)

    def test_rejection(self):
        data = WORKER.read_bytes()
        self.reject(b"\x7fELF", "decode")
        self.reject(bytes(1048577), "exceeds")
        # Replace a real import by an unknown one of the same encoded length.
        self.reject(data.replace(b"worker_input", b"socket_fetch"), "unsupported host import")
        self.reject(data.replace(b"goose.debug.v2", b"goose.debug.v9"), "missing")
        self.reject(data.replace(b"\x02\x06queued", b"\x7f\x06queued"), "local index")
        self.reject(data.replace(b"\x06queued", b"\x06\x1bueued"), "debug map local")
        self.reject(data.replace(b"\x06queued\x05", b"\x06queued\x04"), "local type")
        self.reject(data.replace(b"\x06queued\x05", b"\x06queued\x0c"), "type or symbol")
        self.reject(data.replace(b"let queued", b"\x1bet queued"), "map source")
        # Change the memory flags to shared, retaining its declared maximum.
        memory = b"\x05\x05\x01\x01\x10\x80\x04"
        self.assertEqual(data.count(memory), 1)
        self.reject(data.replace(memory, b"\x05\x05\x01\x03\x10\x80\x04"), "disabledfeature")


if __name__ == "__main__":
    unittest.main()
