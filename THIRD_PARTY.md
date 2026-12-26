# Third-party code

- `src/syntax/` and the messages and options of `src/fmt.goose` are a port of the lexer, parser and formatter of
  [aardappel/goose](https://github.com/aardappel/goose) at `6a4acbf24437950c4b6351f7839840149f2415c6`, changed to
  recover from errors and use the project layout. `tests/format_cases.py` adapts its `test/format.py`. Apache-2.0, in
  `licenses/goose-APACHE-2.0`.
- `src/frontend/`, which `frontend.sh` fetches and edits at build time, is the front end of
  [goose-to-wasm](https://github.com/mewhhaha/goose-to-wasm) v2026.6-29. MIT, in `licenses/goose-to-wasm-MIT`.
- The build puts that release's standard library in `build/stdlib` and embeds the pinned `std.goose` for byte comparison.
