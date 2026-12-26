# goose-tools

A formatter and a language server for [Goose](https://github.com/aardappel/goose), written in Goose. They need no
upstream Goose installed.

```sh
./build.sh                          # Linux x86-64; fetches pinned tools
bin/goose-tools fmt src             # rewrite files in the standard layout
bin/goose-tools fmt --check src     # list the files that are not
bin/goose-tools lsp                 # for an editor to start
```

`goosew` compiles it to WebAssembly and `wtime-aot` that to one sandboxed executable. The pinned releases are in
`build.sh`; `bin/goose-tools` gives the executable leave to open files and to read `$PWD`.

## Formatter

`fmt` takes the options of upstream `goose format`: files, directories, `-` for standard input, `--check` and
`--verify`. Its output is byte for byte upstream's, as of commit `6a4acbf`. It exits 0 for formatted, 1 where `--check`
found a file that is not, and 2 for an error.

With `GOOSE_UPSTREAM` set to `bin/goose-tools`, `goosew fmt` uses it:

```sh
GOOSE_UPSTREAM=$PWD/bin/goose-tools goosew fmt src
```

Where it differs from upstream:

- It accepts `x[n as i64..m]`, as goosew does.
- It checks syntax only. A few files that upstream refuses for their meaning, such as two types of one name, format.
- Code nested more than about 2,000 brackets deep is an error.
- It does not write through a symbolic link, and cannot see that writing standard output failed.
- It follows links to directories. One that leads back up is skipped.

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

Build from sibling checkouts on Linux x86-64 with
[the wtime replay host](https://github.com/mewhhaha/wtime/pull/114) and
[the goosew source map](https://github.com/mewhhaha/goose-to-wasm/pull/100).
Use the bootstrap versions pinned in `build.sh` (on PATH, or set `GOOSEW`
and `WTIME_AOT`). The normal formatter and LSP build stays independent.

```sh
./build-debug.sh
tests/debug/build.sh
bin/goose-tools debug build/worker.wasm --input 7
```

With no trailing commands the debugger records one complete run, stops at
the first mapped statement, and prompts for each command. For example, try
these commands one at a time.

```text
(goose) break 14
(goose) continue
(goose) locals
#6 tests/debug/worker.goose:14 queued=7 tick=1 jitter=1 east=8 west=2 chosen=0
(goose) back
(goose) locals
#5 tests/debug/worker.goose:13 queued=7 tick=1 jitter=1 east=8 west=2
(goose) step
(goose) replay
replay matched worker=0 memory_bytes=16777216
(goose) quit
```

Worker 0 is east. Why send it another job when it already has eight and west has
two? Rewind to line 13 and inspect the operands of `east > west`. The comparison
selects the busier worker. Run the same session with `build/fixed.wasm`, where
the fixture build changes only `>` to `<`. Input 7 always makes east longer,
regardless of clock and random bits. The corrected decision is `chosen=1`.

| At the prompt | Effect |
| --- | --- |
| `break 14` or `break tests/debug/worker.goose:14` | Mark every recorded visit in the current or named file |
| `continue` | Seek the next marked stop, or verify through completion |
| `list`, `breakpoints` | Show recorded stops or just marked stops |
| `clear 14`, `clear` | Remove a location or all breakpoints |
| `step`, `back`, `locals` | Move by one recorded statement or inspect pre-statement values |
| `restart`, `replay` | Return to the first stop or verify to the end of the same recording |
| `help`, `quit` | Show the command list or exit. EOF also exits. |

Each seek starts a fresh wtime Store and checks the prefix, so cost grows
with distance from the start. State stays in process. To run without prompts,
append commands to the launch line. In this mode `break=FILE:LINE` immediately
seeks the next match. Command errors exit with status 2 in scripts and leave
the cursor unchanged at the prompt.

```sh
bin/goose-tools debug build/worker.wasm --input 7 \
    break=tests/debug/worker.goose:13 locals step locals back locals replay
python3 -B tests/test_debug.py
python3 -B tests/debug/measure.py
```

The debugger embeds the decoded interpreter from `../wtime/src` (`WTIME_SRC`).
The fixture script builds a temporary copy of the compiler from
`../goose-to-wasm` (`GOOSE_TO_WASM`), compiles the worker both with and without
`--wasm-debug-map`, and runs the runtime's divergence tests. A stock compiler's
function names alone cannot supply stops or local slots.

The launcher sends the Wasm bytes and terminal commands over stdin to the
sandboxed debugger with no filesystem or environment grants. The guest sees
only a bounded integer input (0..1000000), clock, random word and one simulated
dispatch. Unsupported imports, Goose output calls, shared memory and start
sections fail. The first slice supports direct, unoptimized Goose Wasm, outer
function-block statements and prior simple i64 declarations in Wasm locals.
Map labels are never opened as paths. The runtime validates indexes and types
but cannot establish that a label describes the original source. Recording
must complete successfully. There is no persisted trace or optimized guest
debugging.

`--normal N` runs without recording. `--bench N` measures no recording, recording
and verified replay on the same instrumented module. Both discard one warmup.
The measurement script also times the plain module. Timings include fresh Store
creation, linking, instantiation and execution, excluding decode, compilation,
process startup and display. They describe this small fixture only.

## Tests

```sh
python3 tests/test_format.py
python3 tests/test_lsp.py
```

MIT licensed. See [THIRD_PARTY.md](THIRD_PARTY.md) for the parts from elsewhere.
