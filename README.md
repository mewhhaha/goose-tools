# goose-tools

A formatter, linter, language server and [interactive worker debugger](#interactive-worker-debugger)
for [Goose](https://github.com/aardappel/goose), written in Goose. You can build
them without an upstream Goose installation.

```sh
./build.sh                          # Linux x86-64; fetches pinned tools
bin/goose-tools fmt src             # rewrite files in the project layout
bin/goose-tools fmt --check src     # list files that need formatting
bin/goose-tools fmt --diff src      # preview the formatting patch
bin/goose-tools lint src/main.goose    # check a program and its imports
bin/goose-tools expand src/main.goose  # inspect generics, const if/for and coro state machines
bin/goose-tools audit src/main.goose   # audit externs, trusted fns, casts, embeds, threads and capabilities
bin/goose-tools inspect src/main.goose # inspect IR, Wasm and AOT x64
bin/goose-tools bloat src/main.goose   # attribute Wasm and x64 binary size
bin/goose-tools compile-profile src/main.goose # profile compile phases, complexity and cache
bin/goose-tools regions app.goose      # profile & tune Wasm data regions (executes app.goose)
bin/goose-tools reduce --crash --match "error" repro.goose # shrink a reproducer
bin/goose-tools lsp                    # for an editor to start
```

`goosew` compiles it to WebAssembly and `wtime-aot` that to one sandboxed executable. The pinned releases are in
`toolchain.sh`. The launcher gives the formatter, linter and language server access to files and `$PWD`.

## Formatter

There is [one layout for review](STYLE.md) in the CLI and editor. It keeps field names and comments
independent of neighboring lines, splits long conditions and keeps expanded lists vertical.
Formatting never runs lint.

`fmt` accepts files, directories, `-` for standard input, `--check`, `--diff` and `--verify`. It exits 0 for
formatted, 1 when `--check` or `--diff` finds differences, and 2 for an error. The read-only `--diff`
preview uses the editor’s token and comment positions to align repeated lines. It sorts and deduplicates
input paths, shows three context lines and never emits a partial patch on a formatting error. When migrating a repository, make
the initial formatting pass a separate commit so reviewers can skip it.

With `GOOSE_UPSTREAM` set to `bin/goose-tools`, `goosew fmt` uses it:

```sh
GOOSE_UPSTREAM=$PWD/bin/goose-tools goosew fmt src
```

Compatibility and limits

- The layout differs from upstream Goose. It accepts `x[n as i64..m]`, as goosew does.
- It checks syntax only. A few files that upstream refuses for their meaning, such as two types of one name, format.
- Code nested more than about 2,000 brackets deep is an error.
- It does not write through a symbolic link, and cannot see that writing standard output failed.
- It follows links to directories. One that leads back up is skipped.

## Linter

`bin/goose-tools lint [[--json | --sarif] [--no-fixes] | --diff] [--performance-only] [--advice] [--explain-skipped] [--stdlib dir] entry.goose` checks one file and its imports from disk. Give the
program's entry file so imports and calls have their usual context. Run once per program. It uses the same pinned
goosew front end as the language server, including lifetime checks after a successful type check. It never writes
fixes or fetches packages. The wrapper supplies the standard library unless you override it.

| Rule ID | What the checker found |
| --- | --- |
| `redundant-cast` | A cast whose operand already has the type or converts implicitly in context |
| `redundant-reference` | An explicit `&` initializing a field that already binds by reference |
| `constant-comparison` | An ordering comparison decided by the range of an integer type |
| `goose-warning` | Any other front-end warning, such as a deprecated call |
| `goose-error` | A source, syntax, type or lifetime error |

Library warnings are omitted. Use the rule IDs for CI. The checker supplies the message wording, which can change
with a compiler update. Exit status is **0** for clean, **1** for warnings and **2** for errors, including bad
arguments and unreadable input. Errors take precedence. Usage and setup failures go to stderr.

Except with `--diff`, diagnostics go to stdout in order of absolute path, start, end, severity (errors first), rule and message.
Text output uses one-based positions, for example

```text
/project/main.goose:7:20-7:22: warning[redundant-cast]: redundant `as i64`: n converts implicitly to i64
```

`--json` emits an array of objects with `path`, `rule`, `severity` (`warning`, `error` or opt-in `advice`), `range` and `message`.
The range has LSP-style `start` and `end` positions with zero-based `line` and `character`. Both formats count UTF-8
bytes and exclude the end. Each performance finding also includes `evidence.fact` and `evidence.range`,
which identify a supporting token such as a prior lookup or the only read of a temporary.
A clean run prints nothing in text mode and `[]` in JSON mode.

```sh
bin/goose-tools lint --advice tests/performance/costs.goose
bin/goose-tools lint tests/lint/clean.goose              # exits 0
bin/goose-tools lint --json tests/lint/warnings.goose    # three warnings, exits 1
```

For a CI gate that only needs diagnostics, run `bin/goose-tools lint --no-fixes --json entry.goose`.
The ownership and cost checks still run. This mode omits replacements and skips the second compiler
pass on proposed edits. Combine it with `--advice` or `--performance-only`. A patch
request (`--diff`) is incompatible with `--json`, `--sarif` and `--no-fixes`.

Use `bin/goose-tools lint --sarif entry.goose >lint.sarif` to generate a SARIF 2.1.0 report. Run from
the repository root for relative file URIs. Files outside that directory use absolute file URIs.
The report includes the rule catalogue, related locations for supporting evidence and the same
checked fixes as JSON. SARIF counts one-based lines and UTF-16 code units, with the end excluded.
Suggestions and skipped candidates appear as notes when requested. Choose one output format.
Exit codes stay the same.

The rule catalogue is built into the executable. Lookups work without an entry file or a checkout.

```sh
bin/goose-tools lint --list-rules
bin/goose-tools lint --explain shift-left
bin/goose-tools lint --json --list-rules
```

In JSON, `--list-rules` returns a sorted array and `--explain RULE` returns one object.
`enabledByDefault` distinguishes the opt-in suggestions. `canFix` describes a rule's capability.
Check the actual finding for a `fix` before offering a replacement.

### Review a patch

`--performance-only` hides compiler warnings and excludes them from the exit status. Parse, type and
lifetime errors always fail the check. Combine it with `--advice` to inspect performance in an existing
project. Advice alone exits 0.

`lint --diff` sends diagnostics to stderr and writes a unified patch to stdout. Only checked performance
edits enter the patch. A warning without an edit can still give exit status 1 with an empty patch.
The linter rechecks all proposed edits together against in-memory copies of the entry and imports
before offering them in **any** output format. If the combined trial fails, it withholds replacements.
In diff mode that failure exits 2. A successful recheck establishes that the program checks, while the
[rule contracts](PERFORMANCE.md#why-the-query-edits-are-narrow) explain why each substitution is valid.

Run both preview commands from the project root for Git paths. Files outside that directory use
absolute display paths. Standard input uses `<stdin>`. Review a patch against the same snapshot.

```sh
bin/goose-tools lint --performance-only --advice tests/performance/buffers.goose
# The fixture below triggers four warnings. Check the patch without editing anything.
status=0
bin/goose-tools lint --diff tests/performance/relations.goose >build/review.patch || status=$?
test "$status" -eq 1 && git apply --check build/review.patch
```

### Performance

After type and lifetime checking, 30 rules can warn about repeated work and supply a JSON `fix`
with a source `range` and `newText`. Each rule has a [safety argument](PERFORMANCE.md) and
the linter can withhold an otherwise legal change on cost grounds. For example, a short loop
can run faster than setting up a bulk copy. A wide load can stall behind a narrow store
through a different view of the same bytes. Even when two queries read identical
bytes, sharing a result can slow down later divisions. Check the effect on your actual workload.
`python3 -B tests/performance/measure.py wide-byte-load --rounds 32 --json` compares
the CLI edits with the originals and shows counterexamples that lint leaves alone.
Add `--require-gain` to flag CLI edits that lack a majority of faster pairs in
either execution order for elapsed time or CPU time in either profile.
See [how to run the measurements](PERFORMANCE.md#limits-and-reproduction).

For a trusted, standalone benchmark, [verify the actual patch](PERFORMANCE.md#check-a-workload-before-taking-a-patch)
with `bin/goose-tools verify-gain /path/to/bench.goose --diff`.
This separate command **executes** the benchmark. Ordinary lint never does.
It also supports general A/B verification across source files, multi-file patches,
Git revisions, `goosew` codegen flags and compiler binaries; see
[Verify performance gains](#verify-performance-gains).

Use `--explain-skipped` to review candidates the cost or ownership analysis declined.
Each has severity `advice`, a reason in `evidence.skipped`, no fix and no exit penalty.
When available, `evidence.blocker` points to the store, use or call that stopped the edit.
A lower bound can have a `threshold` and an upper bound can have a `ceiling`, both in
the units of `evidence.metric`.
Add `--advice` to see the same checks for optional suggestions. Unrecognized or unsafe
patterns can be silent in both modes.

```sh
bin/goose-tools lint --explain-skipped --performance-only tests/performance/runtime_controls.goose
bin/goose-tools lint --explain-skipped --performance-only tests/performance/shrink.goose
bin/goose-tools lint --json tests/performance/disjoint.goose
```

Lint never writes files. Apply independent edits to the exact input snapshot in descending byte
order and recheck the result.

`--advice` enables 104 more rules for loop work, buffers, materialization, repeated passes,
dictionaries, bounds, layout, stdlib reuse and control cost. Some observations describe a cost without recommending a substitution. For example,
pre-sizing a conversion loop can add an initialization pass even on large inputs. Advice never
carries edits or affects the exit status. See the [rule catalogue](PERFORMANCE.md) for examples,
evidence and limits. Performance checks run only in the CLI. Editor quick fixes still come from
the compiler diagnostics. Editor formatting, including on save, uses the [same layout](STYLE.md) as `fmt`.

## Verify performance gains

`bin/goose-tools verify-gain` compiles and **executes** trusted local Goose benchmarks on Linux x86-64
using strict paired A/B gating. Ordinary `lint` never executes code. Every mode stages variants in a
private temporary directory with identical relative paths, never mutates source files or Git state,
requires identical nonempty stdout, empty stderr and exit status 0 across all warm-ups and measured
pairs, rejects identical Wasm/ELF builds, and gates every profile, input, execution order
(`original-first`, `edited-first`) and metric (elapsed, child CPU) on split-half consistency and
nearest-rank p90 non-regression.

| Mode | Command | What it compares |
| --- | --- | --- |
| Lint edits (default) | `verify-gain bench.goose [--diff]` | CLI performance edits on one standalone file (all subsets up to 4 edits) |
| Source files | `verify-gain --compare-file BEFORE.goose AFTER.goose` | Two `.goose` source files directly |
| Multi-file patch | `verify-gain entry.goose --patch change.diff` | Isolated scratch copy of a project before and after `git apply` |
| Git revisions | `verify-gain entry.goose --compare-git BASE_REF [--head-ref HEAD_REF]` | `git archive` of `BASE_REF` against the working tree or `HEAD_REF` |
| Codegen flags | `verify-gain entry.goose --compare-flags FLAGS_A FLAGS_B` | Same target compiled with two validated `goosew` flag strings |
| Compiler upgrade | `verify-gain entry.goose --compare-goosew GOOSEW_A GOOSEW_B` | Same target compiled with two `goosew` compiler binaries |

Common options:

- `--profiles LIST`: comma-separated profiles from `-O0`, `-O1`, `-O2` (default `-O0,-O2`; e.g. `--profiles -O2` for `-O2`-only flags such as `--wasm-word-views`).
- `--rounds N`: even number of paired rounds, at least 32 (default 32).
- `--input FILE`: feed `FILE` on stdin; repeat to require independent agreement and gain on every case.
- `--args "..."`: extra runtime argv passed to the compiled benchmark after `--`.
- `--project-dir DIR`: explicit project root for multi-file staging (defaults to the entry directory, or Git root for `--compare-git`).
- `--goosew-flags "..."`: common validated `goosew` codegen flags applied to both sides in non-lint modes (disallowed with `--compare-flags` and `--diff`).
- `--json`: emit full samples, per-order medians, p90, split halves, compiler/source/Wasm/ELF/stdout SHA-256 digests and profiles.
- `--diff`: in default lint mode only, write the verified CLI patch to stdout if and only if every check passes.
- `--allow-regression-report`: exit 0 after a clean measurement even when gain is unconfirmed (output mismatches and errors still exit 2; incompatible with `--diff`).

```sh
bin/goose-tools verify-gain bench.goose --diff >build/bench.patch
bin/goose-tools verify-gain --compare-file before.goose after.goose --rounds 48 --json
bin/goose-tools verify-gain src/entry.goose --patch fix.diff --project-dir . --input case.bin
bin/goose-tools verify-gain src/entry.goose --compare-git HEAD~1 --args "10000"
bin/goose-tools verify-gain bench.goose --compare-flags "" "--unsafe-no-index-checks" --profiles -O2
bin/goose-tools verify-gain bench.goose --compare-goosew /opt/goosew-old /opt/goosew-new --allow-regression-report
```

## Region profiler & tuner

For a trusted Goose program, profile and tune Wasm data regions and sparse stacks with:

```sh
bin/goose-tools regions [--input FILE]... [--args "..."] [--opt -O0|-O2] [--headroom PCT] \
    [--compare-modes] [--write-profile FILE] [--json] TRUSTED.goose
```

This separate command compiles and **executes** the trusted program using the cached `goosew` and
`wtime-aot` toolchain (never downloading during execution). Ordinary `lint` never executes code.

- **Static region map:** Reads `goose.region_table` / `goose.region_meta` and `--dump-ir` to list
  every persistent global region and scoped stack-region slot with its Goose symbol, type and
  source location.
- **Dynamic high-water measurement:** Runs the workload with `--compiler classic` under both
  Wasm32 fixed regions and Wasm64 sparse stacks (growing capacity automatically on exhaustion and
  aggregating per-region maxima across repeated `--input FILE` cases and `--args "..."`), captures
  exact peak bytes vs reserved capacity, and flags unused, underutilized/oversized, near-exhaustion
  and overflowed regions.
- **Profile & reserve recommendations:** Computes tuned `--wasm-region-profile` weights from Wasm32
  peaks (and `--wasm-max-pages` when default 16 MiB is insufficient) plus `--wasm-stack-reserve`
  from Wasm64 sparse-stack peaks with configurable `--headroom PCT` (default 25%), writes the
  profile via `--write-profile FILE` (refusing to overwrite sources or inputs), and validates that
  both tuned builds compile and produce identical stdout and stderr.
- **Mode comparison (`--compare-modes`):** Compares Wasm size, ELF size, memory bank count,
  isolated guest peak RSS and wall/CPU time across `--compiler classic` builds of
  `--wasm-fixed-regions`, tuned `--wasm-fixed-regions --wasm-region-profile ...`,
  `--wasm-sparse-stacks` and `--wasm-multi-memory`, checking identical stdout and stderr on every
  warmup and timed execution.
- **Structured output (`--json`):** Emits the full static map, high-water measurements,
  recommendations and mode comparison as JSON.

## Reducer

`bin/goose-tools reduce` is a syntax-aware delta debugger that shrinks a Goose reproducer down to a
minimal valid Goose file. It combines the real lexer and parser in `src/syntax` (exposed via
`bin/goose-tools syntax-spans`) with a multi-pass hierarchical `ddmin` driver (`tools/reduce.py`)
and content-hash memoization so no candidate is evaluated twice.

```sh
bin/goose-tools reduce --cmd './check.sh {file}' big.goose --output min.goose
bin/goose-tools reduce --crash --match 'returned reference' --check-only big.goose
bin/goose-tools reduce --diff-opt big.goose --output min.goose --json
bin/goose-tools reduce --diff-compiler /path/to/goosew-a /path/to/goosew-b --run big.goose
```

Oracles:

- `--cmd SHELL`: runs `SHELL` (substituting `{file}`, or setting `$GOOSE_REDUCE_FILE` and passing
  the candidate path as the last argument when neither appears). Exit status 0 is interesting.
- `--crash [--match REGEX] [--check-only]`: runs `goosew`; interesting when `goosew` exits non-zero
  (or crashes) and stdout+stderr matches `REGEX` (when given).
- `--diff-opt [--include-compile-diff]`: compiles the candidate at `-O0` and `-O2` with `goosew`
  and `wtime-aot` and runs both; interesting when both compile cleanly and their `(returncode,
  stdout, stderr)` differ.
- `--diff-compiler GOOSEW_A GOOSEW_B [--run]`: compares two `goosew` binaries (compile/check, or
  also AOT-compile and execute both with `--run`).

**Note:** `--cmd`, `--diff-opt`, and `--diff-compiler --run` execute the oracle command and/or
compiled candidate program. Run those modes only on trusted local code.

Reduction runs in a fixpoint loop over five hierarchical passes — top-level declarations (`decls`),
function body stubbing (`bodies`), block statements and control-flow unwrapping (`stmts`),
comma-separated fields/variants/parameters/arguments/elements (`items`), and a line-level `ddmin`
fallback (`lines`) — followed by `bin/goose-tools fmt` (kept only if still interesting, or skipped
with `--no-format`). When the initial input parses cleanly, syntax validity is preserved across
reductions unless `--allow-invalid-syntax` is passed. The original file is never modified unless
`--in-place` is given (and `--output` refuses to alias the input). Use `--output FILE`, `--timeout
SEC`, `--max-steps N`, and `--json` for automation. Exits **0** on reduction and **2** on usage
errors or when the initial file does not satisfy the oracle.

## Language server

It checks programs with goosew's own front end, so an editor shows the errors that `goosew --check` would. It has:

- errors and warnings as you type, for open files and those their program imports
- colours (semantic tokens), so an editor needs no grammar for Goose
- hover, go to definition and to a value's type, highlights, references, rename, and the call hierarchy
- completion, including `value.` and `namespace::`, and names of the standard library that still need an import, which it
  adds; signature help
- inlay hints: the types that `let`, `var` and `for` leave out, and the parameters that literal arguments are for
- quick fixes: remove a redundant cast or `&`, add a missing import, namespace or match arm, make a `let` a `var`, take
  the name the error suggests
- document and workspace symbols, folding, and formatting of a file or a range

An editor that runs `source.fixAll` on saving gets a file's redundant casts removed. That is off unless you turn it on.

A file is checked as part of a program: one named in `entryFiles`, or else a file with a `main` that imports it, beside
it or in a directory above. Where several do, it is the first of up to four that has no errors. Without any the file is
checked alone.

After an edit you see syntax and type errors first. Lifetimes are checked when you stop typing, as that can take longer.
In the largest programs here (goose-surf, scriptw, goosew) type errors come after about a second. Completion, highlights and colours do
not wait for that: they use the last program that parsed.

Rename refuses if it could miss a use: where the program has errors, or where the same name is in code that nothing
calls and the checker has not looked at.

Limits: packages imported `from "host/repo@ref"` are not fetched. Workspace symbols cover the program last checked.

### Editors

Any client that starts a server on standard input and output will do. Neovim 0.11:

```lua
vim.filetype.add({ extension = { goose = "goose" } })
vim.lsp.config("goose", {
  cmd = { "/path/to/goose-tools/bin/goose-tools", "lsp" },
  filetypes = { "goose" },
  root_markers = { ".git" },
  init_options = { entryFiles = { "src/main.goose" } },  -- optional
})
vim.lsp.enable("goose")
vim.lsp.inlay_hint.enable()
```

Helix, in `languages.toml`:

```toml
[language-server.goose-tools]
command = "/path/to/goose-tools/bin/goose-tools"
args = ["lsp"]

[[language]]
name = "goose"
scope = "source.goose"
file-types = ["goose"]
comment-token = "//"
indent = { tab-width = 4, unit = "    " }
language-servers = ["goose-tools"]
```

## Interactive worker debugger

Build on Linux x86-64 with Git, Bash, curl and standard Linux tools. The
optional build fetches pinned compiler and runtime sources, builds a
sandboxed goosew and wtime-based debugger, and prepares the examples.
The formatter and language server have a separate build.

```sh
./build.sh --debug
bin/goose-tools debug tests/debug/queue.goose --input 7 --save build/queue.gtrace
```

Type commands at the prompt as you explore. The debugger records one complete
run before the first prompt. A stop shows values **before** its statement.
The number after `#` counts visits from zero. The number after the filename
is a source line. Omit `--save` for an in-memory session.

### Find the bad dispatch

The queue has jobs costing 7, 8 and 9 units. Worker 0 can handle 29 to 31
units, depending on two host reads. The total should be 24. Why did the
simulation send the jobs to worker 1?

```text
(goose) break 13 if charge > candidate
(goose) continue
#14 queue.goose:13
    estimate |             total += charge;
(goose) locals
#14 queue.goose:13 depth=7 urgent=true total=7 i=1 candidate=8 charge=16
(goose) rwatch charge
charge first visible at #14 = 16. Returning to #13 before it entered scope.
#13 queue.goose:12
    estimate |             let charge = if i == 1 { candidate * 2 } else { candidate };
(goose) step
(goose) finish
(goose) locals
(goose) replay
replay matched worker=1 memory_bytes=16777216
(goose) quit
```

The second job was counted twice, bringing the total to 32. To work backwards
without knowing which job failed, try `break 16`, `continue`, `locals`, then
`rwatch total` twice in a fresh session. The first jump explains the change
from 23 to 32. The second catches the jump from 7 to 23. Use `bt`, `up` and
`locals` to check the input in the caller.

### Test a fix on the same recorded inputs

The build makes `correct.wasm` by changing line 12 to `let charge = candidate;`.
Compare that change against the recording, even after the original source
has changed or been deleted.

```sh
bin/goose-tools debug --open build/queue.gtrace --compare build/correct.wasm
```

```text
Reused 3 recorded reads. Both replays verified.
First local difference at #14  charge 16 -> 8
  before  queue.goose:12 |             let charge = if i == 1 { candidate * 2 } else { candidate };
  after   correct.goose:12 |             let charge = candidate;
First host difference at event #3  dispatch 1 -> 0
Dispatches 1 -> 1   Outcome worker=1 -> worker=0
```

The prompt opens on the **original** execution at the first difference.
Try `locals`, `back` and `diff`. You can also use `--compare my-fix.goose`
with a live run or a saved file. Each build must replay independently and
consume the same input, clock and random reads in order. A changed read
sequence fails. Locals are compared along the common sequence of visits by
function name, line, call depth and caller stop. A changed layout may end
the comparison early. Matching mapped values alone cannot establish
program equivalence.

To investigate a failure, try
`bin/goose-tools debug build/trap.wasm --input 7`. A checked divide by zero
lands on the last mapped statement. `locals` shows `load=32`. `back` returns
to the estimate that produced it. `replay` verifies the same trap.

### Debug concurrent workers

Use the [worker schedule walkthrough](debug/worker-schedules.md) to
find, rewind and fix a double dispatch. A bounded search runs independent
schedules in parallel and opens the selected execution at the prompt.

```sh
bin/goose-tools debug --parallel tests/debug/claim.goose --input 7 \
    --explore 1000 --jobs 4 --save build/claim.gtrace
```

Try `duplicate`, `back`, `locals` and `shared`. The worker saw a free job
but another worker now owns it. `threads`, `thread 2`, `tstep`, `tback`
and `races` let you follow the two workers. For a lock cycle, run the
same command with `locks.goose`, `--explore 4096` and a new recording
path, then use `deadlock` and `wait 1`.

```sh
bin/goose-tools debug --open build/claim.gtrace --compare tests/debug/claim-fixed.goose
```

The opt-in host schedules real Goose `thread_fn` instances at cooperative
boundaries with private Wasm memories. The simulated shared slots and
mutexes are explicit imports. Search requires Python 3 and uses a virtual
clock and random stream. A direct run with `--schedule 0012` records live
observations. Full replay starts every worker from scratch.

### Prompt reference

| Command | Effect |
| --- | --- |
| `break 13`, `break queue.goose:13` | Mark recorded visits in the selected frame's file or an explicit file |
| `break 13 if i == 1` | Filter by a scalar condition. Separate the operands and operator with spaces |
| `breakpoints`, `clear 13`, `clear` | List marked stops, remove a location, or clear all |
| `continue`, `rc` | Seek the next or previous breakpoint. Continuing past the last one verifies completion |
| `step`, `back`, `next`, `finish` | Step into, reverse one statement, step over, or return to the caller |
| `rnext`, `rfinish` | Step back over a call, or rewind directly to the caller's pre-call statement |
| `watch total`, `rwatch total` | Find the next observed change or return to the statement preceding a change or first observation |
| `locals`, `print total` | Show all mapped locals or one typed value. Shadowed bindings are marked `[outer]` |
| `bt`, `frame 1`, `up`, `down` | Inspect the call stack. Frame 0 is innermost. Caller values are the last observation before the call |
| `source`, `list`, `list all` | Show nearby mapped source, nearby stops, or the full execution |
| `goto 14`, `restart`, `diff` | Seek by stop number, return to stop 0, or revisit a comparison |
| `events`, `stats` | List host events or see limits in use and where the last seek resumed |
| `replay`, `help`, `quit` | Verify the run from the start, list commands, or exit. EOF also exits |

Conditions accept `==`, `!=`, `<`, `<=`, `>` and `>=`. Use an integer or
boolean literal or a same-type local on the right. Floating-point values
can be inspected. There is no expression evaluator. Watches follow the
same binding and invocation at mapped stops. Writes between observations
can go unseen.

### Scope, privacy and limits

- Use a single `.goose` file with standard library imports, or supply a
  direct Goose Wasm module compiled with `-O0 --target wasm-direct --wasm-debug-map`.
  Optimized guests, aggregates and values without a mapped scalar Wasm slot
  are outside this debugger. Older v1 maps retain limited i64 support.
- The compiler sees only a private copy of that file and the bundled
  standard library. The debugger receives selected bytes and commands over
  stdin. Map names are display labels and never authorize file access.
  The guest has no filesystem, network, process or environment access.
- The single-threaded host allows integer input (0 to 1,000,000), clock
  and random reads, simulated dispatches, debug probes and checked aborts.
  Unsupported calls, shared memory, start sections and resource failures
  reject the run. Limits include 1 MiB per module, 64 MiB guest memory,
  10 million fuel, 65,536 stops, 1,048,576 mapped values and 4,096 host events.
- **Keep recordings private.** They include the original module, constants,
  mapped source excerpts and host reads. `--save` creates a new file with
  mode 0600 and refuses to overwrite an existing path. On reopening, wtime
  validates the file and rebuilds the history inside the sandbox. Checksums
  detect corruption and do not authenticate the author.
- wtime can checkpoint every 256 probes within a 32 MiB logical budget.
  Seeks resume from the nearest eligible checkpoint or from the beginning.
  Full replay always starts fresh and checks ordered events, stops, locals,
  termination, globals and guest memory. See the
  [runtime format and limits](https://github.com/mewhhaha/wtime/blob/571fafc56d1f989544cdb5d97ee055a5479cf814/docs/worker-replay.md).

### Automation and measurements

Appending commands selects batch mode. `break=FILE:LINE` immediately seeks
the next match. Command errors exit with status 2 in batch mode. At the
prompt a bad command leaves the cursor unchanged.

```sh
bin/goose-tools debug build/queue.wasm --input 7 goto=14 locals back locals replay
python3 -B tests/test_debug.py
python3 -B tests/test_parallel.py
python3 -B tests/debug/measure.py
```

The script reports medians of nine batches on a short worker and a
2,500-job loop. The plain module (`--normal N`) has no probes. The mapped
one (`--bench N`) runs without recording, with recording, then with full
verification. Each batch discards one warmup. Timings include a fresh
Store, linking, instantiation and execution. They exclude compilation,
decode, process startup and display. Separate back-step measurements
include pipes and prompt display. Results depend on the machine and guest.

For local compiler or runtime development, point `GOOSE_TO_WASM` at a
compatible compiler checkout and `WTIME_SRC` at the runtime's `src` directory
when running `./build.sh --debug`. `GOOSE_OPT` controls the debugger host.
Debug guests always use checked `-O0`.

## Expander

`bin/goose-tools expand [--kind all|const|generic|coro] [--filter NAME] [--include-stdlib] [--no-format] [--json] [--stdlib dir] ENTRY.goose`
inspects compile-time expansions produced by the embedded Goose front end without executing user code:

- `generic`: monomorphized `struct`, `enum`, and `fn` specializations with concrete type arguments and bodies.
- `const`: evaluated `const if` and `const for` statements, record initializers, and match arms.
- `coro`: lowered `coro fn` state structs (with field byte offsets), frame structs, state tags, yield points with kept locals, and resume/result logic.

Snippets are formatted with the built-in formatter unless `--no-format` is passed. `--filter NAME` matches by
substring on the expansion name, `--include-stdlib` includes standard-library expansions, and `--json` emits a
sorted array of `{kind, name, path, range, originPath, originRange, typeArgs, code}` records. Exit status is
**0** on success and **2** on bad arguments, unreadable input, or parse/type/lifetime errors.

## Auditor

`bin/goose-tools audit [--include-stdlib] [--fail-on KIND]... [--json] [--stdlib dir] ENTRY.goose`
statically audits a Goose program and its imports without executing user code:

- `extern`: every `extern fn` declaration with its external symbol, library, location, `stdlib`, `mainThreadOnly`, and reachability.
- `trusted` & unsafe casts: every `trusted fn`, the front end's unsafe reference cast flags, and every unchecked `as!` cast with source/target types.
- `embed`: every `embed_file` and `embed_shader` call with resolved path/label, shader stage, byte count, and location.
- `thread`: every `thread_fn` with its reachable global variable closure (`thread_globals`), queue message types and operations, indirect-call status, and `mainThreadOnly` status.
- Minimal `wtime` sandbox capabilities derived from reachable host/os `extern` imports (`pure`, `files (--allow-files)`, `env (--allow-env)`, `stdio`, `time`, `random`, `process`, `ffi`).

Repeat `--fail-on KIND` (`extern`, `trusted`, `unsafe-cast`, `embed`, `thread-global`) as a CI gate: exits **1**
if any non-stdlib finding of a gated kind exists (or any finding when `--include-stdlib` is set), **0** otherwise,
and **2** on bad arguments, unreadable input, or check errors.

## Compiler inspection and binary bloat

`inspect` and `bloat` use the cached `goosew` and `wtime-aot` compilers from `./build.sh` (without downloading) to inspect Goose IR (`--dump-ir`), Wasm bytecode (`--wasm-names --wasm-stats`), and AOT x64 machine code (`wtime-aot --backend x64 --function-map`).

```sh
bin/goose-tools inspect main.goose
bin/goose-tools inspect --ir --wasm --asm --fn scale_sum main.goose
bin/goose-tools inspect --diff-opt --fn work main.goose
bin/goose-tools inspect --diff after.goose --wasm --asm before.goose
bin/goose-tools bloat --group-by fn --top 20 main.goose
bin/goose-tools bloat --group-by file main.goose
bin/goose-tools bloat --group-by origin main.goose
bin/goose-tools bloat --group-by section main.goose
bin/goose-tools bloat --wasm-only --json main.goose
```

`inspect` accepts `--ir`, `--wasm`, `--asm`, repeatable `--fn NAME`, `--opt -O0|-O2`, `--diff-opt`, `--diff OTHER.goose`, repeatable `--goosew-flag FLAG`, and `--json`. Omitting the view flags prints a summary and per-function Wasm/x64 breakdown (plus Wasm and x64 disassembly when `--fn` is given).

`bloat` accepts `--opt -O0|-O2`, `--top N` (`0` for all), `--group-by fn|file|origin|section`, `--wasm-only`, repeatable `--goosew-flag FLAG`, and `--json`. `--group-by origin` attributes generic specializations back to their generic declarations using `--dump-ir` `origin` chains and reports `const for` and `inline` expansions. `--group-by section` breaks down Wasm sections, ELF segments, and `embed_file` / `embed_shader` payloads inside Wasm data segments.

## Compile profiler

`bin/goose-tools compile-profile [--opt -O0|-O2] [--cache-dir DIR] [--explain-cache] [--check-warm] [--compare-edit FILE=MODIFIED_FILE | --snapshot-before FILE] [--top N] [--rounds N] [--json] ENTRY.goose`
profiles `goosew` compile phases, AST/generic/lifetime complexity, and incremental cache behavior.
It **does not execute** the compiled target program (it only invokes `goosew` in compilation, `--check`,
and `--dump-ir` modes). However, `goosew` itself runs with the caller's filesystem and environment access,
reads `embed_file` paths, and can fetch remote package imports, so run `compile-profile` only on trusted
inputs or inside an isolated environment.

- **Phase timings** (`--rounds N` for median/min/max): parse, typecheck, lifetime, optimize, and backend times
  in ms and % share, plus node, type, function, source-file, and Wasm module sizes.
- **Complexity attribution**: top source files by AST nodes/declarations/emitted functions, top functions by AST
  nodes and decoded Wasm body bytes (`--wasm-names`), generic monomorphization fan-out grouped back to each
  generic `origin`, `const if` / `const for` expansion pressure relative to `expansion_limit` (100,000), and
  lifetime-checker signals (`F_CHECKFREE`, reference-parameter and `root struct` density, recursive call-graph
  SCCs, and `lifetime_ns` share of check time).
- **Incremental cache & lifetime-island analysis** (`--cache-dir DIR`, `--explain-cache`, `--check-warm`,
  `--compare-edit FILE=MODIFIED_FILE`, `--snapshot-before FILE`): inspects `m_*.manifest`, `l_*.life`, and
  `is_*.isl`/`.isld` before and after builds, verifies cold-vs-warm hits, and attributes invalidations to exact
  changed sources/`.build`/`embed_file` entries, token-identical comment edits, global/type/signature vs body-only
  changes, `F_CHECKFREE` presence, or build-flag changes.

```sh
bin/goose-tools compile-profile --rounds 3 --top 10 src/main.goose
bin/goose-tools compile-profile --check-warm tests/performance/costs.goose
bin/goose-tools compile-profile --cache-dir build/cache --explain-cache src/main.goose
bin/goose-tools compile-profile --compare-edit lib.goose=lib_v2.goose --json main.goose
```

## Tests

```sh
GOOSEW_DAEMON=0 GOOSE_TEST_PERFORMANCE=1 GOOSE_OPT=-O2 ./build.sh
python3 tests/test_opinionated.py
python3 tests/test_format.py
python3 tests/test_lsp.py
python3 tests/test_lint.py
python3 tests/test_expand_audit.py
python3 tests/test_inspect_bloat.py
python3 tests/test_performance.py
python3 tests/test_verify_gain.py
python3 tests/test_costs.py
python3 tests/test_compile_profile.py
python3 tests/test_regions.py
python3 tests/test_reduce.py
```

MIT licensed. See [THIRD_PARTY.md](THIRD_PARTY.md) for the parts from elsewhere.
