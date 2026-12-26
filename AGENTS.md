# Working here

- `./build.sh`, then each `tests/test_*.py`, at `GOOSE_OPT=-O0` and `-O2`. Format with the tool itself.
- `src/syntax` follows STYLE.md. Verify the same layout in the CLI and editor, stable second passes, and exact
  token and comment preservation. Compare with upstream for parse and documentation agreement on all available
  Goose files and copies with spacing and brackets mangled. Layout differences are intentional.
- `src/frontend` is generated. Change `frontend.sh` instead. Its edits fail loudly if the pinned source moved on.
- `src/syntax` is namespace `syn`, because the front end declares `T_*` and more outside any.
- Read standard input at most 4096 bytes a call: goosew v2026.6-18 can lose data beyond that.
- A wtime-aot executable cannot open paths with `..`. Use `plain_path`, and never let an unknown `$PWD` become `/`.
- The program that questions are answered from is `good(v)`; `spare(v)` is for the next check and for trials. `token_nodes`
  is of the good one: index the spare before using what reads it, and the good one again after.
- An edit has its types checked (`check_root`), then its lifetimes (`check_root_lifetimes`). Answer what an editor asks by
  itself, as the cursor moves or text is typed, without a new check: `program_source(v, document, false)`.
- After a change to the server, try random edits on real projects too. Broken code can end goosew's own checker; the edits
  at the end of `frontend.sh` are for that.
- The server must answer every request and never end on bad input. It may read files but never the network.
