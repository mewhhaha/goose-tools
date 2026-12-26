# Performance checks

Run `bin/goose-tools lint --json --advice entry.goose`. The command checks one program without executing it.
The checker supplies the types, symbols, specialized callees, scope owners, linearity and reachability flags.
A program with errors gets no performance findings. The additional rules are separate from the compiler's
existing correctness and style messages.

## Default warnings

| ID | Required evidence | Action |
| --- | --- | --- |
| `duplicate-scan` | Adjacent inferred immutable i64 bindings call the same specialization of find, rfind or position with identical byte parameters. | Reuse the first result. JSON includes a replacement for the second call. |
| `repeat-trim` | A trim of a parameter already checked the same boundary or both boundaries. The views have identical types. | Keep just the inner call. Review manually. |

For example, in a function taking `s: const u8[:]` and `t: const u8[:]`, the second initializer below can be
replaced with `first`.

```goose
let first = find(s, t);
let again = find(s, t);
```

**Why this edit is narrow.** Both callees must resolve to the identical standard-library symbol. The build
pins the reference library by SHA-256 and the loaded library must match byte for byte. These three bodies
read bytes using primitive operations and return i64. The arguments are names of the same immutable parameters
of this function, either const byte slices or a byte needle for position. No owners, callbacks, conversions
or implicit element overloads are involved. Read-only aliases may overlap. The only intervening operation
binds a fresh scalar. No writes to the input can occur between these reads in ordinary single-threaded Goose.
The original first search remains, including its bounds and arithmetic checks. If it returns, the same
deterministic search over unchanged input has the same result. No evaluation moves across a branch or loop.
The edit uses the preceding binding's exact spelling and leaves the second declaration and its type intact.
A different specialization, extra statement, mutable binding, multiple checked instances of the binding,
nontrivial argument, comment inside the call, unsafe reference cast or reachable thread function blocks the edit.
Do not apply edits to stale source or code that relies on externally mutated memory or resource exhaustion.

## Optional advice

All alternatives require review and measurement. Effects, storage lifetime, capacity, traps and failure order
may make a suggested alternative unsuitable. None of these findings has a machine edit.

| ID | Operation visible in the checked program | Alternative to investigate |
| --- | --- | --- |
| `loop-scan` | The only loop operation accumulates an unchanged byte search in a fresh i64. | Cache on first use, retaining zero trips and the addition order. |
| `prefix-search` | A forward search is compared only with zero. | Test the prefix, preserving empty-needle and negation behavior. |
| `copy-length` | A scalar growable array is copied before reading its length. | Read the source length if copying and its possible failures are unnecessary. |
| `concat-length` | Two appends construct a temporary before reading its length. | Checked length addition, respecting input evaluation and array limits. |
| `append-concat` | Two appends construct a temporary which is appended again. | Append separately only after checking aliasing, order and growth. |
| `split-first` | All fields are materialized before selecting field zero. | Take the first result of split_once. |
| `split-count`, `word-count` | An array of views is built just to take its length. | Count with each_split or each_word, retaining empty-field semantics. |
| `split-iteration`, `word-iteration` | A loop consumes a newly built array of views. | Stream only if the source and separator stay stable and control flow permits. |
| `front-removal`, `front-insertion` | The loop's only statement shifts elements from index zero. | A head cursor, queue or reverse batch if intermediate contents are unobserved. |
| `push-loop` | Each element is pushed unchanged into a growable scalar array. | Check for overlap before considering append. |
| `fill-loop` | An unchanged scalar parameter is pushed for each iteration of an integer count. | Consider resize with fill after checking count sign, overflow and capacity. |

## Limits and evidence

The contracts target goose-to-wasm v2026.6-29. See its `selfhost/IR.md`, `checker.goose`,
`checker_lifetimes.goose`, `optimizer.goose` and `codegen.goose`. Builtin IDs 15, 21, 24 and 25 denote
copy, len, push and append. The Wasm lowering evaluates the array before extracting its length, constructs
aggregate copies, and updates a growable array for each push. The standard-library scans, shifts and view
builders can be inlined and still execute their loops. Array length reads and ordinary bounds checks alone
are intentionally ignored because the backend can hoist or eliminate them.

Only direct statements and selected direct expressions in checked, reachable function bodies are considered.
Nested control flow, generic origins, arbitrary effect inference, global alias analysis, precise trip counts,
reserve sizing and interprocedural dead-code elimination are outside the analysis. Findings describe work
when a site executes. There is no guarantee of a hot site or a speedup. The linter does not compile each
user program or inspect its final binary. Revalidate these contracts and the lowered fixtures on compiler
updates. The executable tests give finite evidence, not a proof for all inputs and backends.
