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
- hover, go to definition, highlights, references, and rename
- completion, including `value.` and `namespace::`, and signature help
- document and workspace symbols, folding, and formatting of a file or a range

A file is checked as part of a program: one named in `entryFiles`, or else a file with a `main` that imports it, beside
it or in a directory above. Without either it is checked alone.

Rename refuses if it could miss a use: where the program has errors, or where the same name is in code that nothing
calls and the checker has not looked at.

Limits: packages imported `from "host/repo@ref"` are not fetched. Workspace symbols cover the program last checked.
There are no semantic tokens, inlay hints or call hierarchy yet.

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
```

MIT licensed. See [THIRD_PARTY.md](THIRD_PARTY.md) for the parts from elsewhere.
