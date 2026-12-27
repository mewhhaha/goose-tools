# Performance checks for Goose

`goose-tools lint` checks an entry file and its imports with Goose’s own front end. It reads files
without executing the program, fetching packages or changing source. These checks are CLI-only.

```sh
./build.sh
bin/goose-tools lint --list-rules
bin/goose-tools lint --explain invariant-guard
bin/goose-tools lint --json tests/performance/relations.goose    # four warnings, exit 1
bin/goose-tools lint --advice tests/performance/encoding.goose   # suggestions, exit 0
bin/goose-tools lint --advice tests/performance/controls.goose   # clean, exit 0
```

The [CLI reference](README.md#linter) describes compiler diagnostics, exit codes and UTF-8 byte ranges.
A type or lifetime error suppresses the performance pass. The 30 warnings below affect the exit
status. The 90 suggestions require `--advice`, carry severity `advice`, never include a fix and do
not affect the exit status. Each message identifies the work visible at the site, if it executes.
Profile a representative input before adopting an alternative.

Every performance finding has an `evidence` object. Its `range` points to a supporting token in the
same file. The `fact` explains its role. For example, a second sort points back to the first sort.
A saved copy used only for its length points forward to `len`. The two ranges can overlap, as
when a zero inside `resize(0)` explains the replacement. If the checker cannot tie the evidence
to that source, the linter withholds the finding and edit. Compiler messages are independent.

Simple paths can supply `receiver` and `input`. For example, on
`for i in 1440000 { pixels.push(255); }` the loop supplies `iterations: 1440000` and
`elementBytes: 1`. A variable trip count stays absent. These are counts if the loop completes.
When space is proven, `spaceFor` is a lower bound in elements on the room available before the loop.
Adjacent calls can show `operations` and the end of the run. No count estimates time or hotness.

## Default warnings

| Rule | Checked evidence | Replacement or action |
| --- | --- | --- |
| `duplicate-scan` | Same byte `find`, `rfind` or `position` twice | Reuse the first index, including the missing sentinel. |
| `duplicate-boundary` | Same `starts_with` or `ends_with` twice | Reuse the first boolean. |
| `duplicate-reduction` | Same byte `sum`, `min` or `max` twice | Reuse the first byte. |
| `duplicate-hash` | Same byte-slice `hash` twice | Reuse the first u64. |
| `duplicate-comparison` | Same lexicographic byte comparison twice | Reuse the first i64. |
| `duplicate-membership` | Same byte `contains` twice | Reuse the first boolean. |
| `reuse-membership` | `position(s,q)` then `contains(s,q)` | Test `index >= 0`. |
| `reuse-prefix` | `find(s,t)` then `starts_with(s,t)` | Test `first == 0`. |
| `reuse-suffix` | `rfind(s,t)` then `ends_with(s,t)` | Test `last >= 0 && last + t.len == s.len`. |
| `reverse-comparison` | `compare(s,t)` then `compare(t,s)` | Negate the preceding order. |
| `reuse-search-hit` | Both byte searches only need to agree on a hit | Test the earlier index or reuse the earlier boolean. |
| `reuse-byte-test` | Equivalent byte membership tests, or two first-byte predicates | Reuse the boolean with the correct polarity. |
| `reuse-prefix-test` | A first-match-at-zero predicate and the same prefix test | Reuse the boolean, inverting it for the opposite question. |
| `first-byte-test` | Byte `position` is tested for equality or inequality with zero | Guard the empty slice and compare one byte. |
| `prefix-test` | A byte `find` result is compared with zero. | Compare one prefix after checking the length. |
| `repeat-trim` | Inner trim already covered the outer boundary on a byte parameter | Keep the inner call. |
| `remove-once` | The only operation after `contains(k)` removes the same integer key using the same read-only probe. | Drop the membership guard. |
| `remove-loop` | Membership controls removal of the same integer key followed by a unit key step. | Break on a failed remove. |
| `resize-zero` | An ordinary scalar buffer resizes to literal zero, without a fill expression. | Replace the general size and growth tests with `clear()`. |
| `guarded-pop` | The same buffer is known to have at least the literal count being removed. | Use `pop_n(k)`, avoiding general resize checks. |
| `counted-pop` | A counted loop discards scalar pops with a proven lower bound or the same length snapshot. | Rewind once, keeping a guard when zero trips are possible. |
| `drain-loop` | A nonempty test guards only a discarded scalar pop from that buffer. | Keep one nonempty test and clear once. |
| `bounded-truncate` | Discarded pops stop at a separate nonnegative limit. | Keep the guard and resize to that limit once. |
| `wide-byte-load` | Separate raw byte reads assemble a little-endian word using disjoint arithmetic lanes. | Use shift and OR to expose a single wide load to direct Wasm. Avoid this after an overlapping byte store. |
| `shift-left` | A forward loop copies an integer sequence to lower indices in the same storage. | Make one guarded, overlap-safe `move_from`. |
| `shift-right` | A descending unit-step loop copies the preceding element to the same array. | Keep the first checked assignment and combine the remaining valid shifts with one overlapping move. |
| `bounded-fill` | A single integer literal is pushed for a fixed number of iterations known to fit. | Use one `resize` with that fill. |
| `bounded-append` | All elements of a separate fixed integer array fit in the destination. | Append the entire input once. |
| `invariant-guard` | A read-only byte predicate guards the only scalar update in a fixed nonempty loop. | Test once, then run all updates on the true path. |
| `invariant-value` | The same query on immutable bytes feeds a fresh scalar in every iteration. | Cache its value in a local block and retain the original arithmetic. |

For example, with `s` and `t` both `const u8[:]`, the second initializer has a JSON `fix` with
`newText` equal to `first == 0`.

```goose
let first = find(s, t);
let prefix = starts_with(s, t);
```

Edits refer to the exact input snapshot. Apply disjoint replacements in descending byte order per
file and recheck. Every proposed set of replacements is type- and lifetime-checked together on the in-memory editor
overlay. This detects a broken replacement or mismatched import, but cannot prove semantic equivalence.
The CLI has no write mode. Use `lint --diff` for a review patch or `--performance-only --advice`
for performance results without unrelated compiler warnings.

### Why the query edits are narrow

1. **Binding and scope.** Each reuse candidate is an inferred immutable declaration in a live block.
   Its arguments resolve to immutable byte parameters in that function. Reuse requires identical
   symbols, or the exact reversed pair for the comparison rule. The pass looks back at most eight
   declarations. It can cross other approved queries and simple immutable scalar bindings such as
   `let seen = index >= 0;`. Writes, shadowing, branches, unrecognized calls and conversions end the
   window. The single-line token check rejects slices, discarded names and comments inside the
   matched declaration. Comments between declarations remain untouched.
2. **Effects and ownership.** The library source must equal the pinned file byte for byte. The checker’s
   mutation summaries and linear-effect lists veto candidates. An empty summary alone cannot prove
   purity. The pass also inspects the actual specialized helper graph and restricts it to the pinned
   byte operations, compiler-generated byte equality, known builtins and the direct Wasm rotate intrinsic.
   The one permitted predicate is the library’s byte-equality capture in `contains`. A reachable worker
   thread, unsafe reference cast, ambiguous instantiation or unsupported call path blocks the edit.
   Only read-only bytes and scalar values participate. Aliasing between read-only inputs is harmless.
   If a compiler-expanded embedded resource contains the bytes of a proposed source edit’s file,
   the linter withholds that edit and its suggestion. A program can print its own source length.
3. **Order and traps.** The first operation remains where it was, including any assertion on empty
   `min` or `max`. On success a repeated read sees the same bytes. No addition, hash step or floating
   point operation is reassociated. There is no intervening write or new allocation. In this group, no operation
   moves across a branch or out of a loop.
4. **Related queries.** `position` returns -1 exactly on a miss. `find` returns zero on an empty
   needle. `rfind` returns the input length for an empty needle, and otherwise its successful result
   is at most `s.len - t.len`. The missing sentinel short circuits the suffix expression, so the sum
   stays in range. The pinned byte comparator returns only -1, 0 or 1. Its negation is representable
   and reverses the order.
5. **Predicates.** For a signed index, `>= 0`, `!= -1` and `> -1` mean a hit. Their complements mean
   a miss. First and last match indices are interchangeable only under these predicates. For example,
   in `"ababa"` the first `"aba"` starts at 0 and the last at 2. A prefix test accepts only the first
   search direction. A single-byte offset-zero test becomes `s.len > 0 && s[0] == q`, or
   `s.len == 0 || s[0] != q` for inequality. Short circuiting protects the empty slice. The direct
   edit requires immutable `const u8[:]` and `u8` parameters and introduces no function lookup.
6. **Direct tests.** The whole initializer of an inferred `let`, the full condition of `if` or
   `while` and an explicit, single-value `return` can use the guarded byte test. For a byte slice
   needle, `find(s, t) == 0` becomes `t.len <= s.len && s[..t.len] == t`. The empty needle matches,
   and an overlong needle never reaches the slice. Inequality uses the short-circuit complement.
   The compiler synthesizes byte equality and no `starts_with` lookup is introduced. These edits
   do not extend to `rfind`. Nested conditions, comments inside the expression and call arguments
   are left alone or get separate advice.

These arguments assume the pinned language and direct Wasm behavior in ordinary single-threaded code.
Externally changing memory, observing resource exhaustion or relying on exact instruction counts is
outside this model. Never apply edits to a stale document.

### Library edits

- `repeat-trim` checks both resolved helper graphs, including `is_space`. On nonempty output
  the inner call has already excluded whitespace at the requested edge. On empty output
  the outer call slices from zero to zero, retaining the very same empty view. Only a bare
  same-line call with a named parameter and no interior comments gets an edit.
- `remove-once` checks that both specializations share one read-only `dict_probe` body,
  including the integer hash and tag helpers. On a miss `remove` returns before the first
  store. On a hit the same deletion still runs, including its backward shifts. The only
  branch statement must discard the result or bind an unobserved scalar. A multiline
  block or an `else` arm keeps its braces. Additional work or a compound condition rules
  out the edit. Taking out a membership guard before `insert` would need a different proof,
  since that operation checks room and may grow the table before testing the key.
- `remove-loop` requires a local integer key and exactly two statements. The pinned read-only
  probe is shared. On a hit, the same removal still precedes the original increment or decrement.
  On the terminating miss, `remove` returns false without modifying the table or evaluating the
  step. The new `loop` preserves the line boundaries, including the line of a possible overflow.

### Buffer edits

The direct Wasm `cg_array_builtin` lowering stores the length and rewinds the region cursor.
For an ordinary well-formed growable array the cursor is the base plus the length times the
element width. A shrink by `k` moves it back by exactly `k` elements. Clearing sets it to the base.
There is no capacity change or element destructor in the permitted scalar layout. Both spellings
resolve to array member builtins, which have priority over same-named functions in goosew.

- `resize-zero` accepts the literal with no fill. Even a discarded fill expression could have effects.
- `guarded-pop` needs a fresh proof from the first statement of a true branch, a preceding early
  return on the opposite condition or an immediately preceding push of an ordinary scalar.
  A completed read of `a[j]` proves at least `j+1` elements for a nonnegative literal index.
  A completed read of `a[a.len-k]` proves at least `k`. The read stays in place, including its
  bounds trap. This fact can also come from the final comparison in a guard, or an indexed
  value pushed into an independently owned sibling buffer. A checked store at the same
  index proves the same bound when the value is a plain scalar. A single scalar store
  to a distinct owner with a side-effect-free index and value also preserves the prior
  read's bound. The store, including any index failure, stays in place.
  A successful indexed read may cross one read-only branch test, or a single checked
  left shift that cannot change length. This includes a tested first element followed
  by a shift and one removal. No fact crosses an opaque call, an arbitrary loop or a back edge.
  Only the last operand of a conjunction can establish
  a fresh bound. When the bound is unknown, the resize and pop traps may differ.
- `drain-loop` changes `while` to `if` and `pop` to `clear`. It keeps the initial guard so an empty array
  receives no write. Even a multiline replacement preserves every comment and line break.
- `counted-pop` checks the same lower bound for a literal count of two or more.
  `for i in 4 { a.pop(); }` becomes `a.pop_n(4);` only where four elements are available.
  For `for i in k..a.len`, a nonnegative literal `k` and the single length snapshot give
  exactly `max(0, original_len - k)` removals. The edit is `if a.len > k { a.resize(k); }`.
  With a zero start or a count of `a.len` it uses a guarded clear. There is no newly evaluated
  expression on the zero-trip path. Inclusive ranges, mismatched owners, extra statements and
  unproven counts get no edit. An underflow can expose partial removals and a different trap.

These checks require the same checked receiver path. Indexed receivers, explicit length encodings,
owning or linear elements and ambiguous specializations are excluded. Buffer builtins work in
programs without an import of `std`. The same thread, unsafe-cast and embedded-source vetoes apply.

### Bulk edits with a space proof

Both bulk edits require a local mutable buffer, a single push, exactly matching ordinary integer
elements and a fixed count of at least eight. The count threshold keeps very small cases out.
The checked iteration source is either an integer literal or a separate fixed array parameter
passed by value. No discarded call, cast, reference binding, effectful fill or loop exit qualifies.
The same thread, unsafe-cast and embedded-source restrictions apply. The replacement keeps
the line breaks inside the braces so later `src_line()` observations still agree. Comments
or line breaks inside code that the edit would discard prevent a fix.

- A fresh empty limited array or a just-cleared one proves space through its static capacity.
  For `var a: u8[..16] = []; for i in 16 { a.push(7); }` the edit is `a.resize(16, 7);`.
- For a growable array, a successful `a.pop_n(k)` immediately before the loop proves that
  `a.len + n` for `n <= k` fits the old length and byte extent. The original pop and its
  potential trap stay in place. The pinned lowering rewinds the region without shrinking
  its allocation. A fill uses `a.resize(a.len + n, value)`. Appending a separate fixed
  input uses `a.append(input)`. Both publish the final length once, with no possible growth
  of the allocation or intervening observation of the partial result.
- `clear()` on a growable array proves no minimum capacity. An intervening call, a different
  owner, unknown input length or insufficient space also blocks the edit. Avoid assuming
  that an early allocation failure and failure on a later push would be interchangeable.

### Invariant queries in nonempty loops

With `s: const u8[:]` and `q: u8`, the linter can swap the following two headers. The
first call always runs. Its result cannot change between iterations.

```goose
var total = 0;
for i in 16 {
    if contains(s, q) {
        total += i;
    }
}
```

```goose
var total = 0;
if contains(s, q) {
    for i in 16 {
        total += i;
    }
}
```

Both rules require a literal trip count from 8 to 2,147,483,647, an ordinary by-value counter
and a fresh integer accumulator immediately before the loop. The predicate or scalar query
must pass the same library identity, effect and immutable-parameter checks as the reuse rules.
The only write updates that local. Its address cannot escape between declaration and update.
The first query precedes the first update on every execution, and the inputs cannot change.
Moving the first execution therefore skips neither a zero-trip guard nor an intervening effect.
Empty-input assertions in `min` and `max` are excluded. No update is combined, reordered,
or replaced by multiplication. In particular, wrapping behavior is retained.

For `total += find(s, t) + i;` the replacement binds `let cached_query = find(s, t);`
once in a block surrounding the loop. Only the query is substituted. Any use of that name
in the replaced tokens blocks this edit. The block keeps the new binding out of later code.
Edits preserve line boundaries so patches may retain compact statements. Use `fmt` separately
to reflow them. Unknown trip counts and other unsupported layouts can still receive advice.

### Truncation to a checked limit

`while a.len > cursor { a.pop(); }` becomes `if a.len > cursor { a.resize(cursor); }` only
for ordinary growable scalar storage and a stable, nonnegative i64 limit. With the guard true
the requested length is strictly smaller, so no fill, allocation or new failure can occur.
The empty path stays untouched. This removes a loop, with a tradeoff on very short tails.
In the one-element `tails.goose` case the general resize adds a branch and a multiplication.

Evidence can come from a positive literal, an immutable saved size, a fresh branch test or
a locally tracked cursor. For the last case the compiler establishes a nonnegative literal or
length. A bounded walk checks all intervening statements in the same list. Within nested
branches and loops, `cursor < limit` with a signed i64 limit proves room for one unit
increment even at the upper extreme. That permission is consumed by a write and discarded
at a join. An unguarded increment, second increment, non-strict comparison, opaque call,
alias, negative seed or exhausted analysis budget blocks the edit. The original scan stays
in place with its reads and traps. A possibly negative limit could make the old loop pop an
empty buffer, so it remains ineligible.

### Overlap-safe left shifts

`for i in 1..a.len { a[i - 1] = a[i]; }` becomes
`if a.len > 1 { a[..a.len - 1].move_from(a[1..]); }`. Both versions keep the length
and final element unchanged. The guard avoids constructing slices on short inputs.

For an original forward range from `s` to the length and displacement `d`, require
`1 <= d <= s` and equal plain integer storage at the same checked receiver path. Earlier
writes are strictly below every later read. The destination starts at `s - d` and ends at
`a.len - d`. Both views have `a.len - s` elements. The other accepted form counts to
`a.len - d` and reads `a[i + d]`. A nonpositive signed bound gives zero iterations.
The displacement is a positive integer literal up to 2,147,483,647. The pinned array member
builtin takes priority over user functions and lowers to overlap-safe `memory.copy`. The
compiler's `cg_bulk_loop` requires direct counter indices and misses these displaced indices.

For `for i in at + 1..s.len { s[i - 1] = s[i]; }` with a by-value i64 parameter,
the offset can be negative or the addition can overflow. The edit keeps that addition in
the first test and repeats it only on success with the same immutable operands.

```goose
if at + 1 < s.len {
    let i = at + 1;
    s[i - 1] = s[i];
    s[i..s.len - 1].move_from(s[i + 1..]);
}
```

The first checked assignment stays on its original line. If it succeeds, both indices are
in bounds, so `1 <= i < s.len`. The next index is representable and the two remaining
views have the same length, possibly zero. A short suffix can cost more. The actual CLI
edit keeps line breaks in place. Run `fmt` separately for the layout above.

Only successful transfers can benefit. A limited array has a static capacity, even
when passed by reference. With displacement `d`, a successful source index must be
at least `d`. A later literal start tightens this lower bound. If capacity minus
the lower bound is below two, no repeated copy is possible. For byte elements,
skip this suggestion when even a full array permits fewer than 16 transfers.
This is a reporting policy. It never justifies removing the bounds checks.

In a Linux x86-64 Wasm-AOT sweep over full limited byte arrays, moves of one to
four positions usually cost more. The crossover varied with loop form and build
profile. At eight positions the counted form could win while a range with the
same copies lost. The first sweep favored all three forms at 16, 20, 24, 32 and
64 positions in both profiles. Other targets can differ. The length of a growable
array, a slice or a partially full limited array can still make a proposed move
too short to pay off.

The opposite loop `a[i] = a[i - 1]` propagates earlier writes. Different receivers may
alias and a mismatched shift can trap. Neither case gets a replacement.

### Overlap-safe right shifts

For a descending copy like this one, a later read is always below the last write.

```goose
while i > start {
    a[i] = a[i - 1];
    i -= 1;
}
```

For a saved length or a nonnegative literal the checked replacement is equivalent to

```goose
if i > start {
    a[i] = a[i - 1];
    a[start + 1..i].move_from(a[start..i - 1]);
    i = start;
}
```

- Keep the first assignment, on its original line. A bad upper index still fails before any
  new operation. After success, `1 <= i < a.len`. For `0 <= start < i`, both views have
  `i - start - 1` elements. They may be empty. Neither endpoint overflows. The old loop
  writes exactly those destinations and ends with `i == start`.
- If the lower bound is a signed scalar with unknown sign, retain `while` and test
  `start >= 0` **after** the checked assignment. A negative bound still takes the original
  unit decrement, including every successful write before an eventual bounds failure.
  There is no new evaluation on a zero-trip path.
- Require distinct, direct i64 values, a mutable local counter, one stable owner or fixed
  array and the exact two statements above. The only elements admitted are plain integers
  and packed records of integer and boolean fields whose checked offsets cover every byte.
  References, padding, conditional scans, overloaded operations and extra updates prevent
  a rewrite. A descending loop that propagates earlier writes also fails the test.
- Suppress known negative limits, impossible fixed-array starts and shifts known to
  move at most one element. For byte-sized slots, also skip shifts bounded above by
  eleven elements. Skip records larger than 32 bytes. These reporting limits reflect
  the paired array and record trials below. They cannot predict a break-even
  point on another target. Use the fixed extent, checker’s constant evaluator
  and immediately preceding initializers only to suppress reports. The replacement
  does not depend on these estimates.

The direct Wasm builtin uses overlapping `memory.copy`. For records, this can combine many
small copies of exactly the same total byte count. The slice checks can cost more on short
shifts. The actual edit preserves line breaks. Run `fmt` separately for the layout above.

In a Linux x86-64 Wasm-AOT sweep, shifts of five through eight bytes lost time with
both fixed and growable storage. At nine through eleven bytes the results varied.
Twelve was the first tested length that consistently favored a move across the two
storage kinds, literal and signed lower limits and both build profiles. For records
with i64 fields, shifts of 48-byte records could lose even on long runs at `-O2`.
The checker can see a record's size. It often cannot bound the number of transfers.
In particular, a signed runtime limit can leave just the first checked assignment
and a zero-length move. Check the actual distribution before taking an edit.

### Little-endian byte assembly

With a guard that proves `b.len >= 2`, `b[0] + (b[1] as i64) * 256` becomes
`b[0] | ((b[1] as i64) << 8)`. The original expression reads two bytes separately.
The direct Wasm backend's `cg_try_wide_load` recognizes the second expression as a
little-endian load in ordinary memory. Other backends and memory modes can differ.

- The expression must assemble exactly two, four or eight bytes from the same raw,
  named sequence, in order from index zero. Each byte occupies exactly one distinct
  lane. Addition and XOR of those terms agree with OR. No product, shift or sum can
  exceed the checked arithmetic width, including its sign bit on signed types.
- A fixed array extent or an immediately dominating length check must prove every
  index valid. A guard may reject short inputs with an early exit. A later operand
  can invalidate that fact, so only simple read-only length tests may follow it.
  The guard stays intact. A failing wide load might otherwise change the trap location.
- Only a complete initializer, simple assignment or explicit return qualifies.
  A partial expression, an intervening call, a different base, an interior comment,
  dynamic offsets, reversed lanes and code already joined with OR are left alone.
- After a narrow store, a wide load that includes the stored byte can be slower
  than separate reads. Withhold the finding for a recognized adjacent byte assignment
  to any lane, including at a live direct call to a one-argument reader. Match the
  checked buffer and either constant positions or the same index plus literal
  offsets. A single such caller is enough to withhold the edit everywhere in this
  entry. This filter cannot track all aliases, indirect calls or store histories.
  Measure the actual callers, especially when collecting bytes into a mutable buffer.

## Opt-in suggestions

### Work repeated inside loops

| Rule | Evidence and alternative to measure |
| --- | --- |
| `loop-scan` | An unchanged byte search or comparison feeds a fresh scalar update. Cache at first use. |
| `loop-hash` | An unchanged byte hash feeds a fresh scalar update. Cache the hash, keeping all updates. |
| `loop-reduction` | The same full byte reduction feeds each update. Retain the first iteration’s possible trap. |
| `loop-query-guard` | A byte query is compared to the same scalar every time. Cache the predicate only after the loop is entered. |
| `loop-membership` | An unchanged byte search guards a scalar update. Cache the boolean on the first iteration. |
| `loop-boundary` | An unchanged prefix or suffix test guards a scalar update. Cache the test on the first iteration. |
| `front-insertion` | `insert_at` at zero can move the suffix each time. Consider a reversed batch. |
| `front-removal` | `remove_at` at zero shifts remaining elements. Consider a head cursor or queue. |
| `pop-loop` | A counted loop discards one pop each time. Consider `pop_n` for valid counts. |
| `offset-shift` | A suffix shifts down starting at a variable offset. Check bounds and addition overflow before considering `move_from`. |
| `truncate-loop` | A loop tests length and discards individual pops down to a separate bound. Consider a guarded `pop_n` after validating the threshold. |

The query rules accept a count, a half-open range with a parameter end, or by-value iteration over
a constant byte slice. The only write must be a narrowly recognized update to a fresh scalar. A search result
may pass through one local or combine with the counter. Preserve zero-trip behavior and arithmetic order.
The mutation rules require review of all intermediate states and failure points.

### Buffer growth and movement

| Rule | Evidence and alternative to measure |
| --- | --- |
| `push-loop` | One unchanged scalar is pushed per source element. Consider `append`. |
| `indexed-append` | Consecutive source indices feed pushes. Consider one slice append. |
| `offset-append` | Each push reads a fixed base plus the loop counter. Check offset arithmetic and empty ranges before slicing. |
| `indexed-conversion` | A counter reads consecutive elements, widens or wraps each integer, and grows the output on every push. Check the range, partial writes and initialization cost before pre-sizing. |
| `convert-push` | An unsigned conversion also updates length per element. Benchmark pre-sizing and converting into slots against extra initialization. |
| `fill-loop` | One invariant scalar is pushed for each integer iteration. Check whether one resize with fill is legal. A live slice can prevent it. |
| `multiple-fills` | Two independent buffers receive invariant values in one loop. Check separate bulk resizes. |
| `bulk-push` | The actual `push_n` specialization loops over builtin push. Consider a checked final length and resize. |
| `byte-pushes` | Adjacent byte pushes publish length separately. Includes wrapping casts of immutable integers, literal shifts and masks. Consider a fixed append of two to eight bytes. |
| `literal-byte-loop` | A loop pushes a short fixed list of literal bytes. Consider a fixed byte append. |
| `packed-bytes` | Fixed shifts extract two to eight bytes from one scalar, including descending shifts in big-endian writers. Preserve shift order and conversions in a fixed append. |
| `literal-appends` | Adjacent literal appends grow one destination separately. Consider combining literals. |
| `contiguous-appends` | Adjacent slices touch at the same checked endpoint. Consider a single append. |
| `resize-tail` | A length minus a positive constant uses general resize code. Consider `pop_n`. |
| `resize-push` | General resize and fill are used to add one scalar. Consider `push`. |
| `resize-tail-copy` | A saved length and the same increment identify an entire newly filled tail overwritten by `copy_from`. Consider appending only a slice already available before growth. |
| `resize-copy` | An empty buffer grows with fill before every slot is overwritten from a consecutive input. Consider appending that prefix. |
| `resize-fill` | The same full overwrite uses one scalar. Consider supplying it directly as the resize fill. |

The backend’s fixed-byte append path is specific to `-O2`. Packing can be slower at `-O0`.
Check overlaps, source stability, existing length, integer overflow, available space, borrow
lifetimes and partial writes. Two different reference parameters can alias. Syntactic inequality
of their names gives no disjointness guarantee.

### Materialized collections

The pass recognizes direct consumers and selected sole uses of an inferred immutable local in the
next statement. A second observation of that local blocks forwarding, including in an arm skipped by
the control-flow walk. For streaming suggestions it rejects loop bodies with arbitrary calls,
early exits or writes to elements. A predicate must be a checked integer comparison without captures.
Map also admits a direct integer read or a bit operation with a literal. Preserve any required
snapshot, result lifetimes, empty-input traps, order of input evaluation and allocation failures.

| Rule | Evidence and alternative to measure |
| --- | --- |
| `copy-length` | A scalar buffer is copied to read length. Use the original length. |
| `copy-slice-length` | A complete copy backs a view used only for length. Slice the original with the same checks. |
| `copy-index` | A buffer is copied for one read. Keep the original bounds check. |
| `copy-iteration` | A complete copy precedes a simple scan. Iterate the original where a snapshot is unnecessary. |
| `copy-search` | A copy supplies a scalar element search. Search the original. |
| `copy-reduction` | A copy supplies `sum`. Sum the original. |
| `append-copy` | An append copies an already copied array. Check overlap before using the source. |
| `print-copy` | An array copy precedes the print snapshot. Check rendering the original. |
| `concat-length` | Two appends construct a buffer just for length. Consider checked length addition. |
| `concat-index` | Two sequences are copied for one element. Choose the correct input and adjust the index safely. |
| `concat-iteration` | A joined temporary precedes a scan. Consider consecutive loops, preserving index meaning. |
| `concat-search` | A temporary precedes an element search. Search in order and adjust successful offsets. |
| `concat-reduction` | Joined inputs are summed. Preserve type, order, overflow and rounding in a single accumulator. |
| `nested-concat` | A join result is copied into another join. Consider one output builder. |
| `append-concat` | A joined buffer is copied again during append. Check two direct appends. |
| `print-concat` | Both byte sequences are copied before the print snapshot. Check separate arguments. |
| `append-str` | A scalar is rendered to a separate buffer before append. Consider `format` into the destination. |
| `print-str` | Scalar formatting builds an intermediate buffer. Compare the output of printing the scalar. |
| `nested-format` | An inner scalar rendering is copied by the outer formatter. Pass the scalar directly where equivalent. |
| `map-length` | Mapping produces one scalar per input just for length. Use the input length. |
| `map-index` | Mapping precedes a single scalar read. Transform only the selected element. |
| `map-iteration` | Mapping builds an array before iteration. Transform during the scan. |
| `map-reduction` | Mapping builds all values before summing. Transform during accumulation. |
| `map-search` | Mapping precedes a scalar search. Consider `find_index` or `any` on the transformed comparison. |
| `append-map` | Map builds a separate array before append. Consider direct transformed pushes. |
| `filter-count` | All matches are collected to read length. Consider `count`. |
| `filter-existence` | A filtered length is tested against zero. Consider `any` with matching polarity. |
| `filter-all` | A filtered length is compared with the source length. Consider `all` with matching polarity. |
| `filter-first` | All matches are collected to select the first. Preserve the missing-element trap. |
| `filter-iteration` | A filtered array precedes iteration. Consider a conditional inside the loop. |
| `filter-reduction` | A filtered array precedes `sum`. Accumulate matching elements in order. |
| `append-filter` | Filtered scalars are copied again by append. Consider conditional pushes. |
| `count-existence` | Counting visits the full input for a zero test. Consider `any`. |
| `count-all` | Counting visits the full input to compare with its length. Consider `all`. |

### Bytes and views

| Rule | Evidence and alternative to measure |
| --- | --- |
| `prefix-search` | A forward subsequence search is compared with zero. Consider `starts_with`, preserving empty needles. |
| `first-byte-search` | A byte position is compared with zero. Check for nonempty input and compare element zero. |
| `split-first` | All fields are stored to read the first. Consider the first result of `split_once`. |
| `split-count` | All fields are stored to count them. Consider `each_split`, retaining empty fields. |
| `split-iteration` | A complete array of field views precedes iteration. Consider `each_split`. |
| `split-existence` | A single-byte split is tested against one field. Test separator membership with matching polarity. |
| `word-first` | All words are collected to read the first. Find its boundaries, preserving a possible trap. |
| `word-count` | All word views are stored to count them. Consider `each_word`. |
| `word-iteration` | A complete array of word views precedes iteration. Consider `each_word`. |
| `word-existence` | A word count is compared with zero. Search for a byte outside `is_space`. |

### Repeated passes and ordering

| Rule | Evidence and alternative to measure |
| --- | --- |
| `repeat-sort` | An identical default integer sort repeats its short-input or run-detection pass. Consider one sort. |
| `double-reverse` | Two adjacent integer reversals swap back the same values. Consider removing the pair. |
| `repeat-case` | Identical ASCII case conversions repeat the byte scan. Consider one pass. |
| `overwritten-fill` | A second full fill immediately overwrites the first. Verify that neither wiping nor the first write is required. |
| `repeat-dedup` | The same integer array is compacted twice. Consider a single pass. |
| `repeat-heap` | The same default integer heap is constructed twice. Consider one construction. |
| `sort-extremum` | A fresh copy is sorted solely to read the first or last integer. Consider `min` or `max`. |
| `heap-extremum` | A fresh copy is heapified solely to read its root. Consider `min`. |

The ordering rules exclude floats and custom comparators. A heap’s last element need not be its
maximum. Changing an empty index read into an assertion can change the failure even if both trap.
Review any write observable through another view.

### Dictionaries

| Rule | Evidence and alternative to measure |
| --- | --- |
| `dictionary-seen` | An early exit on membership is followed by insertion of a literal marker. Consider testing whether `insert` returned true only if replacing a hit and growth on hits are acceptable. |
| `dictionary-helper` | A resolved helper starts with `get` on the same parameters just tested by `contains`. Both reach the same read-only probe definition. Consider passing the result through. |
| `dictionary-accumulate` | A lookup conditionally adds to a scalar before insertion of the total under the same key. Consider `update` after checking the scalar’s later uses, arithmetic and growth order. |
| `dictionary-reserve` | A fresh literal dictionary receives the consecutive loop indices. At least six distinct keys trigger growth beyond eight slots. Consider `reserve`. |
| `dictionary-get` | `contains` and `get` call the same probe for the same integer key. Test the optional result once. |
| `dictionary-remove` | A hit leads to a second identical probe. Consider using the removal result. |
| `dictionary-insert-missing` | A miss is followed by a slot search. Consider `get_or_insert`. |
| `dictionary-upsert` | A membership test precedes the same specialized slot lookup on either branch. The callback overwrites the value with the integer inserted on a miss. Consider one `insert`. |
| `dictionary-replace` | A hit is followed by a room check and slot search. Consider assignment through `get`. |

These rules require the pinned dictionary and standard library. The true branch may rely on a
final membership test in an `&&` chain. The two-branch check requires the membership test alone,
one call per branch and a single checked assignment to the callback parameter. Reservation requires a literal count
between 6 and 16,777,216, one index-keyed insertion per iteration and a simple scalar value.
Review eager evaluation, growth on hits, memory use, iteration order and lifetimes of returned references.

## Limits and reproduction

Analysis targets [goosew v2026.6-35](https://github.com/mewhhaha/goose-to-wasm/tree/0a33156fd9f79d8ec3b248f3ae6e276e31383971/selfhost)
with the direct Wasm backend and wtime-aot v0.18.59. Review the
[checked IR](https://github.com/mewhhaha/goose-to-wasm/blob/0a33156fd9f79d8ec3b248f3ae6e276e31383971/selfhost/IR.md),
[optimizer](https://github.com/mewhhaha/goose-to-wasm/blob/0a33156fd9f79d8ec3b248f3ae6e276e31383971/selfhost/optimizer.goose)
and [lowering](https://github.com/mewhhaha/goose-to-wasm/blob/0a33156fd9f79d8ec3b248f3ae6e276e31383971/selfhost/codegen.goose)
when updating the toolchain. The linter inspects a checked program. It does not compile each application
to inspect its final machine code. A diagnostic describes work when reached under these contracts.
For example, the loop checks skip ordinary indexed assignments that `cg_bulk_loop` can turn into
`memory.copy` or `memory.fill`. They also skip length reads and bounds checks alone.

The walk starts at the entry, exports and thread roots, follows checked direct calls, and uses the
compiler's constant evaluator on a restricted set of closed scalar expressions. It skips recognized
dead branches, short-circuited operands and empty loops. For a check-only program without an entry it
uses the checker's reachable declarations. It cannot prove arbitrary reachability, alias disjointness
or purity. It can miss indirect calls, closures, dispatch, generic specializations, other library
versions, complicated control flow and user-defined equivalents. These are deliberate limits.

The walk tracks true, false and unknown through built-in boolean negation,
short circuits and boolean equality. It inspects at most 64 logical nodes per
query. For example, on `a: u8[..1]&`, `!(a.len <= 1)` is false. In
`(ask() && a.len > 1) && retry()` the first call still runs, but the second
cannot. The analysis never assumes two calls have the same result. It keeps
both paths when the outcome remains unknown.

For a checked array length, a fixed array has one exact length. A limited array
can have any length from zero through its capacity. Capacity cannot establish a
positive lower bound. A slice or growable array supplies only the ordinary
nonnegative i64 range. For a single addition or subtraction with a constant,
the walk checks the entire range for overflow before using the offset. It tests
subtraction without negating the constant, which could be the minimum signed
integer. The bounds exclude impossible comparisons,
empty ranges and claims of repeated work where at most one visit is possible.
For adjacent reads of the same stable place it can cancel the common length,
so `a.len - 1..a.len` permits a single visit. It never identifies two different
buffers merely because their types match. Evaluating a condition or loop limit
can still do work, even if the body is unreachable.

The unsafe reference veto is program-wide. In this compiler even printing an i64 slice
can enable it through a generated renderer, suppressing otherwise eligible edits.
Unexpected or unverified library contents disable the corresponding library-specific checks.

On Linux x86-64, run from the repository root.

```sh
GOOSEW_DAEMON=0 GOOSE_TEST_PERFORMANCE=1 GOOSE_OPT=-O2 ./build.sh
python3 -B tests/test_lint.py
python3 -B tests/test_performance.py
python3 -B tests/performance/measure_lint.py --rounds 9 tests/performance/costs.goose
# With goosew and wtime-aot on PATH, or set GOOSEW and WTIME_AOT
python3 -B tests/performance/measure.py
# Optional, with WABT 1.0.39 on PATH or WASM2WAT and WAT2WASM set
python3 -B tests/performance/measure_work.py first-byte-test reuse-search-hit
python3 -B tests/performance/measure_work.py >build/work.jsonl
```

Repeat the build and tests with `GOOSE_OPT=-O0`. The extra build step applies every emitted edit
form separately and in combination and rechecks the result. It compiles and runs the edit tests
and each manual alternative in [differential.py](tests/performance/differential.py) at both optimization
levels. Set `WASM2WAT` to a compatible executable to also record structural evidence. The examples
compare finite inputs. Passing them cannot prove a manual rewrite safe for other callers.
The timing scripts report matched process timings, including startup. The example runner
covers every default warning and selected manual alternatives. For one rule, run
`python3 -B tests/performance/measure.py shift-right`. This includes long byte shifts,
one-to-four-byte shifts and packed records. Use `shift-right/short` to isolate the small input.
The tests require exact CLI replacements for warning cases and a clean result on every
alternative. For forward shifts, run
`python3 -B tests/performance/measure.py shift-left --known-bytes 8`.
Repeat at 16 to test the other side of the capacity filter. Each byte count runs
a range, a counted loop and a variable offset on the same full limited array.

For descending shifts, probe a known byte count with
`python3 -B tests/performance/measure.py shift-right --known-bytes 8`.
Repeat at 12 to cross the reporting threshold. Both storage kinds and both lower
limits use identical inputs within each pair. To vary a record's number of i64
fields use `python3 -B tests/performance/measure.py shift-right --record-words 6`.
Repeat at 3 for a narrower record. Excluded cases measure a manual change and
require a clean lint result on both versions.

For the excluded store-before-read order, use
`python3 -B tests/performance/measure.py wide-byte-load --store-control`. This control
compares a manual change with the original on the same input. Both must be lint-clean.
Wall-clock times are never test thresholds.

`measure_lint.py` accepts
`--baseline path/to/previous/bin/goose-tools`. Use the same input paths for both versions.

`measure_work.py` compares the original and changed programs on the same fixtures, then adds
counters to the already optimized Wasm. It checks that instrumentation preserves the original
output and snapshots the counters before reporting. Each JSON line records a sample, rule,
profile and both sets of counts. For automatic edits the script checks the corresponding work on these inputs.
Search edits must reduce executed byte loads. Each byte-assembly example must trade exactly two, four
or eight byte loads for a wider load. Dictionary edits must reduce hash multiplies,
shrinks and bulk operations must reduce branches, and draining must reduce loop entries.
Bulk append also has to replace iteration with additional bulk-copy bytes. For manual alternatives it requires a decrease in at least one tracked
operation. Read the increases too. For example, growth checks may fall while initialization
stores rise. Use the uninstrumented timing script for wall time.
