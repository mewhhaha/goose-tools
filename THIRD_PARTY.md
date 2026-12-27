# Third-party code

- `src/syntax/` and the messages and options of `src/fmt.goose` are a port of the lexer, parser and formatter of
  [aardappel/goose](https://github.com/aardappel/goose) at `6a4acbf24437950c4b6351f7839840149f2415c6`, changed to
  recover from errors. `tests/format_cases.py` is from its `test/format.py`. Apache-2.0, in
  `licenses/goose-APACHE-2.0`.
- `src/frontend/`, which `frontend.sh` fetches and edits at build time, is the front end of
  [goose-to-wasm](https://github.com/mewhhaha/goose-to-wasm) v2026.6-33. MIT, in `licenses/goose-to-wasm-MIT`.
- The build puts that release's standard library in `build/stdlib`.
- The optional `./build.sh --debug` builds an additional compiler and standard library from
  [goose-to-wasm](https://github.com/mewhhaha/goose-to-wasm/tree/c7dd5bee1cf51aa34746e27299d62a7cfabd6191).
  MIT, in `licenses/goose-to-wasm-MIT`.
- The optional debugger embeds the decoded interpreter and replay host from
  [wtime](https://github.com/mewhhaha/wtime/tree/f634d3899ebb3f01a8995cbdf0bf3c5bf0453c65).
  Used under MIT, in `licenses/wtime-MIT`. Both source revisions are pinned in `debug/bootstrap.sh`.
