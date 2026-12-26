# goose-tools

A formatter, linter and language server for [Goose](https://github.com/aardappel/goose), written in Goose. They need no
upstream Goose installed.

```sh
./build.sh                          # Linux x86-64; fetches pinned tools
bin/goose-tools fmt src             # rewrite files in the project layout
bin/goose-tools fmt --check src     # list the files that are not
bin/goose-tools lint src/main.goose # check a program and its imports
bin/goose-tools lsp                 # for an editor to start
```

`goosew` compiles it to WebAssembly and `wtime-aot` that to one sandboxed executable. The pinned releases are in
`build.sh`; `bin/goose-tools` gives the executable leave to open files and to read `$PWD`.

## Formatter

There is [one layout for review](STYLE.md) in the CLI and editor. It keeps field names and comments
independent of neighboring lines, splits long conditions and keeps expanded lists vertical.
Formatting never runs lint.

`fmt` accepts files, directories, `-` for standard input, `--check` and `--verify`. It exits 0 for
formatted, 1 when `--check` finds differences, and 2 for an error. When migrating a repository, make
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

`bin/goose-tools lint [--json] [--advice] [--stdlib dir] entry.goose` checks one file and its imports from disk. Give the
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

Diagnostics go to stdout in order of absolute path, start, end, severity (errors first), rule and message.
Text output uses one-based positions, for example

```text
/project/main.goose:7:20-7:22: warning[redundant-cast]: redundant `as i64`: n converts implicitly to i64
```

`--json` emits an array of objects with `path`, `rule`, `severity` (`warning`, `error` or opt-in `advice`), `range` and `message`.
The range has LSP-style `start` and `end` positions with zero-based `line` and `character`. Both formats count UTF-8
bytes and exclude the end. A clean run prints nothing in text mode and `[]` in JSON mode.

```sh
bin/goose-tools lint --advice tests/performance/costs.goose
bin/goose-tools lint tests/lint/clean.goose              # exits 0
bin/goose-tools lint --json tests/lint/warnings.goose    # three warnings, exits 1
```

### Performance

After a successful check, lint also warns about `duplicate-scan` and `repeat-trim`. The former can include
an optional JSON `fix` with a source `range` and `newText`. Lint never edits the file. The range refers to the
exact input snapshot. Apply independent edits in descending byte order and check the result again.

`--advice` adds conditional findings with severity `advice`. These do not affect the exit status and never
carry edits. Each describes a specific operation and a possible alternative to measure. See
[Performance checks](PERFORMANCE.md) for the rules, evidence, applicability and limits. Performance rules are
CLI-only. Editor quick fixes and format-on-save are unchanged.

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

## Tests

```sh
python3 tests/test_format.py
python3 tests/test_lsp.py
python3 tests/test_lint.py
python3 tests/test_performance.py
```

MIT licensed. See [THIRD_PARTY.md](THIRD_PARTY.md) for the parts from elsewhere.
