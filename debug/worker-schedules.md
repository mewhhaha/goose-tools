# Debug a double dispatch

This example uses real Goose `thread_spawn`, `thread_fn` and `thread_wait`.
Each worker runs its own Wasm instance under wtime. A shared slot models the
owner of a job. Dispatch is a recorded event with no external side effect.
The defect is a gap between reading the owner and writing the claim.

On Linux x86-64, build with `./build.sh --debug`. Run the following from the
repository root. Use a fresh file for each save.

```sh
bin/goose-tools debug --parallel tests/debug/claim.goose --input 7 \
    --explore 1000 --jobs 4 --save build/claim.gtrace
```

This searches for a counterexample, independently verifies the selected
execution, saves it and opens the prompt. Python 3 is needed only for the
search coordinator.

```text
explored=292 status=complete jobs=4 duplicate=185 deadlock=0 trap=0 race=292 dispatches=1..2 selected=duplicate schedule=001222
```

The counts are schedules with each finding. A schedule can have more than
one finding. The dispatch range includes every explored run. There were
107 orders with only one dispatch despite the unsynchronized access.

## Find the stale read

Type each command at the prompt. You can decide where to go after every
answer. The selected recording has T2 dispatch first and T1 dispatch again.

```text
(goose) duplicate
#13 [T1] claim.goose:10
    try_claim |         dispatch(job);
(goose) back
#12 [T1] claim.goose:9
    try_claim |         set_slot(0, me);
(goose) locals
#12 [T1] claim.goose:9 job=7 me=1 seen=0
(goose) shared
pending messages=0 (unseen slots start at zero)
slot[0]=2
```

Before T1 writes, its local `seen` is zero but T2 already owns the slot.
Use `threads`, `thread 2` and `locals` to see T2's last mapped statement
at the same global time. Use `race 1` to visit the original load and
`race 1 last` for the other worker's write. Try `restart`, then
`break 9 if $tid == 1`, then `continue`. Type `replay` for verification
from fresh instances and `quit` to exit.

## Check the fix on the exact order

```sh
bin/goose-tools debug --open build/claim.gtrace --compare tests/debug/claim-fixed.goose
```

```text
Same schedule verified (11 turns, 1 recorded read).
before  workers=2 turns=11 dispatches=2 races=3 deadlock=false duplicate job=7 T2 #10 and T1 #13
after   workers=2 turns=11 dispatches=1 races=0 deadlock=false
First differing effect in turn 7 T1
  before  claim.goose:9 store value=2 -> 1
  after   claim-fixed.goose:9 cas value=2 -> 2 expected=0 requested=1 success=false
```

The fix reads atomically and claims the job only if the previous owner
is still zero. The compare-and-swap fails for T1. It preserves T2's claim
and T1 skips the duplicate dispatch. The prompt stays on the original
source. Use `diff` to return to this decision. A comparison rejects a
changed read order, missing observation, unavailable worker, different
runnable set or different number of turns.

To check the fix beyond that one failure, explore it separately.

```sh
bin/goose-tools debug tests/debug/claim-fixed.goose --input 7 --explore 1000 --jobs 4 replay
```

All 292 orders dispatch exactly once and have zero reported conflicts.
This result covers this input and the defined scheduling boundaries.

## Find a lock cycle

```sh
bin/goose-tools debug tests/debug/locks.goose --input 7 --explore 4096 --jobs 4
```

```text
(goose) deadlock
Deadlock at end of recording. No worker can run.
  T0 waits for join T1 #2 locks.goose:14
  T1 waits for mutex 1 held by T2 #5 locks.goose:6 [cycle]
  T2 waits for mutex 0 held by T1 #6 locks.goose:6 [cycle]
```

Use `wait 1`, `locals`, `shared`, then `wait 2` and `locals`. The two
transfers take the same locks in opposite orders. In the regression suite,
28 of 2,623 schedules deadlock. Acquiring both locks in the same order
eliminates the cycle in the resulting search. A separate example,
`tests/debug/messages.goose`, sends a job with `qput` and receives it with
`qget`. Its 111 schedules dispatch once without a race. A blocked receive
with no remaining sender can deadlock even without a cycle.

## Navigate multiple workers

All [ordinary commands](../README.md#prompt-reference) remain available.

| Command | Effect |
| --- | --- |
| `threads`, `thread 2` | List workers at the cursor or inspect T2's last mapped frame without changing global time |
| `break 9 if $tid == 2` | Break on line 9 in T2 only. The ordinary local conditions also work |
| `step`, `back` | Move by a global statement, possibly switching workers |
| `tstep`, `tback` | Move to the next or previous statement of the selected worker |
| `next`, `finish`, `rnext`, `rfinish` | Follow the selected worker's call path in either direction |
| `shared` | Inspect observed slots, held mutexes and pending message count before the global cursor's statement |
| `schedule`, `events` | Show every turn and ready set, or all host actions with worker and source stop |
| `races`, `race 1`, `race 1 last` | Inspect unordered pairs or seek either side |
| `duplicate`, `duplicate first` | Seek the second or first dispatch of the same job by distinct workers |
| `deadlock`, `wait 2` | Inspect the terminal wait graph or seek T2's blocked source line |

The findings and the event log describe the complete recording. A worker
selected at another worker's stop shows its last observed locals. That
statement might already have executed. For a live source-level observation,
seek its numbered stop. A global seek always replays the group from fresh
instances and selects the worker at the destination.

## Choice prefixes, reproducibility and limits

- T0 is main. T1 through T4 are assigned in creation order. Workers can
  switch on spawn, join, FIFO operations, modeled slot and mutex calls,
  explicit yields and completion. Source probes do not create extra choices.
- `--schedule 0012` chooses T0 twice, then T1 and T2 at the first four
  contested turns. The runtime skips forced turns when consuming digits.
  Without another digit the lowest ready ID runs. Invalid or unused digits
  fail. To explore just the subtree below a prefix, add `--explore N`.
- `--parallel` opts into this host. Either `--schedule` or `--explore` also
  selects it. `--open` detects a scheduled recording automatically.
  A direct recording samples real clock and random words and saves them.
  A schedule alone cannot reproduce those words. Keep the recording.
- Search uses a deterministic virtual clock and random stream derived
  from the input. It runs up to 65,536 distinct schedules using 1–8
  sandboxed interpreter processes, defaulting to at most four. The
  coordinator partitions disjoint prefixes and consumes results in a fixed
  order. Worker count has no effect on coverage or witness selection.
  It prefers duplicate dispatch, deadlock, trap, race, then a clean run.
  Ties favor fewer contested choices and then the smallest digit string.
- `status=complete` means the prefix tree is exhausted for that input and
  model. `status=bounded` means unexplored alternatives remain. No search
  covers arbitrary instruction interleavings, OS threads or raw shared
  Wasm memory. The race detector observes explicit slot operations and
  tracks synchronization through worker creation, joins, queue transfers,
  mutexes and atomic publication.
- The guest retains the debugger's sandbox. Limits per execution include
  10 million fuel, 64 MiB total guest memory, four spawned workers,
  1,024 turns, 16 slots and 16 mutexes. Unknown host calls, timed receives
  and resource exhaustion fail the run. See the [runtime contract](https://github.com/mewhhaha/wtime/blob/a9a060d1ac264e8402381f0d0f8c84742daa1bf4/docs/worker-schedules.md).
  Keep traces private. They contain the module, mapped source and inputs.

## Verify and measure

```sh
python3 -B tests/test_parallel.py -v
python3 -B tests/debug/measure_parallel.py
```

The tests include a real terminal and an independent two-claimant model
that checks every schedule, ready mask and dispatch count in both builds.
The timing script measures a plain guest, mapped guest with probes only,
recording and verified replay. It also measures the entire lock search with
one and four processes, including startup and verified witness replay.
