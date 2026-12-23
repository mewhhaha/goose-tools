# Working here

- `./build.sh`, then both files in `tests/`, at `GOOSE_OPT=-O0` and `-O2`. Format with the tool itself.
- `src/syntax` must agree with upstream's formatter byte for byte. After a change there, compare on every Goose file at
  hand, and on copies with their spacing and brackets mangled.
- `src/frontend` is generated. Change `frontend.sh` instead. Its edits fail loudly if the pinned source moved on.
- `src/syntax` is namespace `syn`, because the front end declares `T_*` and more outside any.
- Read standard input at most 4096 bytes a call: goosew v2026.6-18 can lose data beyond that.
- A wtime-aot executable cannot open paths with `..`. Use `plain_path`, and never let an unknown `$PWD` become `/`.
- The server must answer every request and never end on bad input. It may read files but never the network.
