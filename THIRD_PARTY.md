# Third-party code

- `src/syntax/` and the messages and options of `src/fmt.goose` are a port of the lexer, parser and formatter of
  [aardappel/goose](https://github.com/aardappel/goose) at `6a4acbf24437950c4b6351f7839840149f2415c6`, changed to
  recover from errors and use the project layout. `tests/format_cases.py` adapts its `test/format.py`. Apache-2.0, in
  `licenses/goose-APACHE-2.0`.
- `src/frontend/`, which `frontend.sh` fetches and edits at build time, is the front end of
  [goose-to-wasm](https://github.com/mewhhaha/goose-to-wasm) v2026.6-37. MIT, in `licenses/goose-to-wasm-MIT`.
- The build puts that release's standard library in `build/stdlib` and embeds the pinned
  `std.goose` and `dictionary.goose` for byte comparison.
- The optional `./build.sh --debug` builds an additional compiler and standard library from
  [goose-to-wasm](https://github.com/mewhhaha/goose-to-wasm/tree/d58e4fb4d6b9e19b5b6e51b755850b0f9c2bd2e4).
  MIT, in `licenses/goose-to-wasm-MIT`.
- The optional debugger embeds the decoded interpreter and replay host from
  [wtime](https://github.com/mewhhaha/wtime/tree/1b8ec286c2f3dde52de5f1695e09805a59910c2b).
  Used under MIT, in `licenses/wtime-MIT`. Both source revisions are pinned in `debug/bootstrap.sh`.
