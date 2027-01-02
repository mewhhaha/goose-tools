# Performance checks for Goose

`goose-tools lint` checks an entry file and its imports with Goose’s own front end. It reads files
without executing the program, fetching packages or changing source. These checks are CLI-only.

```sh
./build.sh
bin/goose-tools lint --list-rules
bin/goose-tools lint --explain invariant-guard
bin/goose-tools lint --json tests/performance/relations.goose    # four warnings, exit 1
bin/goose-tools lint --explain-skipped tests/performance/shrink.goose
bin/goose-tools lint --advice tests/performance/encoding.goose   # suggestions, exit 0
bin/goose-tools lint --advice tests/performance/controls.goose   # clean, exit 0
```

The [CLI reference](README.md#linter) describes compiler diagnostics, exit codes and UTF-8 byte ranges.
A type or lifetime error suppresses the performance pass. The 30 warnings below affect the exit
status. The 104 suggestions require `--advice`, carry severity `advice`, never include a fix and do
not affect the exit status. Each message identifies the work visible at the site, if it executes.
Profile a representative input before adopting an alternative.

Every performance finding has an `evidence` object. Its `range` points to a supporting token in the
same file. The `fact` explains its role. For example, a second sort points back to the first sort.
A saved copy used only for its length points forward to `len`. The two ranges can overlap, as
when an adjacent `resize(0)` explains the replacement. If the checker cannot tie the evidence
to that source, the linter withholds the finding and edit. Compiler messages are independent.

Simple paths can supply `receiver` and `input`. For example, on
`for i in 1440000 { pixels.push(255); }` the loop supplies `iterations: 1440000` and
`elementBytes: 1`. A variable trip count stays absent. These are counts if the loop completes.
When space is proven, `spaceFor` is a lower bound in elements on the room available before the loop.
Adjacent calls can show `operations` and the end of the run. For byte pushes and literal
appends, `appendedBytes` counts the payload if the run completes. `chunkBytesMin` and
`chunkBytesMax` bound each operation in bytes. For example, appending `"é"` then `"\n"`
contributes three bytes. Combining these into one literal still copies three bytes.
The counts say nothing about allocation, elapsed time or hotness.

## When lint withholds an edit

Two questions matter. Does the substitution preserve the program? Is the cost it avoids
large enough to justify suggesting it? Fewer source operations can mean more elapsed time.
A new dependency, an early return, a slice check or a partial store can reverse the result.
The conditions in this guide are specific to the [pinned toolchain](#limits-and-reproduction).
The linter never executes or profiles the user's program.

Use `--explain-skipped` to inspect matched candidates that failed a cost or ownership check.
They have `severity: advice`, `evidence.skipped`, no replacement and no exit penalty. Add
`--advice` for the optional rules. A failed safety match can be silent in both modes.
`--no-fixes` does the same screening before it skips the edit trial.

- `minimum`, `metric` and `threshold` give the lower bound and the reporting cutoff in the
  same units. Growth loops can also report `maximum` when the known upper bound differs.
  A search or a trim can instead have a `ceiling`. In that case the upper bound must fit under
  that ceiling on every path. An unknown or larger upper bound blocks the edit.
  A missing minimum is unknown. A capacity gives only an upper bound on length.
- For dictionary deletion, `setupInsertionsMax` bounds calls to `insert` in the
  setup that establishes the hits. It counts replacements too. It does not give the
  size of the table or the number of new keys.
- `checkedPaths` counts successful paths through direct calls or storage checks. An edit
  requiring multiple checks can inspect the same call more than once.
- `ownership` describes the relation established at that site. `disjointStores` counts
  intervening byte assignments outside the queried ranges. `storeCalls` counts the
  checked helper calls responsible for some or all of these stores. For a single
  intervening write to the hash input's storage, and for resolved conflicts, `readBytes`
  and `storeBounds` show the half-open read interval and the interval containing
  possible writes in that storage. When those intervals overlap but the actual
  offsets cannot, `storeStride` gives the step. Possible positions are
  `storeBounds.start + storeStride * k` within the bounds. When `storeMask`
  is present, only values with `(k & storeMask) == k` are possible.
  For two varying terms, `storeTerms` gives each term's `stride`, inclusive
  `maxIndex` and optional `mask`. Start at `storeBounds.start` and add both
  products. A term with a mask can only use indices that are submasks.
  For an inline field,
  count from the outermost field unless the two fields have different bases. In
  that case both bounds are relative to the containing record. A range of possible writes
  does not imply that every offset will be written. `backEdge: true` points to a store
  that can reach the load on a later iteration.
- `blocker` gives a path and source range for a contributing store, loan, call or expensive
  consumer when one can be located. It may be in a different file. Text output gives its
  location on a separate line. SARIF records a related location in UTF-16 coordinates.
- `needleBytesMin` and `needleBytesMax` bound the substring. The pass pairs each needle with
  the haystack at the same call before combining the results across callers.

Try `bin/goose-tools lint --performance-only --explain-skipped tests/performance/runtime_controls.goose`.
The [nine examples](tests/performance/runtime_controls.goose) exit with status 0 and produce
no patch. Each explains a different reason to leave the code alone.

| Reason | Evidence in this example |
| --- | --- |
| **early-hit** | `find` returns immediately at offset zero. |
| **division-chain** | Sharing a three-byte hash gives two remainders a common dependency. |
| **overlapping-store** | A store to byte 28 changes a key spanning bytes 0 through 31. |
| **unused-result** | One invocation prints the result and another discards it. |
| **search-window** | The first reverse search may take 103 candidate starts before the witnessed match. The cost ceiling is two. |
| **repeated-input** | In a loop both inputs to a prefix check can be literals. A first match after one byte still left a slower dependency in measured examples. |
| **trim-window** | The inner trim can remove nine whitespace bytes. The reporting ceiling is four. |
| **page-offset** | An earlier byte write and a disjoint two-byte load start 4096 bytes apart. |
| **repeated-setup** | Every iteration creates a new buffer before resetting it. |

The differential test deliberately forces the stale hash in a scratch copy and requires
different output. It also checks that the other eight manual changes preserve this fixture's
output. A cost veto need not indicate a semantic error.

For example, the second `hash` in [disjoint.goose](tests/performance/disjoint.goose)
can reuse the first result. The reads cover bytes 2 through 26. The two stores are at 1
and 27, including a store through `buf[1..]`. Changing either index to 5 would invalidate
the match. A write through an unrelated parameter is also a barrier because it may alias.
The pass keeps each write and its original bounds check. In
[intervals.goose](tests/performance/intervals.goose), it can also prove where a store
lands over a literal loop range. A single possible hit blocks reuse for the whole loop.

```goose
let x: const u8[:] = buf[2..27];
let tail = buf[1..];
let a = hash(x);
buf[1] = byte;
tail[26] = byte;
let b = hash(x); // can use a
print(a, b, buf);
```

In [packed_fields.goose](tests/performance/packed_fields.goose), both packets have a
field called `bytes`. They use the same declaration. The checker supplies the
offsets along each path. The slice `pair.left.bytes[2..34]` starts four bytes
into `pair`, after two one-byte tags and two payload bytes. A write through
`pair.right.bytes[2..]` leaves that slice intact. The same call on the left
changes byte 4 and blocks reuse. The test deliberately reuses the stale value
in a scratch copy and requires the output to change.

The pass follows up to seven selected fields through ordinary inline records into
a fixed byte array. A reference, a variable layout, a root component pointer
or a missing byte extent cannot supply a nested offset. To prove initial contents
it follows the named fields in the literal, then checks for writes on the way
to each read. A sibling with the same field name cannot supply the bytes.

## Default warnings

`lint --explain RULE` shows the action and a cost check from this table.
In the JSON catalogue, `costGuard` describes a limit or a measured risk
for each editable rule. It is a summary. For the evidence at a particular
site, use `--explain-skipped`. Lint never times or runs the target.

| Rule | Checked evidence | Replacement or action | Cost check |
| --- | --- | --- | --- |
| `duplicate-scan` | Same byte `find`, `rfind` or `position` twice | Reuse the first index, including the missing sentinel. | On repeated paths, `position` needs a stable search past four initial misses. `find` and `rfind` need a nonempty needle that fits. |
| `duplicate-boundary` | Same `starts_with` or `ends_with` twice | Reuse the first boolean. | A repeated test can finish without reading any bytes. Require a fitting, nonempty needle and exclude repeated comparisons of two literals. |
| `duplicate-reduction` | Same byte `sum`, `min` or `max` twice | Reuse the first byte. | Require at least 16 bytes for `min` or `max`. The selection branch made short reductions sensitive to input order. |
| `duplicate-hash` | Same byte-slice `hash` twice | Reuse the first u64. | Require at least 25 bytes across stores, on returned windows or before dependent division. Short hashes can lose when two uses share one result. |
| `duplicate-comparison` | Same lexicographic byte comparison twice | Reuse the first i64. | Both results must have live uses. A divide or remainder can turn sharing into a longer dependency chain. |
| `duplicate-membership` | Same byte `contains` twice | Reuse the first boolean. | Across a write, require four initial nonmatching bytes and prove that the intervening stores miss the input. |
| `reuse-membership` | `position(s,q)` then `contains(s,q)` with four initial nonmatching bytes | Test `index >= 0`. | An immediate hit can be cheaper. Check the first four bytes and every write that could change them. |
| `reuse-prefix` | `find(s,t)` then `starts_with(s,t)` with a bounded first search | Test `first == 0`. | A prefix can fail at byte one while the next candidate compares the whole needle. Require at most one start on repeated paths and two elsewhere. |
| `reuse-suffix` | `rfind(s,t)` then `ends_with(s,t)` with a bounded first search | Test `last >= 0 && last + t.len == s.len`. | Count from the right. A suffix can fail immediately and the reverse scan still has work left. Allow one start on repeated paths and at most two elsewhere. |
| `reverse-comparison` | `compare(s,t)` then `compare(t,s)` | Negate the preceding order. | Negating the order still makes the second use wait for the first. Reject dependent division and unobserved results. |
| `reuse-search-hit` | Both byte searches only need to agree on a hit | Test the earlier index or reuse the earlier boolean. | Check that the needle is nonempty and fits. If the first search must remain, bound its work before sharing the hit. |
| `reuse-byte-test` | Equivalent byte tests with four initial nonmatching bytes | Reuse the boolean with the correct polarity. | Keep both tests if an early byte match is possible or a caller can discard either result. |
| `reuse-prefix-test` | A first-match-at-zero predicate and the same prefix test | Keep the boundary test for adjacent bindings where possible. Reuse the boolean with the correct polarity. | Prefer keeping the boundary test. If the scan must stay first, it must have at most one candidate start. |
| `first-byte-test` | Byte `position` is compared to zero and the first four bytes exclude the needle | Guard the empty slice and compare one byte. | Replacing the scan can lose on an early hit. Prove the first four bytes cannot match on every checked path. |
| `prefix-test` | A byte `find` tests offset zero with a 1–16 byte needle and must try at least five starts. | Guard length and the first byte before comparing the prefix. | A longer needle or an early match can erase the saving. Require at least four excluded starts on every path. |
| `repeat-trim` | An observed view comes from an inner trim covering the same boundary and removing at most four bytes. | Keep the inner call. | The inner trim must remove at most four whitespace bytes. A long first scan has made this change slower. |
| `remove-once` | A known integer key is probed for membership and removed on a hit. | Drop the membership guard. | Require a known hit, no more than two setup insertions and limited surrounding work. A miss can favor the original guard. |
| `remove-loop` | Membership controls at least four integer key removals with a unit step. | Break on a failed remove. | Require at least four hits and one hit per four setup insertions. Check work in the caller and the loop, including arguments. |
| `resize-zero` | A zero resize directly follows a clear or an empty declaration outside repeated setup. | Keep the first statement and remove the redundant reset. | A reset can be a tiny fraction of a loop. Exclude repeated setup and check surrounding work, including in callers. |
| `guarded-pop` | At least four adjacent scalar removals fit the same buffer. | Combine the run into one `pop_n`. | A rarely taken branch can erase the saving. Check that the input length establishes execution of the guarded removals. |
| `counted-pop` | A counted loop discards at least four scalar pops with enough elements available. | Rewind once, retaining the zero-trip behavior. | Require at least four discarded removals. Small runs may not repay the guard and batch setup. |
| `drain-loop` | A nonempty test guards only a discarded scalar pop with at least four elements to drain. | Keep one nonempty test and clear once. | Require at least four elements on entry. A short or unknown drain is left alone. |
| `bounded-truncate` | At least four discarded pops stop at a separate nonnegative limit. | Keep the guard and resize to that limit once. | Use the minimum initial length and the maximum stop index to establish at least four removals. |
| `wide-byte-load` | Separate reads assemble disjoint lanes, with checked write history and uses of the word. | Use shift and OR to expose a single wide load to direct Wasm. | Check preceding writes, including earlier iterations, page offsets and dependent uses. A wider load can stall even after a disjoint store. |
| `shift-left` | A forward loop copies at least 64 integer elements to lower indices in the same storage. | Make one guarded, overlap-safe `move_from`. | Require at least 64 moves. Short copies may not repay slice setup and the extra guard. |
| `shift-right` | A descending unit-step loop shifts at least 32 elements of up to 16 bytes each. | Keep the first checked assignment and combine the remaining valid shifts with one overlapping move. | Require at least 32 moves. Keep the first assignment so its indexing and failures still precede the bulk move. |
| `bounded-fill` | At least 16 pushes of one integer literal or saved value fit in unloaned storage. | Use one `resize` with that fill. | Require at least 16 elements, room for the entire fill and no conflicting live borrow. Small fills can lose to individual pushes. |
| `bounded-append` | A separate fixed array or saved fixed-length slice of at least eight integers fits in the destination. | Append the entire input once. | Require at least eight elements, separate storage and proven capacity. Copying seven words in bulk has taken longer. |
| `invariant-guard` | A read-only byte predicate guards the only scalar update in a fixed nonempty loop. | Test once, then run all updates on the true path. | Require at least eight literal iterations and an observed accumulator. Moving a test out of a loop that never runs can introduce work or a trap. |
| `invariant-value` | The same query on immutable bytes feeds a fresh scalar in every iteration. | Cache its value in a local block and retain the original arithmetic. | Require at least eight literal iterations and a live result. Exclude reductions that can assert on empty input. |

With immutable byte slices `s` and `t` of the same nonzero length, `find` has only one
possible start. If both results have eligible uses, the second initializer can use `first == 0`.

```goose
let first = find(s, t);
let prefix = starts_with(s, t);
print(first, prefix);
```

Edits refer to the exact input snapshot. Apply disjoint replacements in descending byte order per
file and recheck. Every proposed set of replacements is type- and lifetime-checked together on the in-memory editor
overlay. This detects a broken replacement or mismatched import, but cannot prove semantic equivalence.
The CLI has no write mode. Use `lint --diff` for a review patch or `--performance-only --advice`
for performance results without unrelated compiler warnings.

### Why the query edits are narrow

1. **Binding and scope.** Each result is bound by an inferred immutable declaration in a live
   block. Arguments are parameter values or checked immutable views. Compose constant half-open
   intervals back to the same parameter, including a named slice's own `len` endpoint.
   Two separate snapshots of a writable parameter remain distinct. The single-line token
   check rejects discarded names, inline slices and interior comments. The pass looks back
   at most eight statements. Shadowing, branching, arbitrary calls and unknown writes stop it.
   Both results need a live use. Follow scalar copies, single local stores and simple by-value
   parameters. Match each return to the call that supplied the value. When a helper
   returns the result, require a use at every traced live call. One caller printing
   the result cannot rescue another caller discarding it. Follow the selected value
   of a conditional expression. For an `if` statement, follow each simple arm.
   A branch that only assigns an unread local supplies no evidence. Track
   a selected return or a conditional store to its uses, including resolved
   fields, fixed cells and compound updates. Two assignments to the same slot
   can be alternatives when each is the only statement in a sibling arm.
   An unrelated overwrite still blocks the proof. A plain print or assertion
   can witness demand directly. Decline unsupported arms such as opaque calls.
   Apply the same test to standalone prefix and first-byte checks. This is
   a necessary use check. Optimization can still remove a local use.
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
   point operation is reassociated. Intervening byte stores must miss every input on both
   calls. This proof uses only local storage identity and checked offsets. No observation
   about today's callers can make two parameter roots disjoint for this substitution.
   A store index can use one stable induction variable plus a constant. Only a
   literal count or literal half-open range establishes the induction variable's bounds.
   For a repeated byte hash, a checked i64 `i & M` with a literal mask from 0 to
   4095 also proves an interval. Even for a negative input its result is in
   `[0,M]`. Only bits set in the mask can occur in the result.
   The built-in `i % D` for a positive literal uses **Euclidean** remainder, so
   the result is in `[0,D)`, even for the minimum i64. The pinned direct backend
   masks powers of two and adjusts negative remainders for other divisors.
   The library's truncating `rem` does not qualify. Permit a positive literal
   stride times either bounded result. Both factors fit signed 32 bits and the
   product fits i64. Limit the variable contribution to 4095 bytes, guard
   the constant offset and first test the enclosing interval.
   When there is one varying displacement, test whether any allowed multiple
   can reach the read. Divide the inclusive first and last byte offsets by
   the stride, rounding up and down respectively. With a mask, find the
   greatest allowed value at or below the last quotient. If that quotient
   uses a forbidden bit, clear the highest such bit and set every allowed
   bit below it. A result smaller than the first quotient proves separation.
   For example, in [sparse_store.goose](tests/performance/sparse_store.goose),
   `7 + 8 * (i & 9)` can reach bytes 7, 15, 71 and 79. None of those
   are in `[16,48)`. Changing the mask to 11 admits bytes 23 and 31.
   This refinement applies only to intervening byte stores for a repeated
   hash.

   For a row and a lane, test their **sum** against the read interval.
   In [tiled_store.goose](tests/performance/tiled_store.goose), an offset
   `5 + 43 * (row % 3) + (lane & 7)` can reach bytes 5–12, 48–55 or 91–98.
   The hashed bytes are 16–47. Changing 43 to 42 admits byte 47. Two
   terms can each miss the input alone yet hit it together. For example,
   `(row & 72) + (lane & 72)` reaches byte 16 when both indices are 8.

   Enumerate one term, subtracting its displacement from both ends of
   the window before testing the other. Treat the two operands as
   independent even when they read the same variable. This includes
   every possible address and can also include unreachable ones.
   The same check applies when one term selects a subslice and the
   other indexes it in a helper. Require a combined spread of at most
   4095 bytes for this refinement. Charge each step to the existing
   analysis budget. With a third variable term, use only the enclosing
   interval. A possible hit or an exhausted budget prevents reuse.
   Retain each subscript and bounds trap. For example, `3 + 3 * (i % 5)`
   can reach byte 15. With 4 as the base, `i = -1` writes to 16. See
   [strided_store.goose](tests/performance/strided_store.goose).
   In [masked_store.goose](tests/performance/masked_store.goose),
   `left[index & 7]` writes within `[8,16)`, outside the hashed bytes `[16,48)`.
   Adding one to the displacement would admit byte 16 and block reuse. Two different
   formal parameters might name the same bytes even when both indexes are masked.
   A direct helper can contain one to four such assignments to checked mutable
   byte slices. Inspect the complete body and every argument, including unused
   arguments. Accept at most four positional parameters with plain bytes,
   indices or mutable byte slices. Follow each store through the exact argument
   of this call. Stop at the enclosing function’s parameters. For example, in
   [store_calls.goose](tests/performance/store_calls.goose), `stamp(tail, data[37..], v)`
   writes bytes 1 and 38, just outside the read interval `[6, 38)`. Replacing
   the second argument with `other` defeats the proof even if one caller passes
   separate storage. A conflicting store points to the call site. A callback,
   generic instance, default argument, branch or defer in a helper stops the match.
   The call stays in place even if an index might trap.

   For a repeated hash, follow up to four calls including the leaf writer.
   Each wrapper must consist of exactly one call. Check every argument even
   if a later call never uses it. Track actual positions through permutations,
   literal subviews and scalar parameters. `storeCalls` counts all checked frames.
   In [forward_store.goose](tests/performance/forward_store.goose), the three
   calls add 3, 2 and 3 to the base. With `index & 7` the write stays in
   `[8,16)`, just before the read at `[16,48)`. Change 3 to 4 at the first
   call and a write at 16 becomes possible. Reusing the earlier hash when
   `index == -1` then changes the printed value. Other query pairs still
   require a direct writer. No prediction of inlining is needed.
   Distinct descriptor fields alone do not prove separate backing arrays.
   No operation moves across a branch or out of a loop.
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
6. **Adjacent prefix predicates.** For consecutive inferred bindings such as
   `let a = find(s, t) != 0; let b = starts_with(s, t);`, keep the cheaper operation.
   One edit produces `let a = !starts_with(s, t); let b = !a;`. Both helpers have
   already been checked on the same symbols. Keep the actual boundary call from
   the second initializer. The first binding is the only name introduced between
   the two and must not shadow the helper. The separator and second declaration
   remain byte-for-byte, including comments and line endings. There is no separate
   overlapping edit of `find`. This form removes the search even on a long miss.
7. **Direct tests.** The whole initializer of an inferred `let`, the full condition of `if` or
   `while` and an explicit, single-value `return` can use the guarded byte test. For a byte slice
   needle, `find(s, t) == 0` becomes
   `t.len == 0 || (t.len <= s.len && s[0] == t[0] && s[..t.len] == t)`.
   The empty needle matches. The length guard protects both first-byte reads and the slice.
   The first-byte check retains the cheap rejection path of `find`. Inequality uses the
   short-circuit complement.
   The compiler synthesizes byte equality and no `starts_with` lookup is introduced. These edits
   do not extend to `rfind`. Nested conditions, comments inside the expression and call arguments
   are left alone or get separate advice.

The **cost checks** for these proofs are separate.

- For `reuse-membership`, `reuse-byte-test` and the direct byte test, prove at least four
  initial nonmatches in decoded literal bytes, a constant fixed array or a known fill
  of fresh storage. A matching initial byte, an unknown needle or a possible write
  to the prefix can make the original search cheaper. A four-byte fill can prove
  what a search will read. The separate wide-load check still requires a bulk
  initializer to avoid a stall behind individual byte stores.
- Require a nonempty fitting needle for prefix, suffix, prefix predicate and search-hit
  reuse. For a standalone prefix test or observation, require a 1–16 byte needle,
  room for five candidate starts and a mismatch at each of the first four starts.
  For example, `find("aaaaab", "ab")` fails on the second byte at starts 0 through 3.
  Even a very long input starting with `"ab"` can finish at zero. Inspect at most
  19 decoded bytes and protect the required portion of **both** inputs against writes
  through aliases, helper calls and previous iterations. Keep the general expression's
  guards for empty and oversized needles.
- When a forward or reverse search comes first and a **different** query follows,
  require at most two candidate starts in the first search. Making a cheap second
  check depend on a long first search has cost time. For a fitting pattern the
  initial bound is `s.len - t.len + 1`. Two views can give a tighter bound. In
  `scan(v[..64], v[1..9])`, the eight pattern bytes must match at offset 1.
  A forward scan stops by its second candidate. A reverse scan could visit 56.
  The same offsets in two different buffers establish no match. The proof needs
  direct views of one stable binding within a call, forwarded only through
  unchanged const slice parameters. For literals, the checker supplies the
  decoded bytes of short patterns for an exact comparison. Take the largest bound
  over paired callers and flag the limiting call with `search-window`.
  For an index followed by a prefix or suffix test, tighten the ceiling to
  one on each repeated path. Consider a 129-byte buffer starting with
  `b` followed by 128 copies of `a`. Searching for 128 copies of `a`
  visits just two starts. The prefix test can stop at byte one. Reusing
  the index makes the test wait for the full comparison at the second
  start. That dependency has cost time in both directions. Check repetition
  and the search bound on the same path. A separate call outside the loop
  can still visit two starts. A second full search for a hit uses the
  original two-start bound.
  For two prefix predicates, if the edit has to keep `find`, the ceiling falls
  to one. Keeping the scan for a guaranteed hit at the second position has
  also lost time. An adjacent pair that eliminates `find`, equal queries
  and a leading `starts_with` do not require this bound. This
  policy can miss profitable long scans, including searches in both directions
  that fail after checking the whole input.
- For a search followed by a boundary test, also check whether a loop can repeat
  the two operations on literal inputs. Even very short searches in this case
  have taken longer after reuse. The check follows the particular argument path,
  looks for loops in every intervening helper, then checks all live callers
  above it. A repeated call on a different buffer need not block a straight-line
  call on two literals. An unresolved pair can be constant. The same loop walk
  checks where the program creates a buffer for `resize-zero`.
- For two identical `find`, `rfind`, `starts_with` or `ends_with` calls,
  repeat that caller check. In a loop, require a nonempty pattern that
  fits on **each** repeated path. An empty or oversized pattern can finish
  without a byte comparison. For boundary tests also require at least one
  identifiable buffer. Two literal arguments have cost time after reuse even
  with fewer Wasm loads. A matched integer parameter of zero or one can
  rule out repetition within one counted loop. Keep checking outer frames.
  See `repeated-input` and `needle-size` with `--explain-skipped`. The
  CLI reports needle lengths across all checked paths when each one has
  a known fit. A one-off call can prevent that count without vetoing
  reuse elsewhere.
- Follow both results in a pair through their scalar consumers, including a boolean
  selecting a number, direct returns and simple stores. A divide or remainder can
  make two independent queries faster than sharing one result. Withhold the edit on an
  expensive or unresolved dependency. The exception is a byte hash of at least 25 bytes
  on every checked call. It takes the longer `hash_lanes` path. This is a measured
  reporting threshold, not a proof of speed. A positive power-of-two literal that the
  direct backend reduces to a mask or unsigned shift does not count as a divide.
- Across stores, require at least four bytes per slice for supported duplicate
  queries and reversed comparisons. A secondary substring must fit. For byte
  `position` and `contains`, also prove the first four bytes miss the target on
  every path, including any writes that could reach a later iteration. Keeping
  the first result live across a helper can outweigh an immediate hit.
- For `position` across a write, alternating hits and misses also produced
  mixed timings after the fourth byte. Require an exact input extent. Follow
  earlier writes through helpers and loop back edges, including in the caller.
  Protect all bytes through the first hit in the 19-byte initializer prefix.
  If that prefix doesn't establish a hit, protect the entire interval.
  For example, an update to byte 9 can change a search in `[4,68)` even when
  its first four bytes stay unchanged. `variable-scan` identifies that cost
  risk. It is separate from the check for a stale result between the queries.
  Compare `duplicate-scan/late-store` and `duplicate-scan/stable-store` with
  `measure.py`. The latter keeps the same varying write at byte 68.
- Apply the same stability test to two **adjacent** `position` calls when
  a loop can repeat them. Even with fewer Wasm loads and branches, sharing
  an index can cost more on alternating hits and misses. Match each target
  byte with its own slice and follow immutable aliases and forwarded
  arguments. Require a fixed target, a known length and four initial
  misses per repeated path. Even two calls with different fixed targets
  can alternate a long miss with an immediate hit, as in
  `duplicate-scan/two-targets`. A known hit at byte 4 protects bytes 0
  through 4, so a write at byte 5 need not interfere. An unknown target,
  an overlapping back-edge
  store or an unproved extent withholds the edit. Straight-line uses on
  other arguments need no such stability claim. See `duplicate-scan/changing-key`
  and `duplicate-scan/fixed-key` in the timing runner.
- Other queries need more work to justify reuse across stores. The hash must take
  its longer `hash_lanes` path, above 24 bytes. The four-byte limit still
  applies to `sum`. Other pairs across stores get no replacement.
- For a returned byte window, both hashes must read the **same byte interval
  of one immutable result**. Follow the helper's checked return chain, composing
  both endpoints through subviews and explicit scalar arguments. Require a
  finite end and at least 25 bytes. Independently resolve the underlying
  storage for every intervening write. In
  [hash_window.goose](tests/performance/hash_window.goose) the input
  covers `data[6..44]`. Writes to bytes 5 and 44 can stay in place while
  the second hash reuses the first. Byte 6 vetoes reuse, including through
  the shifted view. Two calls producing similar slices cannot establish
  binding identity. No caller samples establish non-aliasing between
  separate parameters.

  For example, in [returned_subview.goose](tests/performance/returned_subview.goose),
  `saved` starts at byte 3 and `mid` starts two bytes into `saved`.
  Both `saved[5..37]` and `mid[3..35]` read bytes 8–39 of `data`.
  Keep the original creation and bounds checks for every view, including
  a declaration between the hashes. Resolve both names all the way to
  storage. A different endpoint, exposed descriptor, opaque return, or
  possible write to byte 8 blocks this edit. A write to byte 40 does not.
- For `min` and `max`, require at least 16 bytes even on adjacent calls. Both
  conditionally update the best value. Changing the first comparison in `min`
  lost time across calls at lengths up to eight bytes. A four-byte `max`
  also showed a regression in one run with no intervening store. The cutoff
  leaves a margin. It cannot predict execution time for another data pattern.

These arguments assume the pinned language and direct Wasm behavior in ordinary single-threaded code.
Externally changing memory, observing resource exhaustion or relying on exact instruction counts is
outside this model. Never apply edits to a stale document.

### Library edits

- `repeat-trim` checks both resolved helper graphs, including `is_space`. On nonempty output
  the inner call has already excluded whitespace at the requested edge. On empty output
  the outer call slices from zero to zero, retaining the very same empty view. Only a bare
  same-line call with a named parameter and no interior comments gets an edit.
  The view or a value derived from it must reach a use. A long scan of whitespace
  can dominate the redundant test. Require at most four whitespace bytes removed
  by the **inner** trim, summed over both ends if it trims both. A short view
  supplies an upper bound directly. On a longer input, look for a byte outside
  ASCII space and codes 9 through 13 near each relevant end. For example, on
  a 64-byte buffer filled with `'x'`, writes to bytes 0 and 63 can leave protected
  stopping bytes at 1 and 62. At most two bytes can come off even if the middle
  changes. Track writes through aliases, helper calls and previous iterations.
  A write to a possible stop forces a search for another protected byte. A proof
  at the right edge requires the exact length. The limit comes from measured
  regressions, including a nine-space input, and is a reporting policy.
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

Misses matter. Removing the guard can cost more on a miss. For a recommendation require
an immediately preceding insertion of the same key or a checked consecutive run with
a known starting key. For `remove-loop`, at least four distinct hits must follow from that
run. The terminating miss and the original update's overflow behavior still matter.

A guaranteed hit alone does not predict the running time. On Linux x86-64, skipping
four lookups after 4096 inserts sometimes took longer than leaving the checks in place.
For a run, require one guaranteed hit for every four insertions, rounded up, in addition
to the four-hit minimum. For a single deletion accept at most two setup insertions.
Use the smallest proven hit count and largest setup across calls. `setup-share`
identifies an edit withheld for this reason. For example, starting at 12 after
inserting keys 0 through 15 meets the threshold. Inserting keys 0 through 511
and starting at 508 does not.

For both rules, check each caller path back to the nearest enclosing iteration.
A second loop, even one in a helper argument or writing another dictionary, can
dominate the saved probe. `competing-work` also covers indexed loads, divisions
without a recognized cheap lowering, and long scalar calculations. Allow up to
five checked scalar nodes per insertion value and twelve more across neighboring
assignments, declarations, scalar arguments and a repeated `while` test. Count each
operand, integer operator and cast once. A direct field or length read counts as one.
Borrowing a named place does not use this budget. A one-off path has no enclosing
iteration to charge. These cutoffs reflect measured workloads. The linter cannot
predict probe-chain length, cache behavior or the cost of the surrounding program.

Run `python3 -B tests/performance/measure.py remove-loop` to compare complete
removal against four hits after a longer setup. Use `remove-once` for direct,
caller-loop and mixed-hit cases. These controls time the withheld changes too.

### Buffer edits

The direct Wasm `cg_array_builtin` lowering stores the length and rewinds the region cursor.
For an ordinary well-formed growable array the cursor is the base plus the length times the
element width. A shrink by `k` moves it back by exactly `k` elements. Clearing sets it to the base.
There is no capacity change or element destructor in the permitted scalar layout. Both spellings
resolve to array member builtins, which have priority over same-named functions in goosew.

- `resize-zero` accepts literal zero with no fill. Even a discarded fill expression could
  have effects. Replacing a resize with a clear had mixed timings even for a known
  empty buffer. Remove the second statement only in `a.clear(); a.resize(0);` or
  `var a: u8[>..] = []; a.resize(0);` and their supported scalar variants.
  The first statement already establishes zero length and the base cursor.
  Require the same checked receiver, simple statements and whitespace alone between
  them. Preserve every line ending, including CRLF. Comments between the two block fusion.
  Resolve the owner through direct calls, then check where the program creates it.
  Withhold the edit if creation itself can repeat in a loop. A helper can still
  reset a preexisting buffer on each iteration.
  Check the innermost iteration containing the reset, including work after it.
  Removing a reset sometimes cost time even with a one-byte append or
  when a different buffer took the writes. Require a zero upper bound on
  element writes in the loop. Count one per push or indexed store, the
  input length of an append and the full requested length of a resize,
  even when part of the buffer might already exist. These counts exclude
  internal relocation. Sum both arms of an unresolved branch and multiply
  by bounded inner loop counts. An unknown bound also blocks the edit.
  `refill-cost` covers writes that could reach this owner. `competing-writes`
  covers work on a proven separate buffer. Neither implies a stale read.
  With zero payload, still require a simple iteration. Unresolved branches,
  short-circuit conditions and early loop exits block a recommendation
  (`variable-path`). Also withhold it for competing work such as inner loops
  that might run twice, output, queries, or a division the backend does not
  reduce to a mask or shift (`competing-work`). Even a mask can create a
  dependency between iterations. Reject explicit reads of a potentially
  changing scalar, scalar references and compound updates other than
  integer addition or subtraction (`scalar-feedback`). The independent
  increment `total += i % 128` passes this check. The recurrence
  `total += total % 128` fails it. Also decline when the iteration assigns
  to multiple scalar bindings (`multiple-destinations`). Keeping several
  independent accumulators live has reversed the measured gain. Count
  distinct targets within each traced iteration. Even a single accumulator
  updated many times can lose time. Withhold on the third scalar assignment
  (`repeated-updates`), counting both sides of the reset.
- Even one assignment can hide a long expression. Decline an indexed read
  (`indexed-work`) or more than six checked expression nodes in the
  iteration (`expression-cost`). Count binary operators, unary operators
  other than address-of, casts, members, and checked `len` and `cap` calls.
  Include arguments and the bodies of direct helpers. Use the highest
  count across caller paths, never the sum of unrelated paths. On a
  veto, `maximum` and `ceiling` refer to that count. These are counts of
  operations in the checked tree. Lowering may combine or eliminate them.
  One indexed load and two independent updates reversed a measured win.
  A single update combining many length reads did too. Try the withheld
  `resize-zero/index`, `resize-zero/expression` and `resize-zero/chain`
  controls in `measure.py` on your machine. Inspect `evidence.blocker`
  for a contributing expression, write, call or loop.
- `guarded-pop` combines 4–32 adjacent discarded `pop()`, `pop_n(k)` and
  `resize(a.len - k)` calls on one receiver. Each count is a positive literal. The sum
  must fit at entry, proving every prefix fits, with no intervening observation of the
  partially shortened buffer. Preserve line breaks and decline gaps containing comments.
  A lone `resize` can beat `pop_n` on x64. The safety bound can come from the first
  statement of a true branch or a preceding early return on the opposite condition.
  A completed read of `a[j]` proves at least `j+1` elements for a nonnegative literal index.
  A completed read of `a[a.len-k]` proves at least `k`. The read stays in place, including its
  bounds trap. This fact can also come from the final comparison in a guard, or an indexed
  value pushed into an independently owned sibling buffer. A checked store at the same
  index proves the same bound when the value is a plain scalar. A single scalar store
  to a distinct owner with a side-effect-free index and value also preserves the prior
  read's bound. The store, including any index failure, stays in place.
  A successful indexed read may cross one read-only branch test, or a single checked
  left shift that cannot change length. No fact crosses an opaque call, an arbitrary
  loop or a back edge.
  Only the last operand of a conjunction can establish a fresh safety bound.
  The cost check is stricter. When a length guard supplies the proof, require a
  separate bound **before** the test that establishes entry into the removal path.
  An equality guard needs an exact length. Charge every earlier adjacent conditional
  batch its full possible consumption. An unknown condition, a conjunction or even one
  short caller can veto the change with `guard-frequency`. Combining calls in a branch
  that rarely executes has made the enclosing loop slower on x64.
- `drain-loop` changes `while` to `if` and `pop` to `clear`. It keeps the initial guard so an empty array
  receives no write. Even a multiline replacement preserves every comment and line break.
  When a checked bounded fill or append loop completes, it has pushed exactly its
  trip count onto the same owner. Carry that length forward even when the fill itself
  is too short to change. A later drain can then qualify in the same patch. A break,
  conditional push, possible change through a reference or different owner cannot
  supply this proof.
- `counted-pop` checks the same lower bound for a literal count or uses a length snapshot.
  `for i in 4 { a.pop(); }` becomes `a.pop_n(4);` only where four elements are available.
  For `for i in k..a.len`, a nonnegative literal `k` and the single length snapshot give
  exactly `max(0, original_len - k)` removals. The edit is `if a.len > k { a.resize(k); }`.
  With a zero start or a count of `a.len` it uses a guarded clear. There is no newly evaluated
  expression on the zero-trip path. Inclusive ranges, mismatched owners, extra statements and
  unproven counts get no edit. An underflow can expose partial removals and a different trap.

These checks require the same checked receiver path. Indexed receivers, explicit length encodings,
owning or linear elements and ambiguous specializations are excluded. Buffer builtins work in
programs without an import of `std`. The same thread, unsafe-cast and embedded-source vetoes apply.

All three loop edits, including `bounded-truncate` below, require a lower bound of four
discarded elements. Replacing a short loop can add a branch and length arithmetic.

### Bulk edits with a space proof

A single push must write an ordinary integer to a stable local buffer, a checked reference
or a direct array field. A fill needs at least 16 iterations of a literal count or
half-open range with nonnegative literal endpoints through 2,147,483,647. An append
needs at least eight elements in a separate fixed array, declared locally or passed by value.
The cutoffs account for the setup cost of a resize on previously used storage
and of a bulk copy. The `bounded-append/short-words` benchmark exercises a
seven-element copy where replacing the loop has been slower.
Neither operation may discard calls, casts, reference bindings, effects or early exits.
Line breaks stay inside the replacement so later `src_line()` observations agree.
Comments or line breaks inside a discarded header or method call prevent a fix.

The fill can be an integer literal, an immutable local or a by-value parameter
of the exact element type. A read of a saved integer cannot change during these
pushes. Its initializer still runs once before the loop, even if it reads from
the same array or traps. An indexed expression in the loop, a reference, a
mutable variable or the loop binding itself does not qualify. A previous push
of a saved integer spends one slot. For example, in
[saved_fill.goose](tests/performance/saved_fill.goose), after establishing
room for 17 elements, `out.push(color);` leaves 16. The following
`for i in 9..25 { out.push(color); }` can become
`out.resize(out.len + 16, color);`. The length arithmetic fits the earlier
capacity bound. The pinned backend evaluates the resize fill once and
publishes length once. It may still use a loop to store individual elements.
Try `python3 -B tests/performance/measure.py bounded-fill/saved`.

The indexed spelling also qualifies for `bounded-append` when every iteration copies
exactly one element, in order, from the same complete input. Accept `for i in
data.len`, a literal equal to the exact count, or the corresponding half-open range
starting at literal zero. Require a direct read `data[i]` with the very same binding,
no arithmetic, conversions, extra arguments or effects. The fixed count proves
every dropped bounds check succeeds. A length read on a different array, even
one of identical size, does not qualify. The pinned `cg_bulk_loop` lowering
recognizes indexed assignments, and leaves calls to `push` in this loop.
See [the indexed examples](tests/performance/indexed_copy.goose).

A previously checked, fixed-length view also qualifies. For example, after
`let view: const u8[:] = packet[3..19];`, the loop
`for i in view.len { out.push(view[i]); }` can become `out.append(view);`
when the destination has room for 16 more bytes. The view declaration stays
in place. A short packet still traps at that declaration and any intervening
element updates remain visible through the same view. The tool requires
a plain immutable binding, literal endpoints (an omitted start is zero)
and separate storage in the current function. It never uses a list of
disjoint calls to prove that two borrowed parameters cannot overlap.
An open end, exposed descriptor, unknown owner, short input or insufficient
space prevents the edit. See [slice_append.goose](tests/performance/slice_append.goose).

A fixed integer parameter passed by value cannot point into a fresh local buffer
initialized empty in the callee. This still holds if printing the input introduces a
borrow in the checked tree. This proves separate storage only. It says nothing about
the stability of the input bytes. Two arguments still require caller analysis, and a
reference or slice cannot use this proof.

For a reference destination, follow the fixed value and the receiver through
the **same** checked calls, pairing by formal slot even when a helper permutes
them. A borrow of a plain integer value parameter can expose its bytes without
changing which array it is. Stop at a separately owned binding or a complete
fixed array of integer literals, including a literal fill. The direct backend
constructs such arguments in separate storage. Every reachable call has to
pass. An open caller, omitted default, conditional value, call result or
computed literal element cannot establish this extra proof. It applies only
to the source of `bounded-append`. See [value_paths.goose](tests/performance/value_paths.goose).

These are alternative proofs of room before the loop. Each one retains the operation that
established the bound, including any trap.

- A fresh empty limited array or a just-cleared one proves space through its static capacity.
  For `var a: u8[..16] = []; for i in 16 { a.push(7); }` the edit is `a.resize(16, 7);`.
- A literal reservation such as `var a: u8[..] = [..40];` proves room for 40 elements.
  With an intervening `a.resize(8, 1);`, only 32 are available. The edit extends the
  existing prefix. The same subtraction works on a limited array with fixed capacity.
  A variable reservation does not establish a literal capacity.
- A growable array that just held 64 elements can hold 64 again after `clear()`.
  A completed resize to 64 followed by one to 12 leaves at least 52 free slots.
  A clear alone proves nothing about a growable array's capacity.
- A successful `a.pop_n(k)` proves that `a.len + n` for `n <= k` fits the earlier
  live length and byte extent. The pinned lowering checks the count and rewinds the
  region without shrinking its allocation. A single discarded pop releases one slot.
- On a limited array, a successful `assert(a.cap - a.len >= 16)` proves at
  least 16 slots even for an unknown live prefix or a runtime limit. Accept
  the equivalent `a.len + 16 <= a.cap` and `a.len <= a.cap - 16`, either
  order, exact equality or a strict inequality with one fewer slot.
  Both fields must be the same checked receiver's builtins. The extents
  are Wasm32 sizes and the literal fits a nonnegative signed 32-bit count,
  so this signed 64-bit arithmetic is exact. Keep the assertion, including
  its failure path, and extend the array without replacing its prefix.
- The same comparison can be the direct condition of an `if`. On entry to
  the true or false arm, use only facts forced by that selection. After
  `if a.len + 17 > a.cap { return; }`, fallthrough proves 17 free slots.
  A literal push then leaves 16. A direct `break` or `continue` to an enclosing
  loop can also establish the fallthrough edge. The guarded push loop must
  be in that same block. Never propagate the bound through a join or
  into the next iteration. Follow boolean negation, a true conjunction
  or a false disjunction only with a side-effect-free scalar companion.
  A call after the comparison could use the space before the first push.

Walk back at most 16 adjacent statements on the same checked receiver, within one
block. Add slots released by pops and subtract literal pushes, fixed-array appends
and the decoded byte counts of string literals. Thus `pop_n(8)`, a push and
`pop_n(9)` leave room for 16 more elements. The original pops stay in place,
including either bounds failure. An intervening resize or clear ends this relative
calculation. From there require a separate capacity bound and subtract the
established live length, including any later changes. Stop on opaque arguments,
a different receiver, any other branch or an unrecognized statement. A count is useful
only if the independent ownership and runtime checks also pass.

See [reserved.goose](tests/performance/reserved.goose),
[headroom.goose](tests/performance/headroom.goose),
[asserted.goose](tests/performance/asserted.goose),
[branch_space.goose](tests/performance/branch_space.goose) and
[fields.goose](tests/performance/fields.goose). A nonempty fill uses
`a.resize(a.len + n, value)`. A copy uses `a.append(input)`. Both publish the final
length once. Neither can grow the allocation or expose a partial result. An unknown
capacity, insufficient space or an unsupported intervening effect blocks the edit.
A failure during one early allocation and a failure after several pushes can differ.

The growth checks also cover opt-in rewrites to resize, concatenate or append.
Goose can accept `push` and reject `resize` on the same buffer. Follow references,
immutable slices, field ownership, direct caller arguments and the checker's exported
provenance. Check aggregate holders, earlier arguments, partially built expressions,
assignment targets and active iteration views. For example, `consume(a[..], grow(a))`
may hold the slice during `grow`. A completed scalar read or print can end a local
view's use, but a deferred read or a later iteration can keep it alive.
For a stable binding, compare the last read and growth in their nearest common
block or `if`. An earlier statement, a finished condition or an opposite arm
can establish the order, provided the block cannot repeat for that binding.
Follow an immutable local copy, subview or element address to its own last use.
For a by-value `const` slice argument to a direct helper, check the formal,
the mutation summary and every read along the call path. Require a scalar or
void result and only supported observations, such as a length, element read or
print. Capturing the argument or passing it through an opaque call blocks the proof.

Returning a view **transfers** the loan. Follow a direct helper with one
`const` slice parameter when the entire body returns that parameter, a
subview with known bounds, or the result of another such helper. The
bounds may be literals supplied at the call site. Trace the result through
local records, fixed arrays and read-only projections. Demand an immutable
binding with checker provenance for each aggregate. For example, after
`let w = tail(v);` and `let h = Hold{w};`, the last use of `h.part`
matters even when `v` and `w` never appear again. A deferred read,
field write, unsupported helper, or possible later use blocks the edit.

A local `var` slice that was never rebound or exposed can also have a last use.
For a live mutable slice of plain scalar elements, check its initial storage and
**every** direct `=` or `.=` binding, including both simple arms of a choice.
An indexed scalar store changes the element, not the descriptor. A captured
binding, a borrowed descriptor, an escaping element or an unknown write vetoes
this proof. For example, `var v = b[..]; v = c[..]; grow(a); print(v);` can
pass with three distinct arrays. Changing either binding to `a[..]` blocks
the suggestion. The pinned checker can reject a resize even after the program
has rebound the slice.

A nested record or fixed array can hold several loans. Follow read-only field and
element selections through to the builtin that consumes them or a scalar copied by value. To claim separation
for a returned slice or a conditional using exported provenance, require an immutable binding and check **every**
local owner in goosew's exact provenance list. An overwritten field or an escaped
projection cannot establish separation from the final list alone.

For a record or fixed array with reassigned slices, check each explicit literal
initializer and every direct assignment in its block, including assignments in
nested loops or after growth. For example, `let h = Hold { b[..] };`
followed by `h.v = c[..]; grow(a); print(h.v);` can qualify with three
separate arrays. Every possible cell of `holders[i].v` has to pass. For this
proof, allow plain scalar fields, scalar slices, fixed arrays and nested records.
Reject an implicit default, a descriptor passed by address, an escape, a copy
of a holder or an unsupported use. A later assignment cannot erase a conflict.

Unknown holders veto the resize suggestion. Both inputs to a concatenation must
be separate from its destination. The input slices may overlap each other.

Check actual arguments together at each call. If `a` and `b` are distinct local arrays,
`copy_into(a,b)` and `copy_into(b,a)` both pass the separation check. A single
`copy_into(a,a)` invalidates that conclusion. Combining the possible sources and
destinations independently would lose this distinction. An outstanding borrow can be
hidden inside a record. The analysis checks the underlying roots and subsequent uses
before treating an immutable local holder as expired.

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
Trace the accumulator to an observed use after the update. A branch that guards a discarded
sum does not count. Apply this demand check to the corresponding opt-in observations too.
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
The empty path stays untouched. An unknown or shorter tail receives no edit.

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

The cost check needs a **lower** bound of 64 transfers on every supported path.
It uses the minimum source length and the maximum starting index or displacement.
A capacity of 64 alone says nothing about the live length. In matched byte-array runs
on x64, even a counted loop and a range with the same eight transfers could favor
different implementations. The conservative cutoff leaves out some profitable moves.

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
- Require a counter initialized immediately before the loop and establish at least
  32 transfers per invocation. A checked length minus one or a bounded initial
  index must put the first write inside the array. Exclude elements wider than
  16 bytes. The safety checks above remain even with a known trip count.

The direct Wasm builtin uses overlapping `memory.copy`. For records, this can combine many
small copies of exactly the same total byte count. The slice checks can cost more on short
shifts. The actual edit preserves line breaks. Run `fmt` separately for the layout above.

Short copies can lose on slice setup. Wide records can lose even on long runs. The
cutoffs are empirical margins for the measured Linux x86-64 Wasm-AOT backend.
They do not predict a universal break-even point.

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
- A wide load can stall behind a narrower store to any of its lanes. Trace the base
  to a literal, a checked bulk initialization or a known local owner on **every**
  supported path. Follow helpers and sibling arguments. Inspect earlier statements,
  both possible branches and each loop back edge, including stores after the load.
  With an increasing index, a store at `i + 4` can feed a later four-byte read at `i`.
  Earlier offsets, separate storage and disjoint checked fields can pass. A table of
  descriptors, a dynamic list of individual byte stores, an opaque call or a possible
  overlap blocks the edit.
- A helper returning just its slice parameter or a literal subview preserves
  the owner. Accumulate the offset through chained calls for both reads
  and writes. Keep the actual calls and all bounds checks in place. If
  `part(s)` returns `s[4..]`, the first four bytes of `part(a[7..])`
  are bytes 11 through 14 of `a`. A store to byte 10 can pass. A store to
  byte 11 blocks the edit. The proof follows up to twelve immutable
  bindings in a helper when every statement participates in the returned
  chain. In [owners.goose](tests/performance/owners.goose), `project`
  returns a view four bytes into its input. A primitive cast or binary
  operator takes a scalar element by value. Reading the length and
  computing `word(last)` before `refill` ends those uses. A later
  read, a deferred read or a surviving reference to the same element
  would block the resize. Unknown offsets, unrelated statements, mutable bindings and
  functions choosing between two inputs do not supply this proof.
- A slice helper may also take one or two explicit `i64` bounds. Resolve
  ordinary literal arguments at each call, following the corresponding
  formal symbols through nested helpers, even in a different order.
  In [window_bounds.goose](tests/performance/window_bounds.goose),
  `project(a[i..], 32, 6)` starts at `i + 8`. A four-byte load reads
  `[i + 8, i + 12)`. The store through `write_view(a[i..], 2)[4]` hits
  `i + 7`. Changing that index to 5 would block widening. No view,
  argument evaluation or bounds check is removed by this analysis.
  An expression, unknown call, second input slice or default-bearing
  parameter stops the proof. The checker clones default initializers
  into the argument list, so an argument count alone is insufficient.
- Even disjoint accesses can have matching offsets within 4 KiB pages. In the measured
  x86-64 workload, widening a two-byte read at 4095 after a byte store at 8191 lost
  time. The `page-offset` veto checks for overlap modulo 4096 in the same owner.
  It can use checked inline field offsets and a shared induction index, including
  the immediately preceding iteration. Compare `wide-byte-load/packed-page`
  and `wide-byte-load/packed-neighbor` to move the store by two bytes while
  keeping the same nested record. The pass makes no prediction about separately
  allocated arrays, exact physical addresses or the cause of a CPU stall.
  This veto applies only to load widening. It never invalidates a disjointness proof.
- In a loop, even disjoint byte ranges can be a poor trade when the
  store and load use two helper-returned views of one buffer. Suppress
  widening a two-byte read in this case (`paired-views`). This veto is
  independent of argument order and applies to returns with either literal
  or supplied bounds. The measured `wide-byte-load/paired-views` control
  stores byte 7 and reads bytes 8 and 9. The original loop had one more
  load yet ran faster in some optimized Linux x86-64 runs. The test
  does not establish a hardware cause or an effect on other processors.
- In one strided walk over 128 KiB, widening a two-byte read lost time
  at `-O0` even with no later writes. Require a constant offset, a simple
  increasing index or a small irregular displacement. For `i & mask`
  or `i % divisor`, sum the upper bounds through subviews. Use 4095 bytes
  as a conservative limit and abstain if a bound is missing (`scattered-load`).
  This cutoff is a screening policy. It does not predict cache residency.
  Masked offsets remain opaque to the wide-load overlap check. This additional
  screen is specific to two-byte loads, even when widened to a larger result.
- Check what uses the loaded word. An integer divide or remainder can conceal a load saving
  or reverse it. Follow the word through scalar computations, assignments, direct calls,
  returns, simple fields, fixed arrays, lookup results and loop-carried values. A word
  used as an index can feed another divide via the selected element. A word can
  also choose a slice base, a length or a conditional result. Follow immutable
  view copies and simple by-value view parameters. A read of an unrelated
  field or a different constant cell is irrelevant. An earlier read can only establish a
  use across iterations of a supported loop when the slot outlives the loop. Unknown
  aliases can veto a change but cannot justify a live use.
- When **two source bytes** control a branch, a short-circuit expression
  or a loop, leave them alone (`narrow-choice`). Saving one read lost
  time in a branch selecting a field or array value. Widening the result
  to `u32` or `u64` did not prevent that. The blocker points to the
  control decision. A plain arithmetic use can still qualify.
- For a write through a reference to a record or fixed array, bind the formal
  to the actual storage at each direct call. Follow intermediate helpers.
  A read in the callee can establish demand there. Otherwise require a read
  of that slot on **every** traced invocation. For example, after
  `decode(input, left); decode(input, right); print(left.size);` a write
  to `right.size` lacks a witness. Reading `right.flags` does not help.
  Neither an overwritten slot nor two possibly aliased arguments establish
  demand. A helper reached only through literal dead arms can be excluded
  when its full caller chain is closed. Query results use the same test.
- The division check recognizes the pinned backend's reductions, including unsigned
  division by a positive literal power of two. Narrow integers also need this check.
  It withholds the edit on an unresolved
  consumer, a possible expensive division or an unobserved result. This is a conservative
  dataflow check. It cannot predict instruction scheduling or microarchitectural stalls.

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
| `pop-loop` | A counted loop discards one pop each time. Short runs can favor individual pops. Check counts, underflow and partial removals. |
| `offset-shift` | A suffix shifts down at a variable offset. Slice setup can cost more on short tails. Check addition, bounds and zero trips. |
| `truncate-loop` | Individual pops stop at a separate bound. Measure the discarded length. A bulk change can cost more on short tails. |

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
| `indexed-conversion` | A counter reads and converts consecutive elements. Pre-sizing can add an initialization pass even on long runs. Measure the conversion and the destination writes together. |
| `convert-push` | An unsigned conversion updates length per element. Pre-sizing and overwriting the new slots has shown opposite costs at `-O0` and `-O2`. |
| `fill-loop` | One invariant scalar is pushed for each integer iteration. Check whether one resize with fill is legal. A live slice can prevent it. |
| `multiple-fills` | Two independent buffers receive invariant values in one loop. Check separate bulk resizes. |
| `bulk-push` | The actual `push_n` specialization loops over builtin push. Consider a checked final length and resize. |
| `byte-pushes` | Adjacent byte pushes publish length separately. A fixed append of two to eight bytes has a specialized `-O2` path. Argument setup can cost more at `-O0`. |
| `literal-byte-loop` | The loop pushes a short fixed list of literal bytes. A fixed append has shown opposite costs across profiles. |
| `packed-bytes` | Fixed shifts extract two to eight bytes, including in big-endian order. A fixed append can cost more at `-O0`. Preserve shifts, conversions and failure order. |
| `literal-appends` | Each nonempty literal append publishes a length. Compare the number of operations with the decoded byte count. Preserve failure order. |
| `contiguous-appends` | Adjacent slices touch at the same checked endpoint. Consider a single append. |
| `resize-tail` | A length minus a positive constant uses general resize code. A single `pop_n` has mixed measured cost. |
| `resize-push` | General resize and fill add one scalar. A single `push` can still run slower. |
| `resize-tail-copy` | A saved length and the same increment identify an entire newly filled tail overwritten by `copy_from`. Consider appending only a slice already available before growth. |
| `resize-copy` | An empty buffer grows with fill before every slot is overwritten from a consecutive input. Consider appending that prefix. |
| `resize-fill` | The same full overwrite uses one scalar. Consider supplying it directly as the resize fill. |

For growth loops, the linter checks the destination's ownership before considering the size.
It follows direct helper calls, including a count passed separately from the input. If every
known run is short and all paths are covered, it withholds the suggestion. The cutoffs are
8 elements for copies and 16 for fills and conversions. Mixed and unknown counts can still
produce opt-in observations about length updates, without a recommended substitution.
For example, if calls to the same loop supply 2 and 64 bytes, the bounds can be
`minimum: 2`, `maximum: 64`, `threshold: 8`. A single observed call with 64 bytes cannot
promise the others are large. These cutoffs are conservative screening criteria. Actual break-even points vary.

Conversion loops only describe the tradeoff. A resize can write each new slot twice,
once during initialization and again during conversion. Even a large input can lose time
on the first pass. The backend’s fixed-byte append path is specific to `-O2`. Packing
can be slower at `-O0`.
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
| `prefix-search` | A forward subsequence search must try at least five positions. Measure a guarded prefix test, preserving empty needles. |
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
| `dictionary-seen` | An early exit on membership precedes insertion of a literal marker. Unconditional `insert` can be slower on hits, overwrite a marker and grow the table. |
| `dictionary-helper` | On a hit a resolved helper starts with `get` on the same parameters just tested by `contains`. Both reach the same read-only probe. Measure hit rates and check lifetimes. |
| `dictionary-accumulate` | A lookup conditionally adds to a scalar before insertion of the total under the same key. Consider `update` after checking the scalar’s later uses, arithmetic and growth order. |
| `dictionary-reserve` | A fresh literal dictionary receives the consecutive loop indices. At least six distinct keys trigger growth beyond eight slots. Consider `reserve`. |
| `dictionary-get` | On a hit `contains` and `get` call the same probe twice. On a miss only one probe runs. |
| `dictionary-remove` | A hit leads to a second identical probe. Removing the guard can slow down misses. |
| `dictionary-insert-missing` | A miss is followed by a slot search. Even on a hit `get_or_insert` checks room and can grow the table. |
| `dictionary-upsert` | A membership test precedes the same specialized slot lookup on either branch. The callback overwrites the value with the integer inserted on a miss. Consider one `insert`. |
| `dictionary-replace` | A hit is followed by a room check and slot search. Assigning through `get` skips growth and can change slot order. |

These rules require the pinned dictionary and standard library. The true branch may rely on a
final membership test in an `&&` chain. The two-branch check requires the membership test alone,
one call per branch and a single checked assignment to the callback parameter. Reservation requires a literal count
between 6 and 16,777,216, one index-keyed insertion per iteration and a simple scalar value.
Review eager evaluation, growth on hits, memory use, iteration order and lifetimes of returned references.

For example, consider five entries in eight slots. The pinned `dict_room` tests
`(count + 1) * 3 > slots.len * 2` **before** looking up the key. Even if every key
is present, replacing a membership guard with `insert` or `get_or_insert` can grow the
table from 8 to 16 slots. Assigning through `get` instead of inserting on a hit can
make the opposite change. The [differential tests](tests/performance/differential.py)
check that the keys and values still agree while the slot counts differ. These cases
never receive edits.

### Bounds and checkfree

| Rule | Evidence and alternative to measure |
| --- | --- |
| `unproven-loop-index` | A dynamic index or slice inside a loop retains runtime bounds checks. Consider a typed index, a hoisted length guard or direct element iteration. |
| `checkfree-blocker` | An unproven index, slice or non-checkfree helper call blocks `checkfree` execution in a `checkfree` or typed-index function. |

### Layout and copies

| Rule | Evidence and alternative to measure |
| --- | --- |
| `large-value-param` | A read-only fixed-size struct parameter of at least 64 bytes is copied by value. Consider passing `const T&`. |
| `struct-padding-hole` | Explicit alignment `pad` fields inflate a packed struct’s size. Grouping fields by descending natural alignment reduces padding bytes and shrinks the struct’s real size. |
| `variable-layout-field` | A variable-size field makes a struct non-fixed while used as an array or slice element, disallowing constant-time indexing and `pop`. |

### Loop scratch and stdlib

| Rule | Evidence and alternative to measure |
| --- | --- |
| `loop-scratch-buffer` | A local growable array is reinitialized and grown inside a loop without escaping. Hoist it before the loop and call `clear()` each iteration. |
| `loop-regex-compile` | Single-argument `regex::compile` rebuilds the pattern automaton from a loop-invariant pattern every iteration. Compile once before the loop. |
| `loop-json-parse` | `json::parse` reparses a loop-invariant byte slice every iteration. Parse once before the loop. |
| `loop-csv-parse` | `csv::each_record` rescans a loop-invariant CSV slice every iteration. Parse once before the loop. |
| `loop-pool-churn` | A fixed-size `slice_pool` or `slot_pool` allocation is freed on every path in the same loop iteration. Hoist the allocation outside the loop and overwrite or reset reused elements. |

### Scalar, defer and coroutine cost

| Rule | Evidence and alternative to measure |
| --- | --- |
| `loop-invariant-div` | Unconditional integer division or remainder inside a loop uses a loop-invariant non-power-of-two divisor. Hoist invariant work behind a non-empty loop guard, preserving zero-trip and divide-by-zero checks. |
| `signed-pow2-div` | Signed integer division by a positive power of two inside a loop retains signed division fixup. For nonnegative values, unsigned conversion or shifting avoids division. |
| `loop-defer-unwind` | A `defer` statement inside a multi-exit loop body duplicates cleanup across `continue`, `break`, `return` and fallthrough paths. Hoist cleanup or reset explicitly. |
| `coro-yield-live-frame` | A local fixed array or struct of at least 64 bytes stays live across a `yield`, inflating the saved coroutine frame. |

## Limits and reproduction

Analysis targets [goosew v2026.6-40](https://github.com/mewhhaha/goose-to-wasm/tree/140c11c35178e3992ff82e22bc7ffcc1d4cfff22/selfhost)
with the direct Wasm backend and wtime-aot v0.18.64. Review the
[checked IR](https://github.com/mewhhaha/goose-to-wasm/blob/140c11c35178e3992ff82e22bc7ffcc1d4cfff22/selfhost/IR.md),
[optimizer](https://github.com/mewhhaha/goose-to-wasm/blob/140c11c35178e3992ff82e22bc7ffcc1d4cfff22/selfhost/optimizer.goose)
and [lowering](https://github.com/mewhhaha/goose-to-wasm/blob/140c11c35178e3992ff82e22bc7ffcc1d4cfff22/selfhost/codegen.goose)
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

For input-dependent costs the linter follows up to 12 nested direct call edges in the
storage walk, checks each actual argument in its formal position and stops on a function
used as a value, open entry points, recursion or exhausted analysis budgets. It tracks
nonnegative i64 ranges only where operations cannot wrap. It does not infer exclusive
ownership from a name, or purity from missing effect information. The byte-store analysis
supports one affine induction variable per address. More general pointer arithmetic,
path predicates, register pressure and CPU cache state remain outside the model.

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
python3 -B tests/test_costs.py
python3 -B tests/performance/measure_lint.py --rounds 9 tests/performance/costs.goose
# With goosew and wtime-aot on PATH, or set GOOSEW and WTIME_AOT
python3 -B tests/performance/measure.py --json --rounds 32 >build/pairs.jsonl
# Optional, with WABT 1.0.39 on PATH or WASM2WAT and WAT2WASM set
python3 -B tests/performance/measure_work.py first-byte-test reuse-search-hit
python3 -B tests/performance/measure_work.py >build/work.jsonl
```

Repeat the build and tests with `GOOSE_OPT=-O0`. The extra build step applies every emitted edit
form separately and in combination and rechecks the result. It compiles and runs the edit tests
and each manual alternative in [differential.py](tests/performance/differential.py) at both optimization
levels. Separate tests check small inputs, early returns and shared storage where the same
substitution is withheld. Set `WASM2WAT` to a compatible executable to also record structural evidence. The examples
compare finite inputs. Passing them cannot prove a manual rewrite safe for other callers.
The timing scripts report matched process timings, including startup. The example runner
covers every default warning and selected manual alternatives. It checks the CLI's actual
edit byte for byte, alternates execution order, discards three warm-up pairs and checks
identical output and exit status. JSON distinguishes `cli`, `withheld` and `manual` cases.
Each record includes raw elapsed samples and child CPU samples under `cpu`. In each pair
the original is first in the data, even when it ran second. Negative `paired_percent`
quartiles mean less time. Compare `original_first_pct` with `edited_first_pct` to spot
order sensitivity. Rerun on a quiet machine with representative inputs. A change to a
fixture, toolchain, layout or host can change the result. For one rule, run
`python3 -B tests/performance/measure.py shift-right`. This includes long byte shifts,
one-to-four-byte shifts and packed records. Use `shift-right/short` to isolate the small input.
The tests require exact CLI replacements for warning cases and a clean result on every
alternative. For forward shifts, run
`python3 -B tests/performance/measure.py shift-left --known-bytes 8`.
Repeat at 64 to cross the reporting threshold. Each byte count runs
a range, a counted loop and a variable offset on the same full limited array.

For descending shifts, probe a known byte count with
`python3 -B tests/performance/measure.py shift-right --known-bytes 8`.
Repeat at 32 to cross the reporting threshold. Both storage kinds and both lower
limits use identical inputs within each pair. To vary a record's number of i64
fields use `python3 -B tests/performance/measure.py shift-right --record-words 6`.
Repeat at 2 for a narrower record. Excluded cases measure a manual change and
require a clean lint result on both versions.

For the excluded store-before-read order, use
`python3 -B tests/performance/measure.py wide-byte-load --store-control`. This control
compares a manual change with the original on the same input. Both must be lint-clean.
Try `wide-byte-load/field-mask` and `wide-byte-load/field-divide` to move a costly
operation between two callers of one helper. `wide-byte-load/narrow-choice`
tests a field assignment controlled by two bytes widened to `u32`.
`wide-byte-load/returned-overlap` and `wide-byte-load/returned-adjacent`
move the store relative to the read through two returned slices.
`reuse-suffix/too-long` and
`reuse-byte-test/early` isolate the cheap exit paths. Compare `reuse-suffix/overlap`
and `reuse-prefix/distant` for asymmetric search costs. The `reuse-search-hit/long`
control can save substantial time when both directions scan to the end. The
first-search bound deliberately withholds it too. `prefix-test/early` compares a
successful 16-byte prefix. `wide-byte-load/page-offset` isolates disjoint writes one page
away. `duplicate-reduction/short-min` and `duplicate-reduction/min-calls`
vary the length of an input read across two disjoint helper calls.
`duplicate-reduction/short-max` and `duplicate-reduction/adjacent-max`
cycle through four positions before a pair of adjacent calls.
Compare `duplicate-hash/disjoint` with `duplicate-hash/calls` to put the same two
stores in a helper. `duplicate-hash/tiny-remainder` and `duplicate-membership/selected-remainder`
exercise expensive consumers. Compare `duplicate-scan/branch-mask` with
`duplicate-scan/unread-branch`. They assign the same locals conditionally.
Only the former reads those locals. `resize-zero/fresh` allocates inside the loop.
`resize-zero/refill` makes 67 pushes before each reset. `resize-zero/one-byte` and
`resize-zero/peer` isolate a single element and a separate buffer.
`resize-zero/feedback` uses three dependent masks with no integer division.
`resize-zero/dependent` feeds the accumulator through a remainder on each iteration.
`resize-zero/conditional` performs one reset per 1,024 iterations. `repeat-trim/whitespace`
and `reuse-suffix/literal` exercise short operations with mixed results.
`reuse-prefix-test/adjacent` checks the single edit covering both initializers.
`guarded-pop/rare` checks a
removal branch that succeeds once in 32 iterations. Compare `byte-pushes/pair` at
both optimization levels. `dictionary-seen/hits` and `dictionary-insert-missing/hits`
time an all-hit table at the growth boundary. Those last two timing samples compare
logical output and omit slot counts. These are control experiments.
Normal builds and unit tests have no timing thresholds.

To check the timings on the current machine, run
`python3 -B tests/performance/measure.py --rounds 32 --require-gain --json`.
This optional benchmark checks **only exact CLI edits** to the supplied workloads.
Choose an even number of at least 32 pairs. Each build and execution order needs a
strict majority of faster pairs in **both** elapsed and child CPU time. Ties do not
count as wins. For each CLI edit, `gain_issues` lists the groups that fell short,
including wins and pair counts. Every record identifies the original and changed
source bytes by SHA-256 in `source` and `after`. The process exits 1 after the run
if any edit fell short, or 2 if the selection contained no CLI edit. Manual and
withheld alternatives cannot earn a pass. A failure can reflect noise. A pass is
evidence for the sampled inputs and environment only.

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

## Check a workload before taking a patch

For a stronger test, use a **trusted** standalone Goose benchmark with fixed inputs and
a printed checksum. The following command **compiles and runs the benchmark** on
Linux x86-64. Normal lint never runs it. Use Python 3 and run `./build.sh` first.
The launcher uses the build's compiler lookup without downloading anything.
It accepts the same `GOOSEW` and `WTIME_AOT` overrides. Use Git for `--diff`.
File and input paths are relative to the caller. Use the benchmark file directly.
The verifier checks for the same lint results and identical original Wasm
in the real directory and a temporary directory. It only measures variants built
in that temporary directory. Use only the standard library. Avoid sibling
files, arguments and side effects. Include the same consumers, aliasing and proportions
of early exits as the workload you care about. Make each run long enough that startup
is a small fraction of it.

```sh
bin/goose-tools verify-gain /path/to/bench.goose --rounds 48 --diff >build/bench.patch
```

When the benchmark reads stdin, repeat `--input FILE` to require a gain on
**each case**. For example, test a search on both early hits and misses.

```sh
bin/goose-tools verify-gain /path/to/bench.goose \
    --input early.bin --input misses.bin --rounds 48 --json
```

There is a runnable two-edit example in this repository. A zero input
exercises the cold path. A nonzero byte exercises both copies in a loop.
The second command may decline changes that pass on the busy case alone.

```sh
printf x >build/busy
printf '\000' >build/cold
bench=tests/performance/benchmarks/copies.goose
bin/goose-tools verify-gain "$bench" --input build/busy --json
bin/goose-tools verify-gain "$bench" --input build/busy --input build/cold --diff
```

With no files the program gets empty stdin. Otherwise the harness reads each
file once before the trials and checks for changes before returning a patch.
Each case gets its own expected output. Timing includes process startup and
input handling. Use up to 4096 bytes per `read_stdin` call.

The harness measures each CLI edit alone and the whole patch against the
original. Then it compares the patch against **each version with one edit
left out**. For example, two edits may both beat a 100 ms original yet take
80 ms together when the first alone took 70 ms. That patch fails.

For **up to four edits**, also measure adding each edit to every subset of
the others. This catches a bad interaction that a third edit might conceal.
For one, two, three and four edits the totals are 1, 5, 13 and 33 comparisons
per input and profile. For larger sets, test each edit alone and added last,
plus the full patch (`2n + 1` comparisons). Those checks can miss intermediate
interactions. Keep benchmarks small to cover every subset.

For each comparison, in **each** profile (`-O0`, `-O2`), order (baseline first,
edited first) and metric (elapsed, child CPU), the harness requires
at least 75% of pairs to improve by at least 2%, at least 2% less total time
and no increase in the 90th percentile. Sort each side independently and use the
nearest rank within that group. For example, with 16 samples per order the
15th fastest edited time must be no greater than the 15th fastest baseline.

Split each order's pairs chronologically. Each half must also save at
least 2% in total and at least half its pairs must gain 2% or more. If
the number of pairs within one order is odd, the second half includes
the extra pair. This catches a burst of slower runs hidden by a large
gain earlier or later. A single interruption can also withhold a patch.
The harness checks the SHA-256 of both the Wasm module and the x86-64 ELF.
If either stage produces identical bytes, timing noise cannot qualify
the edit. Different bytes alone provide no evidence of a speedup.

A single failure withholds the entire patch. The thresholds are a conservative
decision rule for these data. They cannot establish a universal speedup or predict
a different mix of inputs. All executions of a given case must exit successfully
with identical nonempty stdout and empty stderr, including warm-ups. Matching a checksum cannot
prove equivalence on untested inputs.

Use `--json` instead of `--diff` to see individual samples, totals, `p90_ms`, edit indexes
and input indexes (zero based), source and input hashes and a digest of each output.
The report records `contexts` as `all` or `alone-and-last`. Each group's
`halves` show both time windows. `before_wasm`, `after_wasm`, `before_elf`
and `after_elf` identify the builds. `identical` lists any matching stages.
Each check records both sides as `baseline_edits` / `before` and `edits` / `after`
(indexes and SHA-256). The order label `original-first` refers to that comparison’s
baseline, which may already contain the other edits. The harness never applies edits to
the input. On exit 0, `--diff` has verified the patch against the measured bytes in
scratch. Its paths are relative to the benchmark’s directory. Exit 1 means a gain
was not established. Exit 2 means verification failed, for example because there was
no edit, the output changed or a run took more than three minutes. The default is
32 measured pairs per comparison. Use an even number of at least 32.
