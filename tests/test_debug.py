"""Run after ./build-debug.sh and tests/debug/build.sh, through the public launcher."""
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
WORKER = ROOT / "build/worker.wasm"
PLAIN = ROOT / "build/plain.wasm"
SOURCE = "tests/debug/worker.goose"


def debug(*commands, path=WORKER, value=7):
    return subprocess.run(
        [TOOL, "debug", path, "--input", str(value), *commands],
        text=True, capture_output=True, timeout=15,
    )


class PromptTest(unittest.TestCase):
    def open_session(self, path=WORKER):
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        try:
            settings = termios.tcgetattr(slave)
            settings[3] &= ~termios.ECHO
            termios.tcsetattr(slave, termios.TCSANOW, settings)
            process = subprocess.Popen(
                [TOOL, "debug", path, "--input", "7"],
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

        self.assertIn("#0 ", prompt())
        return prompt, quit_session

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

    def test_pipe_eof_and_invalid_module(self):
        r = subprocess.run([TOOL, "debug", WORKER, "--input", "7"],
                           input="step\r\nlocals", text=True, capture_output=True, timeout=5)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("queued=7", r.stdout)
        with subprocess.Popen([TOOL, "debug", PLAIN, "--input", "7"],
                              stdin=subprocess.PIPE, stderr=subprocess.PIPE) as p:
            self.assertEqual(p.wait(timeout=5), 2)
            self.assertIn(b"recompile", p.stderr.read())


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
        self.assertEqual(debug("step", value=-1).returncode, 2)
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
        self.reject(data.replace(b"goose.debug.v1", b"goose.debug.v2"), "missing")
        self.reject(data.replace(b"\x02\x06queued", b"\x7f\x06queued"), "local index")
        self.reject(data.replace(b"queued", b"\x1bueued"), "debug map local")
        # Change the memory flags to shared, retaining its declared maximum.
        memory = b"\x05\x05\x01\x01\x10\x80\x04"
        self.assertEqual(data.count(memory), 1)
        self.reject(data.replace(memory, b"\x05\x05\x01\x03\x10\x80\x04"), "disabledfeature")


if __name__ == "__main__":
    unittest.main()
