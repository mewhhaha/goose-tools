"""Concurrent Goose workers through the public CLI and a separate schedule oracle."""
import hashlib
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

from test_debug import BUILD, ROOT, TOOL, PromptHarness

CLAIM = ROOT / "tests/debug/claim.goose"
FIX = CLAIM.with_name("claim-fixed.goose")
LOCKS = CLAIM.with_name("locks.goose")
MESSAGES = CLAIM.with_name("messages.goose")


def run(*args, expected=0, commands=""):
    result = subprocess.run([TOOL, "debug", *args], input=commands, capture_output=True,
                            text=True, timeout=30)
    if result.returncode != expected:
        raise AssertionError(result)
    return result


def launch(*args, path=CLAIM, expected=0, commands=""):
    return run("--parallel", path, "--input", "7", *args, expected=expected, commands=commands)


def explore(jobs, limit, *args, path=CLAIM):
    return launch("--explore", str(limit), "--jobs", str(jobs), *args, "replay", path=path).stdout


def claim_paths(main=0, children=(), path="", masks="", owner=0, sends=0, atomic=False):
    """Enumerate the two-claimant fixture directly, without using wtime's search tree.

    Main spawns twice, waits twice and returns. Each child reads an owner,
    optionally tries to claim the job and then returns. An already claimed
    job skips the write. A successful claimant dispatches before returning.
    """
    runnable = []
    if main < 5 and (main < 3 or children[main - 3] == "done"):
        runnable.append(0)
    runnable.extend(i for i, stage in enumerate(children, 1) if stage != "done")
    if not runnable:
        assert main == 5 and all(c == "done" for c in children)
        yield path, (masks, sends)
        return
    if len(runnable) > 1:
        masks += chr(64 + sum(1 << i for i in runnable))
    for tid in runnable:
        next_path = path + str(tid) if len(runnable) > 1 else path
        if tid == 0:
            new = children + ("load",) if main < 2 else children
            yield from claim_paths(main + 1, new, next_path, masks, owner, sends, atomic)
            continue
        new = list(children)
        slot, count = owner, sends
        stage = new[tid - 1]
        if stage == "load":
            after = "return" if owner else "claim"
        elif stage == "claim":
            if atomic and owner:
                after = "return"
            else:
                slot = tid
                after = "dispatch"
        else:
            count += stage == "dispatch"
            after = "done"
        new[tid - 1] = after
        yield from claim_paths(main, tuple(new), next_path, masks, slot, count, atomic)


class WorkerPrompt(PromptHarness, unittest.TestCase):
    def test_trace_stale_owner_across_workers(self):
        prompt, quit_session = self.open_session(CLAIM, extra=("--parallel", "--schedule", "0012"))
        self.assertIn("duplicate job=7", self.banner)
        self.assertIn("tstep", prompt("help"))
        self.assertIn("no mapped stop", prompt("thread 2"))
        self.assertNotIn("T2", prompt("threads"))
        self.assertNotIn("slot[0]", prompt("shared"))
        self.assertIn("visits=1", prompt("break 9 if $tid == 2"))
        self.assertIn("T2", prompt("breakpoints"))
        self.assertNotIn("T1", prompt("breakpoints"))
        self.assertIn("cleared", prompt("clear"))
        self.assertIn("visits=1", prompt("break 9 if me == 2"))
        self.assertIn("#13 [T2]", prompt("continue"))
        self.assertIn("job=7 me=2 seen=0", prompt("locals"))
        self.assertIn("slot[0]=1", prompt("shared"))
        self.assertIn("T1 done", prompt("threads"))
        self.assertIn("#10 [T1]", prompt("thread 1"))
        self.assertIn("me=1 seen=0", prompt("locals"))
        self.assertIn("try_claim", prompt("bt"))
        self.assertIn("claimant", prompt("up"))
        self.assertIn("me=1", prompt("locals"))
        self.assertIn("try_claim", prompt("down"))
        self.assertIn("#9 [T1]", prompt("tback"))
        self.assertIn("#10 [T1]", prompt("tstep"))
        self.assertIn("#11 [T0]", prompt("step"))
        self.assertIn("#10 [T1]", prompt("back"))
        self.assertIn("T2 load #7", prompt("races"))
        self.assertIn("#7 [T2]", prompt("race 1"))
        self.assertIn("#8 [T1]", prompt("step"))
        self.assertIn("#7 [T2]", prompt("back"))
        self.assertIn("#12 [T2]", prompt("next"))
        self.assertIn("#7 [T2]", prompt("rnext"))
        self.assertIn("#9 [T1]", prompt("race 1 last"))
        self.assertIn("#10 [T1]", prompt("duplicate first"))
        self.assertIn("#14 [T2]", prompt("duplicate"))
        self.assertIn("#13 [T2]", prompt("rc"))
        self.assertIn("ready=12", prompt("schedule"))
        self.assertIn("replay matched schedule=0012110", prompt("replay"))
        self.assertIn("T2 done", prompt("threads"))
        self.assertIn("no mapped stop", prompt("thread -1"))
        self.assertIn("expected race", prompt("race 99"))
        self.assertIn("first stop", prompt("restart") + prompt("back"))
        quit_session()

    def test_wait_cycle_and_reverse(self):
        prompt, quit_session = self.open_session(LOCKS, extra=("--schedule", "0012"))
        self.assertIn("deadlock=true", self.banner)
        graph = prompt("deadlock")
        self.assertIn("T0 waits for join T1", graph)
        self.assertIn("T1 waits for mutex 1 held by T2", graph)
        self.assertIn("T2 waits for mutex 0 held by T1", graph)
        self.assertEqual(graph.count("[cycle]"), 2)
        self.assertIn("take(second)", prompt("wait 2"))
        self.assertIn("first=1 second=0", prompt("locals"))
        self.assertIn("mutex[0] held by T1", prompt("shared"))
        self.assertIn("take(first)", prompt("tback"))
        self.assertIn("take(second)", prompt("tstep"))
        self.assertIn("deadlock=true", prompt("replay"))
        self.assertIn("no such blocked worker", prompt("wait 4"))
        quit_session()

    def test_explored_recording_reopens_on_original_difference(self):
        with tempfile.TemporaryDirectory() as tmp:
            trace = Path(tmp) / "counterexample.gtrace"
            prompt, quit_session = self.open_session(CLAIM, extra=("--explore", "300", "--jobs", "4", "--save", trace))
            self.assertIn("explored=292 status=complete", self.banner)
            self.assertIn("duplicate=185", self.banner)
            self.assertIn("dispatches=1..2", self.banner)
            self.assertIn("dispatch(job)", prompt("duplicate"))
            quit_session()
            self.assertEqual(trace.stat().st_mode & 0o777, 0o600)
            prompt, quit_session = self.open_session(trace, trace=True, extra=("--compare", FIX))
            self.assertIn("Same schedule verified (11 turns", self.banner)
            self.assertIn("after   workers=2 turns=11 dispatches=1 races=0", self.banner)
            self.assertIn("cas value=2 -> 2 expected=0 requested=1 success=false", self.banner)
            self.assertIn("set_slot(0, me)", self.banner)
            self.assertIn("me=1 seen=0", prompt("locals"))
            self.assertIn("slot[0]=2", prompt("shared"))
            self.assertIn("claim.goose:7", prompt("rwatch seen"))
            self.assertIn("First differing effect", prompt("diff"))
            self.assertIn("replay matched schedule=001222", prompt("replay"))
            quit_session()


class ScheduleSearch(unittest.TestCase):
    def test_path_oracle_for_every_execution_of_both_builds(self):
        # Also validate the private line protocol used by the coordinator.
        for atomic in (False, True):
            raw = (BUILD / ("claim-fixed.wasm" if atomic else "claim.wasm")).read_bytes()
            oracle = list(claim_paths(atomic=atomic))
            expected = dict(oracle)
            self.assertEqual(len(expected), len(oracle))
            self.assertEqual(len(expected), 292)
            self.assertEqual(sum(v[1] > 1 for v in expected.values()), 0 if atomic else 185)
            data = raw + "".join(path + "\n" for path in expected).encode()
            result = subprocess.run([BUILD / "debug.elf", "--", "--walk", str(len(raw)), "7", "0"],
                                    input=data, capture_output=True, timeout=20, check=True)
            replies = result.stdout.decode().splitlines()
            self.assertEqual(len(replies), len(expected))
            for line, (path, (masks, count)) in zip(replies, expected.items()):
                flags = "0000" if atomic else ("1001" if count == 2 else "0001")
                self.assertEqual(line, f"{path} {masks} {flags} {count}")

    def test_full_and_partial_search_are_independent_of_parallelism(self):
        with tempfile.TemporaryDirectory() as tmp:
            for n in (1, 49, 291, 292, 1000):
                saved = [Path(tmp) / f"search-{n}-{j}.gtrace" for j in (1, 4)]
                outputs = [explore(j, n, "--save", f) for j, f in zip((1, 4), saved)]
                normalized = [re.sub(r"jobs=\d+", "jobs=N", s) for s in outputs]
                self.assertEqual(normalized[0], normalized[1])
                self.assertEqual(saved[0].read_bytes(), saved[1].read_bytes())
                status = "complete" if n >= 292 else "bounded"
                self.assertIn(f"explored={min(n, 292)} status={status}", outputs[0])
                if n >= 292:
                    self.assertIn("duplicate=185 deadlock=0 trap=0 race=292", outputs[0])
                    self.assertIn("selected=duplicate schedule=001222", outputs[0])
        clean = explore(4, 1000, path=FIX)
        self.assertIn("explored=292 status=complete", clean)
        self.assertIn("duplicate=0 deadlock=0 trap=0 race=0 dispatches=1..1 selected=clean", clean)
        subset = [v for k, v in claim_paths() if k.startswith("0012")]
        guided = explore(2, 1000, "--schedule", "0012")
        self.assertIn(f"explored={len(subset)} status=complete", guided)
        self.assertIn(f"duplicate={len(subset)}", guided)

    def test_inverted_lock_order_and_consistent_order(self):
        result = explore(4, 4096, path=LOCKS)
        self.assertIn("explored=2623 status=complete", result)
        self.assertIn("deadlock=28", result)
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "ordered.goose"
            path.write_text(LOCKS.read_text().replace("transfer, 1, 0", "transfer, 0, 1"))
            ordered = explore(4, 4096, path=path)
            self.assertIn("status=complete", ordered)
            self.assertIn("deadlock=0 trap=0 race=0", ordered)

    def test_native_goose_queue_orders_shared_access(self):
        result = explore(4, 256, path=MESSAGES)
        self.assertIn("explored=111 status=complete", result)
        self.assertIn("deadlock=0 trap=0 race=0 dispatches=1..1", result)
        ordered = launch("--schedule", "0012", "events", "replay", path=MESSAGES).stdout
        self.assertIn("wait_receive", ordered)
        self.assertIn("bytes=8 bits=7", ordered)
        self.assertIn("from=T2", ordered)
        self.assertIn("dispatch=7", ordered)

    def test_bench_modes_and_unmapped_control(self):
        bench = launch("--schedule", "0012", "--bench", "3").stdout
        self.assertRegex(bench, r"iterations=3 normal_ns=\d+ record_ns=\d+ replay_ns=\d+ dispatches=2")
        module = BUILD / "claim-plain.wasm"
        self.assertIn("dispatches=2", launch("--schedule", "0012", "--normal", "3", path=module).stdout)
        self.assertIn("missing debug map", launch("replay", path=module, expected=2).stderr)


class ScheduledSafety(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.trace = self.root / "example.gtrace"

    def guest(self, body, declarations="", main=None):
        path = self.root / "small.goose"
        if main is None:
            main = "let a = thread_spawn(run, 7);\n    let done = thread_wait(a);"
        path.write_text(f"""{declarations}
thread_fn run(job: i64) {{
    {body}
}}
fn main() {{
    {main}
}}
""")
        return path

    def reject(self, path, message, *args):
        r = launch(*args, "--save", self.trace, "replay", path=path, expected=2)
        self.assertIn(message.lower(), r.stderr.lower(), r)
        self.assertNotIn("replay matched", r.stdout)
        self.assertFalse(self.trace.exists())

    def test_bad_args_cannot_launch_unbounded_work(self):
        for args in (("--schedule", "9"), ("--schedule", "2"), ("--schedule", "0" * 1025),
                     ("--schedule", "00121100"), ("--jobs", "1"), ("--explore", "0"),
                     ("--explore", "65537"), ("--explore", "3", "--jobs", "9"),
                     ("--explore", "3", "--jobs", "-1"), ("--parallel",)):
            with self.subTest(args=args):
                self.reject(BUILD / "claim.wasm", "goose-tools debug:", *args)

    def test_no_default_thread_or_shared_memory_support(self):
        r = run(CLAIM, "--input", "7", "replay", expected=2)
        self.assertIn("unsupported host import", r.stderr)
        path = self.root / "mutant.wasm"
        data = (BUILD / "claim.wasm").read_bytes()
        for old, new, error in (
                (b"worker_input", b"socket_fetch", "unsupported scheduled worker import"),
                (b"worker_load", b"worker_lock", "invalid scheduled worker signature"),
                (b"goose.debug.v2", b"goose.debug.v1", "require goose.debug.v2"),
                (b"\x05\x05\x01\x01\x10\x80\x02", b"\x05\x05\x01\x03\x10\x80\x02", "DisabledFeature")):
            self.assertIn(old, data)
            path.write_bytes(data.replace(old, new))
            self.reject(path, error)
        path.write_bytes(b"\x7fELF")
        self.reject(path, "Decode")
        self.reject(self.guest("print(job);"), "unsupported scheduled host call")
        self.reject(self.guest("let n = 1;", main="let n = 7;"), "thread_spawn")

    def test_reject_unsupported_queue_calls_and_excess_workers(self):
        self.reject(self.guest("let item, ok = qget<i64>(1);"), "timed queue receives")
        self.reject(self.guest("let pair: i64[2] = [job, job]; let ok = qput(pair);"), "at most 8 bytes")
        self.reject(self.guest("for i in 129 { let sent = qput(job); }"), "queue limit")
        self.reject(self.guest("let i = job;", main="for i in 5 { let t = thread_spawn(run, i); }"),
                    "worker limit")
        self.reject(self.guest("for i in 1100 { pause(); }", 'extern fn pause() = "worker_yield";'),
                    "schedule turn limit")
        self.reject(self.guest("release(0);", 'extern fn release(n: i64) = "worker_unlock";'),
                    "non-owner")
        self.reject(self.guest("let v = read(16);", 'extern fn read(n: i64) -> i64 = "worker_load";'),
                    "invalid shared slot")

    def test_four_workers_and_a_join_order_the_postcondition(self):
        declarations = """extern fn read(n: i64) -> i64 = "worker_load";
extern fn write(n: i64, v: i64) = "worker_store";
extern fn dispatch(n: i64) = "worker_dispatch";"""
        path = self.guest("write(job, job + 1);", declarations, """
    let a = thread_spawn(run, 0);
    let b = thread_spawn(run, 1);
    let c = thread_spawn(run, 2);
    let d = thread_spawn(run, 3);
    let ok1 = thread_wait(a);
    let ok2 = thread_wait(b);
    let ok3 = thread_wait(c);
    let ok4 = thread_wait(d);
    dispatch(read(0) + read(1) + read(2) + read(3));""")
        out = launch("--schedule", "00004", "events", "replay", path=path).stdout
        self.assertIn("workers=4", out)
        self.assertIn("T4", out)
        self.assertIn("dispatch=10", out)
        self.assertIn("races=0", out)

    def test_synchronized_access_and_bounded_race_details(self):
        declarations = """extern fn read(n: i64) -> i64 = "worker_load";
extern fn write(n: i64, v: i64) = "worker_store";
extern fn take(n: i64) = "worker_lock";
extern fn release(n: i64) = "worker_unlock";"""
        main = """
    let a = thread_spawn(run, 1);
    let b = thread_spawn(run, 2);
    let ok_a = thread_wait(a);
    let ok_b = thread_wait(b);"""
        protected = self.guest("take(0); let old = read(0); write(0, old + 1); release(0);",
                               declarations, main)
        report = launch("--schedule", "0012", path=protected, commands="events\nreplay\nshared\nquit\n")
        self.assertIn("wait_lock", report.stdout)
        self.assertIn("races=0", report.stdout)
        self.assertIn("slot[0]=2", report.stdout)
        racing = self.guest("for i in 300 { write(0, job); }", declarations, main)
        report = launch("races", "replay", path=racing).stdout
        self.assertIn("Showing 256 of 300 unordered conflicts", report)
        self.assertIn("race 256 slot=0", report)
        self.assertNotIn("race 257", report)
        self.assertIn("replay matched", report)

    def test_repeated_search_is_bounded_even_on_a_wide_tree(self):
        source = self.guest("for i in 4 { pause(); }", 'extern fn pause() = "worker_yield";',
                            "for i in 4 { let t = thread_spawn(run, i); }")
        one = explore(1, 257, path=source)
        four = explore(4, 257, path=source)
        self.assertIn("explored=257 status=bounded", four)
        self.assertEqual(one, four.replace("jobs=4", "jobs=1"))

    def test_dead_receive_and_checked_trap_are_replayable(self):
        guest = self.guest("let unused, ok = qpoll<i64>();\n    let item = qget<i64>();")
        dead = launch("--save", self.trace, "events", "deadlock", "replay", path=guest)
        self.assertIn("poll queue=", dead.stdout)
        self.assertIn("empty", dead.stdout)
        self.assertIn("T1 waits for queue", dead.stdout)
        self.assertNotIn("[cycle]", dead.stdout)
        opened = run("--open", self.trace, "deadlock", "replay")
        self.assertIn("T1 waits for queue", opened.stdout)
        guest = self.guest("let failed = 12 / (job - 7);")
        trap = launch("--explore", "20", "replay", path=guest)
        self.assertIn("selected=trap", trap.stdout)
        self.assertIn("Guest trapped after", trap.stdout)
        self.assertIn("trapped=T1", trap.stdout)

    def test_clock_and_random_use_owner_and_order(self):
        guest = self.guest("let tick = clock_ns();\n    let salt = random_seed();", "import os;")
        launch("--save", self.trace, "replay", path=guest)
        guest.unlink()
        a = run("--open", self.trace, "events", "replay").stdout
        self.assertEqual(a, run("--open", self.trace, "events", "replay").stdout)
        self.assertIn(" clock=", a)
        self.assertIn(" random=", a)
        guest = self.guest("let salt = random_seed();\n    let tick = clock_ns();", "import os;")
        wrong = run("--open", self.trace, "--compare", guest, "replay", expected=2)
        self.assertIn("input order diverged", wrong.stderr)
        synthetic = explore(2, 4, "events", path=guest)
        self.assertIn("random=386168", synthetic)
        self.assertIn("clock=1", synthetic)

    def test_changed_schedule_is_not_a_valid_comparison(self):
        launch("--save", self.trace, "--schedule", "0012", "replay")
        changed = self.root / "changed.goose"
        changed.write_text('extern fn pause() = "worker_yield";\n' + CLAIM.read_text().replace(
            "let seen = read_slot(0);", "pause();\n    let seen = read_slot(0);"))
        rejected = run("--open", self.trace, "--compare", changed, "replay", expected=2)
        self.assertRegex(rejected.stderr, "schedule|runnable")
        self.assertNotIn("Same schedule verified", rejected.stdout)
        original = self.trace.read_bytes()
        launch("--save", self.trace, "replay", expected=2)
        self.assertEqual(self.trace.read_bytes(), original)
        run("--open", self.trace, "--parallel", "replay", expected=2)

    def test_reject_malformed_recordings_even_with_recomputed_file_digest(self):
        launch("--schedule", "0012", "--save", self.trace, "replay")
        data = self.trace.read_bytes()
        self.assertEqual(data[:8], b"GSPW0001")
        module_len = int.from_bytes(data[8:12], "little")
        choice_len = int.from_bytes(data[16:20], "little")
        start = 25 + module_len
        event = start + choice_len
        for offset, value, message in (
                (24, 9, "invalid schedule header"), (start, ord("4"), "not runnable"),
                (event, 4, "input order diverged"), (event + 1, 0, "invalid scheduled input"),
                (event + 2, 42, "invalid scheduled input"), (-64, data[-64] ^ 1, "recorded schedule diverged")):
            altered = bytearray(data)
            altered[offset] = value
            altered[-32:] = hashlib.sha256(altered[:-32]).digest()
            self.trace.write_bytes(altered)
            rejected = run("--open", self.trace, "replay", expected=2)
            self.assertIn(message, rejected.stderr)
            self.assertNotIn("matched", rejected.stdout)
        self.trace.write_bytes(data[:-1])
        self.assertIn("checksum", run("--open", self.trace, "replay", expected=2).stderr)


if __name__ == "__main__":
    unittest.main()
